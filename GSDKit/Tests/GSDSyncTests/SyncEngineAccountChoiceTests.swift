import Testing
import Foundation
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// Sign-in saves the new account's token before the app asks what to do with the tasks already on
/// the device. Any sync trigger in that gap ran as the new account and uploaded every local task
/// to it. The engine now sends and writes nothing for an account the app hasn't accepted
/// (docs/2026-12-19-account-choice-hold.md).
struct SyncEngineAccountChoiceTests {
    /// The account signing in, `u2`. It counts every request, so "sent nothing" is checkable.
    final class Server: RequestExecuting, @unchecked Sendable {
        private var records: [String: String] = [:]   // task_id to record id
        private(set) var requests: [String] = []
        private(set) var deletedPaths: [String] = []
        var uploadedIds: [String] { records.keys.sorted() }

        func hold(_ taskId: String) { records[taskId] = "rec-\(taskId)" }

        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.append("\(request.httpMethod ?? "GET") \(request.url!.path)")
            func response(_ body: String) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if request.url!.path.hasSuffix("/auth-refresh") {
                return response(#"{"token":"fresh","record":{"id":"u2","email":"e@x"}}"#)
            }
            if request.httpMethod == "DELETE" {
                let path = request.url!.path
                deletedPaths.append(path)
                records = records.filter { !path.hasSuffix($0.value) }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
            }
            if request.httpMethod == "POST" {
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                let taskId = body?["task_id"] as? String ?? "unknown"
                records[taskId] = "rec-\(taskId)"
                return response(#"{"id":"rec-\#(taskId)","task_id":"\#(taskId)","title":"t","urgent":false,"important":false}"#)
            }
            let items = records.map {
                #"{"task_id":"\#($0.key)","id":"\#($0.value)","title":"t","urgent":false,"important":false,"client_updated_at":"2020-01-01T00:00:00.000Z"}"#
            }.joined(separator: ",")
            return response(#"{"page":1,"perPage":200,"totalItems":\#(records.count),"totalPages":1,"items":[\#(items)]}"#)
        }
    }

    /// The account the app has accepted for this device's tasks, as `gsd.lastOwnerId` holds it.
    final class Accepted: @unchecked Sendable {
        private let lock = NSLock()
        private var owner: String?
        init(_ owner: String?) { self.owner = owner }
        func accept(_ owner: String) { lock.withLock { self.owner = owner } }
        func holds(_ candidate: String) -> Bool { lock.withLock { owner == candidate } }
    }

    // token with id "u2"
    private static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUyIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    private static let ownerKey = "gsd.sync.cursorOwner"

    private struct Stack {
        let engine: SyncEngine
        let tasks: GRDBTaskRepository
        let queue: GRDBSyncQueueRepository
        let server: Server
        let cursor: SyncCursor
        let defaults: UserDefaults
        let accepted: Accepted
    }

    /// A device whose tasks belong to `accepted` (nil when the app has accepted no account), now
    /// holding a `u2` token. Its cursor is `u1`'s, as after a session the server ended.
    private func setup(localTasks: [String] = [], accepted owner: String?,
                       queuedDeletes: [String] = []) async throws -> Stack {
        let db = try AppDatabase.inMemory()
        let tasks = GRDBTaskRepository(db)
        let queue = GRDBSyncQueueRepository(db)
        for id in queuedDeletes {
            try await queue.enqueue(SyncQueueItem(id: UUID().uuidString, taskId: id, operation: .delete,
                                                  timestamp: 1_900_000_000_000, payload: nil, status: .pending))
        }
        for id in localTasks {
            try await tasks.upsert(Task(id: id, title: id, urgent: false, important: false,
                                        createdAt: Date(timeIntervalSince1970: 1),
                                        updatedAt: Date(timeIntervalSince1970: 1)))
        }
        let defaults = UserDefaults(suiteName: "choice.\(UUID().uuidString)")!
        let cursor = SyncCursor(defaults: defaults)
        cursor.advance(maxApplied: Date(timeIntervalSince1970: 1_900_000_000))   // this device has synced
        defaults.set("u1", forKey: Self.ownerKey)
        let server = Server()
        let accepted = Accepted(owner)
        let engine = SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                                tasks: tasks, queue: queue,
                                tombstones: GRDBTombstoneRepository(db), cursor: cursor,   // the app's initializer
                                deviceId: "dev-A", tokenProvider: { Self.jwt }, rawToken: { Self.jwt },
                                now: { Date(timeIntervalSince1970: 2_000_000_000) }, throttleMs: 0,
                                history: GRDBSyncHistoryRepository(db),
                                accountAccepted: { accepted.holds($0) })
        return Stack(engine: engine, tasks: tasks, queue: queue, server: server, cursor: cursor,
                     defaults: defaults, accepted: accepted)
    }

