import Testing
import Foundation
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// An account that lists what it was sent: creates are stored, nothing else is supported.
actor UniqueServer: RequestExecuting {
    private var records: [String: [String: Any]] = [:]
    private var posts = 0
    func taskIds() -> [String] { records.values.compactMap { $0["task_id"] as? String }.sorted() }
    func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        func reply(_ status: Int, _ body: Data) -> (Data, HTTPURLResponse) {
            (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if path.hasSuffix("/auth-refresh") { return reply(200, Data(#"{"token":"fresh","record":{"id":"u1","email":"e@x"}}"#.utf8)) }
        if method == "GET" {
            let items = Array(records.values)
            return reply(200, try JSONSerialization.data(withJSONObject: ["page": 1, "perPage": 200, "totalItems": items.count, "totalPages": 1, "items": items]))
        }
        if method == "POST", var body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] {
            posts += 1; body["id"] = "rec\(posts)"; records["rec\(posts)"] = body
            return reply(200, try JSONSerialization.data(withJSONObject: body))
        }
        return reply(400, Data(#"{"message":"unexpected"}"#.utf8))
    }
}

/// TaskStore saves a new task and its queue row in one write, so a push sees both or neither. A push
/// that runs just before that write must send nothing, and the next one must send the task.
struct SyncEngineQueueWindowTests {
    private static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"

    @MainActor private func rig(server: any RequestExecuting)
        throws -> (store: TaskStore, tasks: GatedTasks, engine: SyncEngine) {
        let db = try AppDatabase.inMemory()
        let queue = GRDBSyncQueueRepository(db)
        let tasks = GatedTasks(GRDBTaskRepository(db))
        let store = TaskStore(repository: tasks, smartViewRepository: GRDBSmartViewRepository(db),
                              archiveRepository: GRDBArchiveRepository(db), trashRepository: GRDBTrashRepository(db),
                              defaults: UserDefaults(suiteName: "window.\(UUID().uuidString)")!,
                              clock: { WireDate.parse("2026-11-19T17:45:00.000Z")! }, syncQueue: queue)
        let cursor = SyncCursor(defaults: UserDefaults(suiteName: "window.\(UUID().uuidString)")!)
        cursor.advance(maxApplied: Date(timeIntervalSince1970: 1_000)); cursor.markBackfilled()   // a synced device
        let engine = SyncEngine(client: PocketBaseClient(baseURL: "https://guarded.test", executor: server),
                                tasks: tasks, queue: queue, tombstones: GRDBTombstoneRepository(db), cursor: cursor,
                                deviceId: "ios", tokenProvider: { Self.jwt }, rawToken: { Self.jwt },
                                now: { WireDate.parse("2026-11-19T18:00:00.000Z")! }, throttleMs: 0, accountAccepted: { _ in true })
        return (store, tasks, engine)
    }

    private func task(_ id: String) -> Task {
        Task(id: id, title: "task \(id)", urgent: false, important: false,
             createdAt: WireDate.parse("2026-11-01T00:00:00.000Z")!, updatedAt: WireDate.parse("2026-11-01T00:00:00.000Z")!)
    }

    @Test("a push just before create's write keeps the new task")
    @MainActor func createWindow() async throws {
        let server = UniqueServer()
        let r = try rig(server: server)
        r.tasks.beforeNextSave { _ = try await r.engine.push(token: Self.jwt, owner: "u1") }
        try await r.store.create(task("n1"))
        _ = await r.engine.sync(trigger: .periodic)
        #expect(try await r.tasks.fetch(id: "n1") != nil)
        #expect(await server.taskIds() == ["n1"])
    }
}
