import Testing
import Foundation
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// B-44. `client_updated_at` comes from the writing device's clock, so a skewed or forged far-future
/// stamp must not win forever. As on the web, push and tombstones treat it as never newer
/// (`isRemoteNewer`, `isRemoteNewerThanArchive`). Ingestion stores the server's time for it, where the
/// web stores its own clock plus 5 minutes (`RemoteStamp`).
struct SyncEngineClockSkewTests {
    final class Executor: RequestExecuting, @unchecked Sendable {
        var json = #"{"page":1,"perPage":200,"totalItems":0,"totalPages":1,"items":[]}"#
        private(set) var writes: [String] = []
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let method = request.httpMethod ?? "GET"
            if method != "GET" { writes.append(method) }
            let body = method == "GET" ? json : #"{"id":"rec_a","task_id":"a","title":"t","urgent":false,"important":false}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    // token with id "u1"
    private static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    private static let now = Date(timeIntervalSince1970: 2_000_000_000)   // 2033-05-18T03:33:20Z
    private static let savedAt = Date(timeIntervalSince1970: 1_999_999_980)   // the server's `updated`: now - 20 seconds
    private static let updated = "2033-05-18T03:33:00.000Z"                    // the same, on the wire
    private static let farFuture = "2099-01-01T00:00:00.000Z"
    private static let withinWindow = "2033-05-18T03:35:20.000Z"          // now + 2 minutes
    private static let buriedAt = Date(timeIntervalSince1970: 1_900_000_000)
    private static let epoch = "1970-01-01 00:00:00.000Z"