    // MARK: Held

    // A session the server ended leaves a mark that the next sign-in clears. A held run isn't that
    // sign-in yet, so the mark is still there for the run that's accepted.
    @Test func aHeldRunLeavesTheEndedSessionMark() async throws {
        let stack = try await setup(localTasks: ["a"], accepted: "u1")
        stack.cursor.markSessionEnded()
        _ = await stack.engine.sync(trigger: .foreground)
        _ = await stack.engine.pushNow()
        #expect(stack.cursor.sessionEnded())
    }

    @Test func aSyncForAnAccountNobodyAcceptedSendsNothing() async throws {
        let stack = try await setup(localTasks: ["a", "b"], accepted: "u1")
        let result = await stack.engine.sync(trigger: .foreground)
        #expect(stack.server.requests.isEmpty)
        #expect(result.awaitingAccountChoice)
        #expect(result.notSignedIn)   // so an older caller reads "no session", never "a clean sync"
        #expect(result.error == nil)
        #expect(try await stack.queue.all().isEmpty)   // nothing was seeded for upload
    }

    // The old account's cursor belongs to the tasks on the device. "Cancel" signs out, and the
    // account that returns must find it as it was.
    @Test func aHeldRunLeavesTheOtherAccountsCursorAlone() async throws {
        let stack = try await setup(localTasks: ["a"], accepted: "u1")
        let before = stack.cursor.load()
        _ = await stack.engine.sync(trigger: .foreground)
        _ = await stack.engine.pushNow()
        #expect(stack.cursor.load() == before)
        #expect(stack.defaults.string(forKey: Self.ownerKey) == "u1")
    }

    @Test func aPushForAnAccountNobodyAcceptedSendsNothing() async throws {
        let stack = try await setup(accepted: "u1")
        let task = Task(id: "a", title: "a", urgent: false, important: false,
                        createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1))
        try await stack.tasks.upsert(task)
        try await stack.queue.enqueue(SyncQueueItem(id: "q1", taskId: "a", operation: .create, timestamp: 1, payload: task))
        let result = await stack.engine.pushNow()
        #expect(stack.server.requests.isEmpty)
        #expect(result.awaitingAccountChoice && result.notSignedIn)
        #expect(try await stack.queue.all().count == 1)
    }

    @Test func aReplaceFlushForAnAccountNobodyAcceptedSendsNothing() async throws {
        let stack = try await setup(accepted: "u1", queuedDeletes: ["x"])
        stack.server.hold("x")
        let result = await stack.engine.flushDeletes()
        #expect(stack.server.requests.isEmpty)
        #expect(result.awaitingAccountChoice)
        #expect(try await stack.queue.all().count == 1)
    }

    // The app wipes the device when an erase reports "not signed in", and account deletion reads
    // that as an account with nothing to erase. A held erase has to read as a failure to both.
    @Test func anEraseForAnAccountNobodyAcceptedFailsAndDeletesNothing() async throws {
        let stack = try await setup(localTasks: ["a"], accepted: "u1", queuedDeletes: ["x"])
        stack.server.hold("x")
        let result = await stack.engine.eraseAllRemote()
        #expect(stack.server.requests.isEmpty)
        #expect(result.awaitingAccountChoice)
        #expect(result.error != nil)
        #expect(!result.notSignedIn)
        #expect(AccountDeleter.ErasePass(result) == .failed)
        #expect(try await stack.queue.all().count == 1)
    }

