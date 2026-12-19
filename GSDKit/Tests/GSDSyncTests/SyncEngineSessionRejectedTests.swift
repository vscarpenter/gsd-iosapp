import Testing
import Foundation
import GSDModel
import GSDStore
@testable import GSDSync
@testable import GSDWire

/// A token the server refuses (a 401) can't sync again, so the session is over. The run forgets
/// that token, keeps the cursor and the queue, and leaves a notice that outlives the app, so the
/// device says "sign in again" instead of showing a sync error on every run
/// (docs/2026-12-19-rejected-session.md). Web `SessionRejectedError` and `forgetRefusedToken`.
struct SyncEngineSessionRejectedTests {
    /// The token store as the engine sees it: the stored token, and what it was asked to forget.
    final class Session: @unchecked Sendable {
        var token: String?
        private(set) var forgotten: [String] = []
        init(_ token: String?) { self.token = token }
        /// Only the refused token goes, as `AuthService.forget(refusedToken:)` has it.
        func forget(_ refused: String) {
            forgotten.append(refused)
            if token == refused { token = nil }
        }
    }

    /// An account that lists nothing. `refreshStatus` is how auth-refresh answers.
    final class Server: RequestExecuting, @unchecked Sendable {
        var refreshStatus = 200
        var duringRefresh: () -> Void = {}
        private(set) var writes = 0
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            func response(_ body: String, _ status: Int = 200) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            if request.url!.path.hasSuffix("/auth-refresh") {
                duringRefresh()
                return refreshStatus == 200
                    ? response(#"{"token":"fresh","record":{"id":"u1","email":"e@x"}}"#)
                    : response(#"{"message":"The request requires valid record authorization token."}"#, refreshStatus)
            }
            if request.httpMethod == "POST" {
                writes += 1
                return response(#"{"id":"rec_a","task_id":"a","title":"a","urgent":false,"important":false}"#)
            }
            return response(#"{"page":1,"perPage":200,"totalItems":0,"totalPages":1,"items":[]}"#)
        }
    }

    // tokens with id "u1"
    private static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    private static let newerJWT = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.newer"
    private static let notice = "Your session ended. Sign in again to keep syncing."

    private struct Stack {
        let engine: SyncEngine
        let session: Session
        let server: Server
        let cursor: SyncCursor
        let tasks: GRDBTaskRepository
        let queue: GRDBSyncQueueRepository
        let db: AppDatabase
    }

    private func engine(_ db: AppDatabase, _ server: Server, _ session: Session, _ cursor: SyncCursor,
                        tokenProvider: (@Sendable () async throws -> String?)? = nil) -> SyncEngine {
        SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                   tasks: GRDBTaskRepository(db), queue: GRDBSyncQueueRepository(db),
                   tombstones: GRDBTombstoneRepository(db), cursor: cursor, deviceId: "dev-A",
                   tokenProvider: tokenProvider ?? { session.token }, rawToken: { session.token },
                   forgetRefusedToken: { session.forget($0) },
                   now: { Date(timeIntervalSince1970: 2_000_000_000) }, throttleMs: 0)
    }

    /// A signed-in device that has synced before, holding task `a` and its queued create.
    private func setup(tokenProvider: (@Sendable () async throws -> String?)? = nil) async throws -> Stack {
        let db = try AppDatabase.inMemory()
        let tasks = GRDBTaskRepository(db); let queue = GRDBSyncQueueRepository(db)
        let task = Task(id: "a", title: "a", urgent: false, important: false,
                        createdAt: Date(timeIntervalSince1970: 1),
                        updatedAt: Date(timeIntervalSince1970: 1_900_000_000))
        try await tasks.upsert(task)
        try await queue.enqueue(SyncQueueItem(id: "c1", taskId: "a", operation: .create, timestamp: 1, payload: task))
        let cursor = SyncCursor(defaults: UserDefaults(suiteName: "rejected.\(UUID().uuidString)")!)
        cursor.advance(maxApplied: Date(timeIntervalSince1970: 1_900_000_000))
        let session = Session(Self.jwt); let server = Server()
        return Stack(engine: engine(db, server, session, cursor, tokenProvider: tokenProvider),
                     session: session, server: server, cursor: cursor, tasks: tasks, queue: queue, db: db)
    }

    @Test func aRefusedTokenEndsTheSessionAndKeepsEverythingElse() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        let cursorBefore = stack.cursor.load()
        let result = await stack.engine.sync(trigger: .manual)

        #expect(result.sessionRejected)
        #expect(stack.session.forgotten == [Self.jwt])
        #expect(stack.session.token == nil)
        // Nothing but the token goes: the cursor, the task, and its queued write wait for the next sign-in.
        #expect(stack.cursor.load() == cursorBefore)
        #expect(try await stack.tasks.fetchAll().map(\.id) == ["a"])
        let pending = try await stack.queue.pending()
        #expect(pending.map(\.id) == ["c1"] && pending.first?.retryCount == 0)
        #expect(stack.server.writes == 0)
    }

