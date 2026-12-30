import Foundation
import Testing
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// Two real engines and stores against one in-memory account. Each test replays a counterexample from the
/// model in `docs/formal/sync-convergence/` and is named for its config. Each has a control case without
/// the step that triggered the bug. The `verify-sync-convergence` skill covers when to add one.

private final class ReplayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 0
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { Self.start.addingTimeInterval(seconds) } }
    func at(_ s: TimeInterval) { lock.withLock { seconds = s } }
    func advance(_ s: TimeInterval) { lock.withLock { seconds += s } }
}

/// One account. Honors the pull's `updated` filter and the guarded route's version check.
private actor ReplayServer: RequestExecuting {
    private var records: [String: [String: Any]] = [:]   // by record id
    private let clock: ReplayClock
    private(set) var events: [String] = []
    private(set) var statuses: [Int] = []
    private var writesUntilBusy: Int?
    init(clock: ReplayClock) { self.clock = clock }

    func put(task: String, title: String, stamp: Date, device: String) {
        records["rec_\(task)", default: ["id": "rec_\(task)", "task_id": task, "owner": "u1", "urgent": false,
            "important": true, "client_created_at": WireDate.format(ReplayClock.start)]]
            .merge(["title": title, "client_updated_at": WireDate.format(stamp), "device_id": device,
                    "updated": WireDate.formatPocketBase(clock.now)]) { _, new in new }
    }
    /// Takes this many writes, then answers the next one with a 429, which ends that push.
    func getBusy(afterWrites count: Int) { writesUntilBusy = count }
    func text(_ task: String, _ field: String) -> String { records["rec_\(task)"]?[field] as? String ?? "" }

    func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? "", method = request.httpMethod ?? "GET"
        if path.hasSuffix("/auth-refresh") { return reply(request, 200, #"{"token":"t","record":{"id":"u1","email":"e@x"}}"#) }
        if method == "GET" {
            let since = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "filter" }?.value?.split(separator: "\"").dropFirst().first.flatMap { WireDate.parse(String($0)) }
            let items = records.values.filter { r in
                guard let since, let updated = WireDate.parse(r["updated"] as? String ?? "") else { return true }
                return updated >= since
            }
            let page: [String: Any] = ["page": 1, "perPage": 200, "totalItems": items.count, "totalPages": 1, "items": Array(items)]
            return reply(request, 200, String(decoding: try JSONSerialization.data(withJSONObject: page), as: UTF8.self))
        }
        guard method == "PATCH", path.hasPrefix("/api/gsd/tasks/") else { return reply(request, 500, "{}") }
        if let left = writesUntilBusy {
            writesUntilBusy = left == 0 ? nil : left - 1
            if left == 0 { statuses.append(429); return reply(request, 429, "{}") }
        }
        let id = String(path.dropFirst("/api/gsd/tasks/".count))
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        let data = try #require(body["data"] as? [String: Any])
        guard var record = records[id] else { return reply(request, 404, "{}") }
        guard record["client_updated_at"] as? String == body["expected_version"] as? String else {
            statuses.append(412); return reply(request, 412, "{}")
        }
        record.merge(data) { _, new in new }
        record["updated"] = WireDate.formatPocketBase(clock.now)
        records[id] = record; statuses.append(204)
        let event: [String: Any] = ["action": "update", "record": record]
        events.append(String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self))
        return reply(request, 204, "")
    }
    private func reply(_ request: URLRequest, _ status: Int, _ body: String) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// The real repository, with one gate: a hook that runs after a caller decided to save and before its write.
final class GatedTasks: TaskRepository, @unchecked Sendable {
    let real: GRDBTaskRepository
    private let lock = NSLock()
    private var gate: (@Sendable () async throws -> Void)?
    init(_ real: GRDBTaskRepository) { self.real = real }
    func beforeNextSave(_ run: @escaping @Sendable () async throws -> Void) { lock.withLock { gate = run } }
    private func passGate() async throws {
        let run = lock.withLock { let g = gate; gate = nil; return g }
        try await run?()
    }
    func upsert(_ task: Task) async throws { try await real.upsert(task) }
    func upsert(_ task: Task, queueing makeItem: @Sendable (Task) -> SyncQueueItem) async throws -> Task {
        try await passGate()
        return try await real.upsert(task, queueing: makeItem)
    }
    func upsertIfUnchanged(_ task: Task, since updatedAt: Date?) async throws -> Bool {
        try await passGate()
        return try await real.upsertIfUnchanged(task, since: updatedAt)
    }
    func fetchAll() async throws -> [Task] { try await real.fetchAll() }
    func fetch(id: String) async throws -> Task? { try await real.fetch(id: id) }
    func setNotifyBeforeIfNull(id: String, value: Int) async throws { try await real.setNotifyBeforeIfNull(id: id, value: value) }
    func restampIfUnchanged(id: String, from: Date, to: Date) async throws -> Bool { try await real.restampIfUnchanged(id: id, from: from, to: to) }
    func delete(id: String) async throws { try await real.delete(id: id) }
    func replaceAll(_ tasks: [Task]) async throws { try await real.replaceAll(tasks) }
    func replaceAll(_ tasks: [Task], queueing items: [SyncQueueItem], sparing spared: Set<String>,
                    deletingLeftOut makeDelete: @Sendable (String) -> SyncQueueItem) async throws {
        try await real.replaceAll(tasks, queueing: items, sparing: spared, deletingLeftOut: makeDelete)
    }
    func observeAll() -> AsyncThrowingStream<[Task], Error> { real.observeAll() }
}

