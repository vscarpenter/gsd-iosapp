import Testing
import Foundation
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// A session the server ends never runs the sign-out path, so its pull cursor survives. When another
/// account signs in next, that cursor skips the first-sync seed, and reconcile reads every kept task
/// as deleted on the server. The cursor belongs to one account
/// (docs/2026-12-19-cursor-follows-account.md), as Android's `OwnerChange.adopt` has it.
struct SyncEngineAccountSwitchTests {
    /// The account signing in: it confirms `u2`, keeps what the client uploads, and records each
    /// list request's filter and each delete.
    final class NewAccountServer: RequestExecuting, @unchecked Sendable {
        private var records: [String: String] = [:]   // task_id to record id
        private(set) var listFilters: [String] = []
        private(set) var deletedPaths: [String] = []
        var uploadedIds: [String] { records.keys.sorted() }

        /// A record this account already holds.
        func hold(_ taskId: String) { records[taskId] = "rec-\(taskId)" }

        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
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
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            listFilters.append(query?.first { $0.name == "filter" }?.value ?? "")
            let items = records.map {
                #"{"task_id":"\#($0.key)","id":"\#($0.value)","title":"t","urgent":false,"important":false,"client_updated_at":"2020-01-01T00:00:00.000Z"}"#
            }.joined(separator: ",")
            return response(#"{"page":1,"perPage":200,"totalItems":\#(records.count),"totalPages":1,"items":[\#(items)]}"#)
        }
    }

    // token with id "u2"
    private static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUyIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    private static let ownerKey = "gsd.sync.cursorOwner"
    /// Only a pull from the beginning sends this. The listing index uses the `T` form.
    private static let pullFromEpoch = #"updated >= "1970-01-01 00:00:00.000Z""#

    private struct Stack {
        let engine: SyncEngine
        let tasks: GRDBTaskRepository
        let queue: GRDBSyncQueueRepository
        let server: NewAccountServer
        let cursor: SyncCursor
        let defaults: UserDefaults
    }

    /// A device that last synced as `cursorOwner` (nil for a build that stamped no owner), now holding
    /// a `u2` token. `queuedDeletes` are Trash deletes that the last account never pushed.
    private func setup(localTasks: [String] = [], cursorOwner: String?,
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
        let defaults = UserDefaults(suiteName: "switch.\(UUID().uuidString)")!
        let cursor = SyncCursor(defaults: defaults)
        cursor.advance(maxApplied: Date(timeIntervalSince1970: 1_900_000_000))   // this device has synced
        if let cursorOwner { defaults.set(cursorOwner, forKey: Self.ownerKey) }
        let server = NewAccountServer()
        let engine = SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                                tasks: tasks, queue: queue, cursor: cursor,
                                deviceId: "dev-A", tokenProvider: { Self.jwt },
                                now: { Date(timeIntervalSince1970: 2_000_000_000) }, throttleMs: 0)
        return Stack(engine: engine, tasks: tasks, queue: queue, server: server, cursor: cursor,
                     defaults: defaults)
    }

    @Test func keptTasksSurviveASwitchAfterAServerEndedSession() async throws {
        let stack = try await setup(localTasks: ["a", "b"], cursorOwner: "u1")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(try await stack.tasks.fetchAll().map(\.id).sorted() == ["a", "b"])
        #expect(stack.server.uploadedIds == ["a", "b"])
    }

    @Test func theNewAccountsOlderRecordsArePulledAfterASwitch() async throws {
        let stack = try await setup(cursorOwner: "u1")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(stack.server.listFilters.contains(Self.pullFromEpoch))
    }

    @Test func aPushOnlyRunAfterASwitchForgetsTheCursor() async throws {
        let stack = try await setup(cursorOwner: "u1")
        _ = await stack.engine.pushNow()
        #expect(stack.cursor.load() == nil)
    }

    // The sign-in drop decides by the cursor, so the cursor is forgotten before it runs. The old
    // account's queued delete then never reaches the new account, which can hold the same task id.
    @Test func aDeleteQueuedForTheOldAccountNeverReachesTheNewOne() async throws {
        let stack = try await setup(cursorOwner: "u1", queuedDeletes: ["x"])
        stack.server.hold("x")
        await stack.engine.beginSignIn(previousOwner: "u1")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(stack.server.deletedPaths.isEmpty)
        #expect(stack.server.uploadedIds == ["x"])
    }

    @Test func aPushOnlyRunAfterASwitchDropsTheOldAccountsDeletes() async throws {
        let stack = try await setup(cursorOwner: "u1", queuedDeletes: ["x"])
        stack.server.hold("x")
        await stack.engine.beginSignIn(previousOwner: "u1")
        _ = await stack.engine.pushNow()
        #expect(stack.server.deletedPaths.isEmpty)
        #expect(stack.cursor.rememberedDeletes() == ["x"])
        #expect(try await stack.queue.all().isEmpty)
    }

    @Test func theSameAccountsQueuedDeleteStillPushes() async throws {
        let stack = try await setup(cursorOwner: "u2", queuedDeletes: ["x"])
        stack.server.hold("x")
        await stack.engine.beginSignIn(previousOwner: "u2")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(stack.server.deletedPaths.count == 1)
        #expect(stack.server.uploadedIds.isEmpty)
    }

    // A rejected token keeps the cursor for its own account, so a queued delete still pushes
    // (docs/2026-11-07-resurrect-on-sight.md, section 7).
    @Test func theSameAccountKeepsItsCursor() async throws {
        let stack = try await setup(cursorOwner: "u2")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(!stack.server.listFilters.contains(Self.pullFromEpoch))
    }

    // An older build stamped no owner. Forgetting its cursor would seed and upload every task again.
    @Test func anUnstampedCursorIsKeptAndStamped() async throws {
        let stack = try await setup(cursorOwner: nil)
        _ = await stack.engine.sync(trigger: .launch)
        #expect(!stack.server.listFilters.contains(Self.pullFromEpoch))
        #expect(stack.defaults.string(forKey: Self.ownerKey) == "u2")
    }

    // The app remembers who last signed in. As a sign-in begins, an unstamped cursor takes that
    // owner, so the run that follows can tell a switch from a return.
    @Test func anUnstampedCursorTakesTheRememberedOwnerAsSignInBegins() async throws {
        let stack = try await setup(localTasks: ["a", "b"], cursorOwner: nil)
        await stack.engine.beginSignIn(previousOwner: "u1")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(try await stack.tasks.fetchAll().map(\.id).sorted() == ["a", "b"])
        #expect(stack.server.uploadedIds == ["a", "b"])
    }

    @Test func aStampedCursorKeepsItsOwnOwnerAsSignInBegins() async throws {
        let stack = try await setup(cursorOwner: "u2")
        await stack.engine.beginSignIn(previousOwner: "u1")
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(!stack.server.listFilters.contains(Self.pullFromEpoch))
    }
}
