import Testing
import Foundation
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// PocketBase reads a token it refuses as a guest: `tasks` lists as 200 with zero items, and only
/// auth-refresh answers 401. So an empty listing proves nothing until auth-refresh has confirmed
/// whose token it is. Reconcile already asks. These are the two places that didn't
/// (docs/2026-12-19-guest-listing.md).
struct SyncEngineGuestListingTests {
    /// One account holding one record another device saved. With `alive` false the server refuses
    /// the token, so the listing comes back empty and auth-refresh answers 401.
    final class Server: RequestExecuting, @unchecked Sendable {
        static let stamp = "2026-10-26T23:29:40.274Z"
        var alive = true
        var hasRecord = true
        var confirmedUser = "u1"
        private(set) var deletes = 0

        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            func response(_ body: String, _ status: Int = 200) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            if request.url!.path.hasSuffix("/auth-refresh") {
                return alive
                    ? response(#"{"token":"fresh","record":{"id":"\#(confirmedUser)","email":"e@x"}}"#)
                    : response(#"{"message":"The request requires valid record authorization token."}"#, 401)
            }
            if request.httpMethod == "DELETE" {
                deletes += 1
                return response("", 204)
            }
            let record = #"{"id":"record000000001","task_id":"article","owner":"u1","title":"Read later","description":"","urgent":false,"important":true,"saved_at":"\#(Self.stamp)","client_created_at":"\#(Self.stamp)","client_updated_at":"\#(Self.stamp)","updated":"2026-10-26 23:29:42.288Z","device_id":"another-device"}"#
            let items = alive && hasRecord ? record : ""
            return response(#"{"page":1,"perPage":200,"totalItems":\#(items.isEmpty ? 0 : 1),"totalPages":1,"items":[\#(items)]}"#)
        }
    }

    // token with id "u1"
    private static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"

    private struct Stack {
        let engine: SyncEngine
        let server: Server
        let cursor: SyncCursor
        let tasks: GRDBTaskRepository
        let queue: GRDBSyncQueueRepository
    }

    /// A device that pulled `article` under contract 2, before `saved_at` existed, and has synced
    /// past it since. Its row lacks the field, so this build owes it one full merge pull.
    private func setup(holdingTheRow: Bool = true) async throws -> Stack {
        let db = try AppDatabase.inMemory()
        let tasks = GRDBTaskRepository(db); let queue = GRDBSyncQueueRepository(db)
        let stamp = try #require(WireDate.parse(Server.stamp))
        if holdingTheRow {
            try await tasks.upsert(Task(id: "article", title: "Read later", urgent: false, important: true,
                                        createdAt: stamp, updatedAt: stamp))
        }
        let defaults = UserDefaults(suiteName: "guest.\(UUID().uuidString)")!
        defaults.set("2026-10-27 00:00:00.000Z", forKey: "gsd.sync.lastServerUpdated")
        defaults.set(2, forKey: "gsd.sync.contractVersion")
        let cursor = SyncCursor(defaults: defaults)
        let server = Server()
        let engine = SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                                tasks: tasks, queue: queue, cursor: cursor, deviceId: "dev-A",
                                tokenProvider: { Self.jwt }, now: { Date(timeIntervalSince1970: 1_800_000_000) },
                                throttleMs: 0)
        return Stack(engine: engine, server: server, cursor: cursor, tasks: tasks, queue: queue)
    }

    // MARK: The one-time full pull

    // The full pull after a contract bump is owed once. A guest's empty listing mustn't spend it:
    // the rows an older build pulled would never get the new fields.
    @Test func aRefusedTokensEmptyPullDoesNotSpendTheBackfill() async throws {
        let stack = try await setup(); stack.server.alive = false
        #expect(stack.cursor.needsBackfill())

        let refused = await stack.engine.sync(trigger: .launch)
        #expect(refused.error != nil)
        #expect(stack.cursor.needsBackfill())
        #expect(try await stack.tasks.fetch(id: "article") != nil)   // and nothing was deleted

        stack.server.alive = true   // the user signed in again
        let next = await stack.engine.sync(trigger: .signIn)
        #expect(next.error == nil)
        #expect(try await stack.tasks.fetch(id: "article")?.savedAt != nil)
        #expect(!stack.cursor.needsBackfill())
    }

    @Test func aCompletedRunSpendsTheBackfill() async throws {
        let stack = try await setup()
        let result = await stack.engine.sync(trigger: .launch)
        #expect(result.error == nil)
        #expect(try await stack.tasks.fetch(id: "article")?.savedAt != nil)
        #expect(!stack.cursor.needsBackfill())
    }

    // An account with no records gives the cursor nothing to advance to. The run still finished,
    // so the full pull is spent and the next run doesn't repeat it.
    @Test func aCompletedRunOfAnEmptyAccountSpendsTheBackfill() async throws {
        let stack = try await setup(holdingTheRow: false); stack.server.hasRecord = false
        let result = await stack.engine.sync(trigger: .launch)
        #expect(result.error == nil)
        #expect(!stack.cursor.needsBackfill())
    }

    // MARK: Erase everywhere

    // The App wipes the device when the remote erase reports a clean result. A guest's empty
    // listing would report one with every task still on the server.
    @Test func eraseDoesNotTrustARefusedTokensEmptyListing() async throws {
        let stack = try await setup(); stack.server.alive = false
        try await stack.queue.enqueue(SyncQueueItem(id: "q1", taskId: "article", operation: .update, timestamp: 1))

        let result = await stack.engine.eraseAllRemote()
        #expect(result.error != nil)
        #expect(result.pushed == 0)
        #expect(try await stack.queue.all().map(\.id) == ["q1"])   // kept for the retry
    }

    @Test func eraseOfAnAccountThatReallyIsEmptySucceeds() async throws {
        let stack = try await setup(); stack.server.hasRecord = false
        try await stack.queue.enqueue(SyncQueueItem(id: "q1", taskId: "article", operation: .update, timestamp: 1))

        let result = await stack.engine.eraseAllRemote()
        #expect(result.error == nil)
        #expect(try await stack.queue.all().isEmpty)
    }

    // The token is confirmed before the first delete, so a token the server reads as another
    // account's deletes nothing.
    @Test func eraseDeletesNothingUntilTheTokenIsConfirmed() async throws {
        let stack = try await setup(); stack.server.confirmedUser = "u2"
        let result = await stack.engine.eraseAllRemote()
        #expect(result.error != nil)
        #expect(stack.server.deletes == 0)
    }

    @Test func eraseStillDeletesEveryRecordOfAConfirmedAccount() async throws {
        let stack = try await setup()
        let result = await stack.engine.eraseAllRemote()
        #expect(result.error == nil && result.pushed == 1)
        #expect(stack.server.deletes == 1)
    }
}