    private func engine(_ db: AppDatabase, _ exec: Executor = Executor(), clockOffset: TimeInterval = 0) -> SyncEngine {
        SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: exec),
                   tasks: GRDBTaskRepository(db), queue: GRDBSyncQueueRepository(db),
                   tombstones: GRDBTombstoneRepository(db),
                   cursor: SyncCursor(defaults: UserDefaults(suiteName: "t.\(UUID().uuidString)")!),
                   deviceId: "dev-A", tokenProvider: { Self.jwt }, rawToken: { Self.jwt },
                   now: { Self.now.addingTimeInterval(clockOffset) }, throttleMs: 0, accountAccepted: { _ in true })
    }
    private func task(_ id: String = "a", updatedAt: Date = Date(timeIntervalSince1970: 1)) -> Task {
        Task(id: id, title: "local", urgent: false, important: false,
             createdAt: Date(timeIntervalSince1970: 1), updatedAt: updatedAt)
    }
    private func record(_ id: String = "a", updated: String) -> String {
        #"{"id":"rec_\#(id)","task_id":"\#(id)","owner":"u1","title":"remote","urgent":false,"important":false,"client_updated_at":"\#(updated)","device_id":"dev-B","updated":"\#(SyncEngineClockSkewTests.updated)"}"#
    }
    private func listing(updated: String) -> Executor {
        let exec = Executor()
        exec.json = #"{"page":1,"perPage":200,"totalItems":1,"totalPages":1,"items":[\#(record(updated: updated))]}"#
        return exec
    }
    private func realtime(updated: String) -> String {
        #"{"action":"update","record":\#(record(updated: updated))}"#
    }

    // MARK: Push

    // Web `pb-push.test.ts`: a poisoned record must not block a real local edit, or nothing heals it.
    @Test func pushOverwritesARemoteWithAFarFutureStamp() async throws {
        let db = try AppDatabase.inMemory(); let queue = GRDBSyncQueueRepository(db)
        let exec = listing(updated: Self.farFuture)
        let edit = task(updatedAt: Self.now.addingTimeInterval(-60))
        try await queue.enqueue(SyncQueueItem(id: "q1", taskId: "a", operation: .update, timestamp: 1, payload: edit))
        let (pushed, failed) = try await engine(db, exec).push(token: Self.jwt, owner: "u1")
        #expect(exec.writes == ["PATCH"])
        #expect(pushed == 1 && failed == 0)
    }

    @Test func pushStillDropsAnEditOlderThanAStampInsideTheWindow() async throws {
        let db = try AppDatabase.inMemory(); let queue = GRDBSyncQueueRepository(db)
        let exec = listing(updated: Self.withinWindow)
        let edit = task(updatedAt: Self.now.addingTimeInterval(-60))
        try await queue.enqueue(SyncQueueItem(id: "q1", taskId: "a", operation: .update, timestamp: 1, payload: edit))
        _ = try await engine(db, exec).push(token: Self.jwt, owner: "u1")
        #expect(exec.writes.isEmpty)
        #expect(try await queue.pending().isEmpty)
    }

    // The edit is newer than the server's save, so it already beats the copy other devices hold.
    @Test func anEditMadeAfterTheFarFutureSaveKeepsItsStamp() async throws {
        let db = try AppDatabase.inMemory(); let queue = GRDBSyncQueueRepository(db)
        let edit = task(updatedAt: Self.now.addingTimeInterval(-5))
        try await queue.enqueue(SyncQueueItem(id: "q1", taskId: "a", operation: .update, timestamp: 1, payload: edit))
        let server = HealingExecutor(stamp: Self.farFuture)
        _ = try await syncingEngine(db, server).push(token: Self.jwt, owner: "u1")
        #expect(server.stamp == WireDate.format(edit.updatedAt))
    }

    // MARK: Pull and realtime ingestion

    @Test func pullStoresANewFarFutureRecordAtTheServersTime() async throws {
        let db = try AppDatabase.inMemory()
        _ = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        let stored = try await GRDBTaskRepository(db).fetch(id: "a")
        #expect(stored?.title == "remote")
        #expect(stored?.updatedAt == Self.savedAt)   // a stored 2099 would beat every later edit
    }

    @Test func pullAppliesAFarFutureRecordOverALiveRowAtTheServersTime() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(task())
        let (applied, conflicts, _) = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        let stored = try await tasks.fetch(id: "a")
        #expect(applied == 1 && conflicts == 1)
        #expect(stored?.title == "remote")
        #expect(stored?.updatedAt == Self.savedAt)
    }

    // Finding 2 of the sync convergence model: each device used to cap by its own clock when it pulled.
    @Test func twoDevicesStoreTheSameStampWhateverTheirClocksSay() async throws {
        var stamps: [Date?] = []
        for offset in [-240.0, 0, 86_400] {
            let db = try AppDatabase.inMemory()
            _ = try await engine(db, listing(updated: Self.farFuture), clockOffset: offset).pull(token: Self.jwt, since: Self.epoch)
            stamps.append(try await GRDBTaskRepository(db).fetch(id: "a")?.updatedAt)
        }
        #expect(stamps == [Self.savedAt, Self.savedAt, Self.savedAt])
    }

    // An event or a listing with no usable `updated` falls back to this device's clock.
    @Test func withoutAServerTimeAFarFutureRecordComesDownToFiveMinutesAhead() async throws {
        let db = try AppDatabase.inMemory()
        let event = realtime(updated: Self.farFuture).replacingOccurrences(of: Self.updated, with: "")
        await engine(db).applyRealtime(rawData: event)
        #expect(try await GRDBTaskRepository(db).fetch(id: "a")?.updatedAt == Self.now.addingTimeInterval(300))
    }

    @Test func pullLeavesAStampInsideTheWindowAlone() async throws {
        let db = try AppDatabase.inMemory()
        _ = try await engine(db, listing(updated: Self.withinWindow)).pull(token: Self.jwt, since: Self.epoch)
        #expect(try await GRDBTaskRepository(db).fetch(id: "a")?.updatedAt == WireDate.parse(Self.withinWindow))
    }

    @Test func realtimeAppliesAFarFutureRecordOverALiveRowAtTheServersTime() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(task())
        await engine(db).applyRealtime(rawData: realtime(updated: Self.farFuture))
        let stored = try await tasks.fetch(id: "a")
        #expect(stored?.title == "remote")
        #expect(stored?.updatedAt == Self.savedAt)
    }

    @Test func realtimeStoresANewFarFutureRecordAtTheServersTime() async throws {
        let db = try AppDatabase.inMemory()
        await engine(db).applyRealtime(rawData: realtime(updated: Self.farFuture))
        #expect(try await GRDBTaskRepository(db).fetch(id: "a")?.updatedAt == Self.savedAt)
    }

    // MARK: A queued write (S-AND-02)

    /// A server that applies a PATCH, so a later listing shows the healed record.
    final class HealingExecutor: RequestExecuting, @unchecked Sendable {
        var title = "remote"
        var stamp: String
        private(set) var writes: [String] = []
        init(stamp: String) { self.stamp = stamp }
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let method = request.httpMethod ?? "GET"
            func response(_ body: String) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let record = #"{"id":"rec_a","task_id":"a","owner":"u1","title":"\#(title)","urgent":false,"important":false,"client_updated_at":"\#(stamp)","device_id":"dev-B","updated":"\#(SyncEngineClockSkewTests.updated)"}"#
            guard method != "GET" else { return response(#"{"page":1,"perPage":200,"totalItems":1,"totalPages":1,"items":[\#(record)]}"#) }
            writes.append(method)
            let sent = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let body = sent?["data"] as? [String: Any] ?? sent   // the guarded route wraps the record in `data`
            title = body?["title"] as? String ?? title
            stamp = body?["client_updated_at"] as? String ?? stamp
            return response(#"{"id":"rec_a","task_id":"a","title":"\#(title)","urgent":false,"important":false}"#)
        }
    }
    private static let editedAt = now.addingTimeInterval(-60)
    private func edit() -> Task {
        Task(id: "a", title: "my edit", urgent: false, important: false,
             createdAt: Date(timeIntervalSince1970: 1), updatedAt: Self.editedAt)
    }
    private func queuedEdit(status: SyncQueueItem.Status = .pending, operation: SyncQueueItem.Operation = .update) -> SyncQueueItem {
        status == .failed
            ? SyncQueueItem(id: "q1", taskId: "a", operation: operation, timestamp: 1, retryCount: 5, payload: edit(),
                            status: .failed, lastAttemptAt: 1, failedAt: 1)
            : SyncQueueItem(id: "q1", taskId: "a", operation: operation, timestamp: 1, payload: edit())
    }
    private func syncingEngine(_ db: AppDatabase, _ exec: any RequestExecuting) -> SyncEngine {
        let cursor = SyncCursor(defaults: UserDefaults(suiteName: "t.\(UUID().uuidString)")!)
        cursor.advance(maxApplied: Date(timeIntervalSince1970: 1_000))   // not a first sync, so no seed
        return SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: exec),
                          tasks: GRDBTaskRepository(db), queue: GRDBSyncQueueRepository(db),
                          tombstones: GRDBTombstoneRepository(db), cursor: cursor,
                          deviceId: "dev-A", tokenProvider: { Self.jwt }, rawToken: { Self.jwt }, now: { Self.now }, throttleMs: 0, accountAccepted: { _ in true })
    }

    // iOS pulls before it pushes, so the pull would overwrite the edit still in the queue. The
    // web pushes first and never sees this. The outcome has to match: the edit everywhere.
    @Test func aQueuedEditSurvivesAFarFutureRemoteAndHealsTheServer() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit())
        let server = HealingExecutor(stamp: Self.farFuture)
        let engine = syncingEngine(db, server)

        let first = await engine.sync(trigger: .periodic)
        #expect(first.error == nil && first.pulled == 0)
        #expect(server.writes == ["PATCH"])
        #expect(server.title == "my edit")                                  // the server has the edit
        let stored = try await tasks.fetch(id: "a")
        // So does this device. The edit was made 40 seconds before the server saved the far-future copy, so
        // it's stamped a millisecond after that, or a device holding that copy would keep it.
        let raised = "2033-05-18T03:33:00.001Z"
        #expect(stored?.title == "my edit" && WireDate.format(stored?.updatedAt) == raised)
        #expect(server.stamp == raised)

        let second = await engine.sync(trigger: .periodic)
        #expect(second.pulled == 0)                                         // the next pull is a no-op
        #expect(server.writes == ["PATCH"])
        #expect(try await tasks.fetch(id: "a")?.title == "my edit")
    }

    // A failed row isn't pushed this run, but overwriting the row would still lose the edit.
    @Test func aFailedEditSurvivesAFarFutureRemoteUntilARetryHealsTheServer() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit(status: .failed))
        let server = HealingExecutor(stamp: Self.farFuture)
        let engine = syncingEngine(db, server)

        _ = await engine.sync(trigger: .periodic)
        #expect(server.writes.isEmpty)
        #expect(try await tasks.fetch(id: "a")?.title == "my edit")

        _ = await engine.sync(trigger: .manual)                             // revives the failed row
        #expect(server.writes == ["PATCH"])
        #expect(server.title == "my edit")
        #expect(try await tasks.fetch(id: "a")?.title == "my edit")
    }

    @Test func aQueuedCreateAlsoHoldsOffAFarFutureRemote() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit(operation: .create))
        let (applied, conflicts, _) = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        #expect(applied == 0 && conflicts == 0)
        #expect(try await tasks.fetch(id: "a")?.title == "my edit")
    }

    @Test func aHeldRecordAdvancesNothing() async throws {
        let db = try AppDatabase.inMemory()
        try await GRDBTaskRepository(db).upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit())
        let (_, _, maxApplied) = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        #expect(maxApplied == nil)
    }

    @Test func realtimeLeavesARowWithAQueuedEditAlone() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit())
        await engine(db).applyRealtime(rawData: realtime(updated: Self.farFuture))
        let stored = try await tasks.fetch(id: "a")
        #expect(stored?.title == "my edit" && stored?.updatedAt == Self.editedAt)
    }

    @Test func realtimeLeavesARowWithAFailedEditAlone() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit(status: .failed))
        await engine(db).applyRealtime(rawData: realtime(updated: Self.farFuture))
        #expect(try await tasks.fetch(id: "a")?.title == "my edit")
    }

    // The hold is for an edit that push will send. A queued delete has no content to protect, so the
    // row still takes the copy. Pull is the place to pin this: realtime returns earlier for a delete.
    @Test func aQueuedDeleteDoesNotHoldOffAFarFutureRemote() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit(operation: .delete))
        let (applied, _, _) = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        let stored = try await tasks.fetch(id: "a")
        #expect(applied == 1)
        #expect(stored?.title == "remote" && stored?.updatedAt == Self.savedAt)
    }

    // Only the far-future case changes: a stamp inside the window follows today's rules.
    @Test func aQueuedEditDoesNotHoldOffAStampInsideTheWindow() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(edit())
        try await GRDBSyncQueueRepository(db).enqueue(queuedEdit())
        let (applied, conflicts, _) = try await engine(db, listing(updated: Self.withinWindow)).pull(token: Self.jwt, since: Self.epoch)
        #expect(applied == 1 && conflicts == 1)
        #expect(try await tasks.fetch(id: "a")?.updatedAt == WireDate.parse(Self.withinWindow))
    }

    // A local row already at the server's time equals the stamp this copy counts as, so comparing the raw
    // stamp here would wrongly apply it. S-AND's mutation of the compare survived without this test.
    @Test func aLocalRowAtTheServersTimeIsANoOpAgainstAFarFutureRemote() async throws {
        let db = try AppDatabase.inMemory(); let tasks = GRDBTaskRepository(db)
        try await tasks.upsert(task(updatedAt: Self.savedAt))
        let (applied, conflicts, _) = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        #expect(applied == 0 && conflicts == 0)
        #expect(try await tasks.fetch(id: "a")?.title == "local")
    }

    // MARK: Tombstones

    // Web `pb-pull.test.ts`: comparing the capped value instead would resurrect the tombstone.
    @Test func pullLeavesAnArchivedTaskArchivedWhenTheRemoteStampIsFarFuture() async throws {
        let db = try AppDatabase.inMemory()
        try await GRDBArchiveRepository(db).archive(task(), at: Self.buriedAt)
        let (applied, _, _) = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        #expect(applied == 0)
        #expect(try await GRDBTaskRepository(db).fetch(id: "a") == nil)
        #expect(try await GRDBArchiveRepository(db).fetchAll().map(\.id) == ["a"])
    }

    @Test func pullLeavesATrashedTaskTrashedWhenTheRemoteStampIsFarFuture() async throws {
        let db = try AppDatabase.inMemory()
        try await GRDBTrashRepository(db).trash(task(), at: Self.buriedAt)
        _ = try await engine(db, listing(updated: Self.farFuture)).pull(token: Self.jwt, since: Self.epoch)
        #expect(try await GRDBTaskRepository(db).fetch(id: "a") == nil)
        #expect(try await GRDBTrashRepository(db).fetchAll().map(\.id) == ["a"])
    }

    @Test func realtimeLeavesAnArchivedTaskArchivedWhenTheRemoteStampIsFarFuture() async throws {
        let db = try AppDatabase.inMemory()
        try await GRDBArchiveRepository(db).archive(task(), at: Self.buriedAt)
        await engine(db).applyRealtime(rawData: realtime(updated: Self.farFuture))
        #expect(try await GRDBTaskRepository(db).fetch(id: "a") == nil)
        #expect(try await GRDBArchiveRepository(db).fetchAll().map(\.id) == ["a"])
    }

    @Test func pullBringsBackAnArchivedTaskWhenTheNewerStampIsInsideTheWindow() async throws {
        let db = try AppDatabase.inMemory()
        try await GRDBArchiveRepository(db).archive(task(), at: Self.buriedAt)
        _ = try await engine(db, listing(updated: Self.withinWindow)).pull(token: Self.jwt, since: Self.epoch)
        #expect(try await GRDBTaskRepository(db).fetch(id: "a")?.title == "remote")
        #expect(try await GRDBArchiveRepository(db).fetchAll().isEmpty)
    }
}