    @Test func aPushOnlyRunEndsARefusedSessionToo() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        let result = await stack.engine.pushNow()
        #expect(result.sessionRejected)
        #expect(stack.session.token == nil)
    }

    // A 403 or a 5xx more likely comes from something in front of the server. It says nothing
    // about the session (web `isSessionRefusal`).
    @Test(arguments: [403, 500])
    func anyOtherAnswerKeepsTheSession(status: Int) async throws {
        let stack = try await setup(); stack.server.refreshStatus = status
        let result = await stack.engine.sync(trigger: .manual)
        #expect(!result.sessionRejected && result.error != nil)
        #expect(stack.session.forgotten.isEmpty && stack.session.token == Self.jwt)
        #expect(await stack.engine.health(online: true).message != Self.notice)
    }

    @Test func theNoticeOutlivesTheRunAndTheApp() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        let health = await stack.engine.health(online: true)
        #expect(health.level == .warning && health.message == Self.notice)
        // Being offline doesn't change what the user has to do.
        #expect(await stack.engine.health(online: false).message == Self.notice)
        // A relaunch builds a new engine over the same stored state.
        let relaunched = engine(stack.db, stack.server, stack.session, stack.cursor)
        #expect(await relaunched.health(online: true).message == Self.notice)
    }

    @Test func aNewSessionSpendsTheNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        stack.session.token = Self.jwt   // the user signed in again
        #expect(await stack.engine.health(online: true).message != Self.notice)
        stack.server.refreshStatus = 200
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(!stack.cursor.sessionEnded())
    }

    @Test func signingOutSpendsTheNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)
        await stack.engine.resetCursor()
        #expect(!stack.cursor.sessionEnded())
        #expect(await stack.engine.health(online: true).message != Self.notice)
    }

    // The refusal is for the token the run used. A sign-in that landed while the request was out
    // stored a newer one, and that session is not over.
    @Test func aRefusalForAnOlderTokenLeavesANewerSessionAlone() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        stack.server.duringRefresh = { stack.session.token = Self.newerJWT }
        let result = await stack.engine.sync(trigger: .manual)
        #expect(!result.sessionRejected)
        #expect(stack.session.token == Self.newerJWT)
        #expect(!stack.cursor.sessionEnded())
    }

    // Near expiry the token provider refreshes first, and `AuthService` forgets a token that
    // refresh refuses (401 or 403) before it throws. The device is signed out either way, so it
    // owes the same notice.
    @Test(arguments: [401, 403])
    func aRefusalWhileRefreshingBeforeTheRunLeavesTheNotice(status: Int) async throws {
        let stack = try await setup(tokenProvider: {
            throw PocketBaseError.pocketBase(status: status, message: "refused")
        })
        stack.session.token = nil   // what `AuthService.refresh` leaves behind
        let result = await stack.engine.sync(trigger: .launch)
        #expect(result.sessionRejected)
        #expect(await stack.engine.health(online: true).message == Self.notice)
    }

    @Test func aFailedRefreshThatKeepsTheTokenLeavesNoNotice() async throws {
        let stack = try await setup(tokenProvider: { throw PocketBaseError.network("offline") })
        let result = await stack.engine.sync(trigger: .launch)
        #expect(!result.sessionRejected && result.error != nil)
        #expect(!stack.cursor.sessionEnded())
    }
}