@MainActor
private final class Device {
    nonisolated static let token = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    let repo: GRDBTaskRepository, engineTasks: GatedTasks, storeTasks: GatedTasks
    let queue: GRDBSyncQueueRepository, engine: SyncEngine, store: TaskStore

    init(_ name: String, _ server: ReplayServer, _ clock: ReplayClock, skew: TimeInterval = 0) throws {
        let db = try AppDatabase.inMemory()
        let defaults = UserDefaults(suiteName: "replay-\(UUID().uuidString)")!
        let now: @Sendable () -> Date = { clock.now.addingTimeInterval(skew) }
        repo = GRDBTaskRepository(db, now: now)
        engineTasks = GatedTasks(repo); storeTasks = GatedTasks(repo)
        queue = GRDBSyncQueueRepository(db)
        engine = SyncEngine(client: PocketBaseClient(baseURL: "https://replay.test", executor: server),
                            tasks: engineTasks, queue: queue, cursor: SyncCursor(defaults: defaults), deviceId: name,
                            tokenProvider: { Self.token }, now: now, throttleMs: 0)
        store = TaskStore(repository: storeTasks, smartViewRepository: GRDBSmartViewRepository(db),
                          archiveRepository: GRDBArchiveRepository(db), trashRepository: GRDBTrashRepository(db),
                          defaults: defaults, clock: now, syncQueue: queue)
    }
    func task() async throws -> Task { try #require(try await repo.fetch(id: "a")) }
    func edit(_ title: String) async throws { var t = try await task(); t.title = title; try await store.save(t) }
    func sync() async { let r = await engine.sync(trigger: .foreground); #expect(r.error == nil && !r.skipped) }
    func push() async { let r = await engine.pushNow(); #expect(r.error == nil && !r.skipped) }
}

@MainActor
@Suite(.serialized)
struct SyncConvergenceTests {
    private let clock = ReplayClock()
    private let server: ReplayServer
    init() { server = ReplayServer(clock: clock) }

    /// Both devices hold the original, synced a minute before the replay starts.
    private func devices(skewB: TimeInterval = 0) async throws -> (Device, Device) {
        clock.at(-60)
        await server.put(task: "a", title: "Original", stamp: clock.now, device: "seed")
        let a = try Device("A", server, clock), b = try Device("B", server, clock, skew: skewB)
        await a.sync(); await b.sync()
        return (a, b)
    }

    /// Two more full syncs on each device, 30 seconds apart, then: nothing queued, and everyone agrees.
    private func expectEveryoneHolds(_ title: String, saved: Bool = false, _ a: Device, _ b: Device) async throws {
        for _ in 0..<2 { clock.advance(30); await a.sync(); await b.sync() }
        let (rowA, rowB) = (try await a.task(), try await b.task())
        #expect(try await a.queue.all().isEmpty); #expect(try await b.queue.all().isEmpty)
        #expect(await server.text("a", "title") == title, "server")
        #expect(rowA.title == title, "device A"); #expect(rowB.title == title, "device B")
        #expect((await server.text("a", "saved_at") != "") == saved, "server placement")
        #expect(rowA.isSaved == saved, "device A placement"); #expect(rowB.isSaved == saved, "device B placement")
    }

    // FindingClockBehind. Skew 20: B's clock runs 20 seconds ahead. Skew 0 is the control.
    @Test(arguments: [20.0, 0.0]) func clockBehind(skewB: TimeInterval) async throws {
        let (a, b) = try await devices(skewB: skewB)
        clock.at(5); try await b.edit("B edit"); await b.push()
        clock.at(15); await server.put(task: "other", title: "Another task", stamp: clock.now, device: "C")
        await a.sync()
        #expect(try await a.task().title == "B edit")
        clock.at(20); try await a.edit("A edit")
        try await expectEveryoneHolds("A edit", a, b)
    }

    // FindingFastClock. A client a year fast, or the same client on time (the control).
    @Test(arguments: [true, false]) func fastClock(isFast: Bool) async throws {
        let (a, b) = try await devices()
        clock.at(5); try await a.edit("A edit")
        clock.at(6); await server.put(task: "a", title: "Fast clock", stamp: clock.now.addingTimeInterval(isFast ? 31_536_000 : 0), device: "C")
        await b.sync(); await a.sync()
        try await expectEveryoneHolds(isFast ? "A edit" : "Fast clock", a, b)
    }

    // A's unsent edit has already lost to B's newer one when the fast clock saves, or there is no fast clock
    // (the control). A must not bring its older edit back.
    @Test(arguments: [true, false]) func fastClockAfterAnEditLost(isFast: Bool) async throws {
        let (a, b) = try await devices()
        clock.at(5); try await a.edit("A edit")
        clock.at(10); try await b.edit("B edit"); await b.push()
        await a.engine.applyRealtime(rawData: try #require(await server.events.last))
        #expect(try await a.task().title == "B edit")
        clock.at(12)
        if isFast { await server.put(task: "a", title: "Fast clock", stamp: clock.now.addingTimeInterval(31_536_000), device: "C") }
        await b.sync(); await a.sync()
        try await expectEveryoneHolds("B edit", a, b)
    }

    // Two edits waiting on A when the fast clock saves, and a push that ends between them (or doesn't, the control).
    // The first edit goes up stamped after the fast clock's save, and must not then read as newer than the second.
    @Test(arguments: [true, false]) func fastClockOverTwoEdits(endsBetween: Bool) async throws {
        let (a, b) = try await devices()
        clock.at(5); try await a.edit("A edit 1")
        clock.at(6); try await a.edit("A edit 2")
        clock.at(7); await server.put(task: "a", title: "Fast clock", stamp: clock.now.addingTimeInterval(31_536_000), device: "C")
        await b.sync()
        if endsBetween { await server.getBusy(afterWrites: 1) }
        await a.sync()
        #expect(await server.statuses == (endsBetween ? [204, 429] : [204, 204]))
        try await expectEveryoneHolds("A edit 2", a, b)
    }

    enum Landing: CaseIterable { case duringPull, duringEvent, afterPull }
    // FindingRemoteSaveOverEdit. B moves the task to Saved while a remote copy is being saved over its row, or after (the control).
    @Test(arguments: Landing.allCases) func remoteSaveOverEdit(_ landing: Landing) async throws {
        let (a, b) = try await devices()
        clock.at(5); try await a.edit("A edit"); await a.push()
        clock.at(10)
        let moveToSaved: @Sendable () async throws -> Void = { _ = try await b.store.moveToSaved(try await b.task()) }
        switch landing {
        case .duringPull: b.engineTasks.beforeNextSave(moveToSaved); await b.sync()
        case .duringEvent:
            b.engineTasks.beforeNextSave(moveToSaved)
            await b.engine.applyRealtime(rawData: try #require(await server.events.last))
        case .afterPull: await b.sync(); try await moveToSaved()
        }
        // Through a gate, B moves the original to Saved, so B's edit carries the original title.
        try await expectEveryoneHolds(landing == .afterPull ? "A edit" : "Original", saved: true, a, b)
    }

    // FindingOlderEventOverPull. A pull lands while an older event is being saved, or after it (the control).
    @Test(arguments: [true, false]) func olderEventOverPull(overlaps: Bool) async throws {
        let (a, b) = try await devices()
        clock.at(5); try await a.edit("first"); clock.at(6); try await a.edit("second"); await a.push()
        let events = await server.events
        try #require(events.count == 2)
        clock.at(20); await server.put(task: "other", title: "Another task", stamp: clock.now, device: "C")
        if overlaps { b.engineTasks.beforeNextSave { await b.sync() } }
        await b.engine.applyRealtime(rawData: events[0])   // the second event is lost
        if !overlaps { await b.sync() }
        try await expectEveryoneHolds("second", a, b)
    }

    // FindingPushBeforeRowSave. A push runs just before the edit's write, or after it (the control).
    @Test(arguments: [true, false]) func pushBeforeRowSave(overlaps: Bool) async throws {
        let (a, b) = try await devices()
        clock.at(5)
        if overlaps { a.storeTasks.beforeNextSave { await a.push() } }
        _ = try await a.store.moveToSaved(try await a.task())
        if !overlaps { await a.push() }
        try await expectEveryoneHolds("Original", saved: true, a, b)
    }
}