    @Test func aRealtimeEventForAnAccountNobodyAcceptedWritesNothing() async throws {
        let stack = try await setup(accepted: "u1")
        let event = #"{"action":"create","record":{"task_id":"z","owner":"u2","title":"theirs","client_updated_at":"2033-05-18T03:33:20.000Z","device_id":"dev-B"}}"#
        await stack.engine.applyRealtime(rawData: event)
        #expect(try await stack.tasks.fetch(id: "z") == nil)
    }

    // A delete event carries no usable owner check of its own, so it's held by the session's owner.
    @Test func aRealtimeDeleteForAnAccountNobodyAcceptedRemovesNothing() async throws {
        let stack = try await setup(localTasks: ["a"], accepted: "u1")
        let event = #"{"action":"delete","record":{"task_id":"a","owner":"","title":"a","client_updated_at":"2033-05-18T03:33:20.000Z","device_id":"dev-B"}}"#
        await stack.engine.applyRealtime(rawData: event)
        #expect(try await stack.tasks.fetch(id: "a") != nil)
    }

    // Between the token landing and the app's first decision, nothing is accepted at all.
    @Test func aFirstSignInWaitsForTheAppToAccept() async throws {
        let stack = try await setup(localTasks: ["a"], accepted: nil)
        let result = await stack.engine.sync(trigger: .foreground)
        #expect(stack.server.requests.isEmpty)
        #expect(result.awaitingAccountChoice)
    }

    @Test func aHeldRunRecordsNoHistory() async throws {
        let stack = try await setup(localTasks: ["a"], accepted: "u1")
        _ = await stack.engine.sync(trigger: .manual)
        _ = await stack.engine.pushNow()
        #expect(await stack.engine.recentHistory().isEmpty)
    }

    // MARK: Accepted

    @Test func onceTheAccountIsAcceptedTheSyncRuns() async throws {
        let stack = try await setup(localTasks: ["a", "b"], accepted: "u1")
        _ = await stack.engine.sync(trigger: .foreground)
        stack.accepted.accept("u2")
        let result = await stack.engine.sync(trigger: .signIn)
        #expect(!result.awaitingAccountChoice && !result.notSignedIn)
        #expect(stack.server.uploadedIds == ["a", "b"])
        #expect(try await stack.tasks.fetchAll().map(\.id).sorted() == ["a", "b"])
    }

    // A held run mustn't spend the sign-in drop or forget the cursor. The accepted run still does
    // both first, so the old account's queued delete never reaches the new account.
    @Test func theSignInDropStillRunsFirstAfterAHeldRun() async throws {
        let stack = try await setup(accepted: "u1", queuedDeletes: ["x"])
        stack.server.hold("x")
        await stack.engine.beginSignIn(previousOwner: "u1")
        _ = await stack.engine.sync(trigger: .foreground)   // held
        _ = await stack.engine.pushNow()                    // held
        stack.accepted.accept("u2")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(stack.server.deletedPaths.isEmpty)
        #expect(stack.server.uploadedIds == ["x"])
    }

    @Test func anEraseRunsOnceTheAccountIsAccepted() async throws {
        let stack = try await setup(accepted: "u2")
        stack.server.hold("x")
        let result = await stack.engine.eraseAllRemote()
        #expect(result.error == nil && !result.awaitingAccountChoice)
        #expect(stack.server.deletedPaths.count == 1)
    }

    @Test func aRealtimeEventLandsOnceTheAccountIsAccepted() async throws {
        let stack = try await setup(accepted: "u2")
        let event = #"{"action":"create","record":{"task_id":"z","owner":"u2","title":"mine","client_updated_at":"2033-05-18T03:33:20.000Z","device_id":"dev-B"}}"#
        await stack.engine.applyRealtime(rawData: event)
        #expect(try await stack.tasks.fetch(id: "z") != nil)
    }
}
