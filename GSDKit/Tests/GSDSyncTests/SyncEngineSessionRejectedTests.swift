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
    /// The Keychain, as a test can see and change it. Setting `token` is the user signing in or out.
    final class Keychain: TokenStore, @unchecked Sendable {
        var token: String?
        init(_ token: String?) { self.token = token }
        func load() -> String? { token }
        func save(_ token: String) { self.token = token }
        func clear() { token = nil }
    }

    struct NoPresenter: WebAuthPresenting {
        func present(authURL: URL, callbackURLScheme: String) async throws -> URL { throw AuthError.cancelled }
    }

    /// An account that lists nothing. `refreshStatus` is how auth-refresh answers.
    final class Server: RequestExecuting, @unchecked Sendable {
        var refreshStatus = 200
        var refusalBody = #"{"message":"The request requires valid record authorization token."}"#
        var duringRefresh: () -> Void = {}
        private(set) var writes = 0
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            func response(_ body: String, _ status: Int = 200) -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            if request.url!.path.hasSuffix("/auth-refresh") {
                duringRefresh()
                return refreshStatus == 200
                    ? response(#"{"token":"\#(SyncEngineSessionRejectedTests.jwt)","record":{"id":"u1","email":"e@x"}}"#)
                    : response(refusalBody, refreshStatus)
            }
            if request.httpMethod == "POST" {
                writes += 1
                return response(#"{"id":"rec_a","task_id":"a","title":"a","urgent":false,"important":false}"#)
            }
            return response(#"{"page":1,"perPage":200,"totalItems":0,"totalPages":1,"items":[]}"#)
        }
    }

    private static let now = Date(timeIntervalSince1970: 2_000_000_000)
    // Tokens for user "u1". `jwt` is far from expiry, so no run refreshes it first.
    fileprivate static let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    private static let newerJWT = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.newer"
    /// Thirty seconds from expiry: every token read refreshes it first.
    private static let nearExpiry = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjoyMDAwMDAwMDMwfQ.near"
    /// Already expired: a failed refresh has no token to fall back on.
    private static let expired = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjoxOTk5OTk5MDAwfQ.old"
    private static let notice = "Your session ended. Sign in again to keep syncing."

    private struct Stack {
        let engine: SyncEngine
        let auth: AuthService
        let keychain: Keychain
        let server: Server
        let cursor: SyncCursor
        let tasks: GRDBTaskRepository
        let queue: GRDBSyncQueueRepository
        let db: AppDatabase
    }

    /// The real `AuthService`, wired as `GSDApp` wires it: it marks the ended session itself.
    private func auth(_ server: Server, _ keychain: Keychain, _ cursor: SyncCursor) -> AuthService {
        AuthService(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                    presenter: NoPresenter(), tokenStore: keychain, config: .live, now: { Self.now },
                    onSessionRefused: { cursor.markSessionEnded() })
    }

    private func engine(_ db: AppDatabase, _ server: Server, _ keychain: Keychain, _ cursor: SyncCursor,
                        auth: AuthService) -> SyncEngine {
        SyncEngine(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                   tasks: GRDBTaskRepository(db), queue: GRDBSyncQueueRepository(db),
                   tombstones: GRDBTombstoneRepository(db), cursor: cursor, deviceId: "dev-A",
                   tokenProvider: { try await auth.validToken() }, rawToken: { keychain.load() },
                   forgetRefusedToken: { auth.forget(refusedToken: $0) },
                   now: { Self.now }, throttleMs: 0, history: GRDBSyncHistoryRepository(db), accountAccepted: { _ in true })
    }

    /// A signed-in device that has synced before, holding task `a` and its queued create.
    private func setup(token: String = SyncEngineSessionRejectedTests.jwt) async throws -> Stack {
        let db = try AppDatabase.inMemory()
        let tasks = GRDBTaskRepository(db); let queue = GRDBSyncQueueRepository(db)
        let task = Task(id: "a", title: "a", urgent: false, important: false,
                        createdAt: Date(timeIntervalSince1970: 1),
                        updatedAt: Date(timeIntervalSince1970: 1_900_000_000))
        try await tasks.upsert(task)
        try await queue.enqueue(SyncQueueItem(id: "c1", taskId: "a", operation: .create, timestamp: 1, payload: task))
        let cursor = SyncCursor(defaults: UserDefaults(suiteName: "rejected.\(UUID().uuidString)")!)
        cursor.advance(maxApplied: Date(timeIntervalSince1970: 1_900_000_000))
        let keychain = Keychain(token); let server = Server()
        let auth = auth(server, keychain, cursor)
        return Stack(engine: engine(db, server, keychain, cursor, auth: auth), auth: auth,
                     keychain: keychain, server: server, cursor: cursor, tasks: tasks, queue: queue, db: db)
    }

    // MARK: A refusal inside a run

    @Test func aRefusedTokenEndsTheSessionAndKeepsEverythingElse() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        let cursorBefore = stack.cursor.load()
        let result = await stack.engine.sync(trigger: .manual)

        #expect(result.sessionRejected)
        #expect(stack.keychain.token == nil)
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
        #expect(stack.keychain.token == nil)
    }

    // A proxy can answer 401 with a page of its own. The status decides, not the body.
    @Test func aRefusalWithAPlainBodyEndsTheSessionToo() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        stack.server.refusalBody = "<html>Unauthorized</html>"
        let result = await stack.engine.sync(trigger: .manual)
        #expect(result.sessionRejected)
        #expect(stack.keychain.token == nil)
    }

    // Inside a run, a 403 or a 5xx more likely comes from something in front of the server. It
    // says nothing about the session (web `isSessionRefusal`).
    @Test(arguments: [403, 500])
    func anyOtherAnswerInARunKeepsTheSession(status: Int) async throws {
        let stack = try await setup(); stack.server.refreshStatus = status
        let result = await stack.engine.sync(trigger: .manual)
        #expect(!result.sessionRejected && result.error != nil)
        #expect(stack.keychain.token == Self.jwt)
        #expect(await stack.engine.health(online: true).message != Self.notice)
    }

    // The refusal is for the token the run used. A sign-in that landed while the request was out
    // stored a newer one, and that session is not over.
    @Test func aRefusalForAnOlderTokenLeavesANewerSessionAlone() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        stack.server.duringRefresh = { stack.keychain.token = Self.newerJWT }
        let result = await stack.engine.sync(trigger: .manual)
        #expect(!result.sessionRejected)
        #expect(stack.keychain.token == Self.newerJWT)
        #expect(!stack.cursor.sessionEnded())
    }

    // The user signed out while the refusal was on its way. They ended the session, not the
    // server, so there's nothing to tell them.
    @Test func aSignOutWhileTheRefusalWasOutLeavesNoNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        stack.server.duringRefresh = { stack.keychain.token = nil }
        let result = await stack.engine.sync(trigger: .manual)
        #expect(!result.sessionRejected)
        #expect(!stack.cursor.sessionEnded())
        #expect(await stack.engine.health(online: true).message != Self.notice)
    }

    // Signing out everywhere makes the server refuse a run that's already out, and that 401 usually
    // lands after the sign-out. The user ended that run, so it isn't a sync error and leaves no row.
    @Test(arguments: [false, true])
    func aRefusalAfterASignOutIsNotASyncError(pushOnly: Bool) async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        stack.server.duringRefresh = { stack.keychain.token = nil }
        let result = pushOnly ? await stack.engine.pushNow() : await stack.engine.sync(trigger: .manual)
        #expect(result.notSignedIn && result.error == nil && !result.sessionRejected)
        #expect(try await GRDBSyncHistoryRepository(stack.db).recent(limit: 10).isEmpty)
        #expect(try await stack.queue.pending().map(\.id) == ["c1"])
    }

    // MARK: A refusal while a token read refreshes

    // Near expiry every token read refreshes first, and `AuthService.refresh` forgets a token that
    // refresh refuses before it throws.
    @Test func aRefusalWhileRefreshingBeforeTheRunEndsTheSession() async throws {
        let stack = try await setup(token: Self.nearExpiry); stack.server.refreshStatus = 401
        let result = await stack.engine.sync(trigger: .launch)
        #expect(result.sessionRejected)
        #expect(stack.keychain.token == nil)
        #expect(await stack.engine.health(online: true).message == Self.notice)
    }

    // A 403 answered to that refresh is read as it is inside a run: no session ends.
    @Test func aRefreshAnswered403BeforeTheRunKeepsTheSession() async throws {
        let stack = try await setup(token: Self.nearExpiry); stack.server.refreshStatus = 403
        let result = await stack.engine.sync(trigger: .launch)
        #expect(!result.sessionRejected)
        #expect(stack.keychain.token == Self.nearExpiry)
        #expect(!stack.cursor.sessionEnded())
        #expect(await stack.engine.health(online: true).message != Self.notice)
    }

    @Test func aPushOnlyRunNotesARefusedRefreshToo() async throws {
        let stack = try await setup(token: Self.nearExpiry); stack.server.refreshStatus = 401
        let result = await stack.engine.pushNow()
        #expect(result.sessionRejected)
        #expect(stack.cursor.sessionEnded())
    }

    // Foreground starts the realtime connection, a health read, and a sync together, and each
    // reads the token. Whichever one the server refuses, the device owes the same notice.
    @Test func aRefusalAnotherCallerReceivedStillEndsTheSession() async throws {
        let stack = try await setup(token: Self.nearExpiry); stack.server.refreshStatus = 401
        _ = try? await stack.auth.validToken()   // the realtime connection asked first
        #expect(stack.keychain.token == nil)

        let result = await stack.engine.sync(trigger: .foreground)
        #expect(result.notSignedIn && result.sessionRejected)
        #expect(await stack.engine.health(online: true).message == Self.notice)
    }

    @Test func aHealthReadThatMeetsTheRefusalLeavesTheNotice() async throws {
        let stack = try await setup(token: Self.nearExpiry); stack.server.refreshStatus = 401
        #expect(await stack.engine.health(online: true).message == Self.notice)
        #expect(await stack.engine.sessionEnded())
    }

    // An expired token whose refresh fails for another reason is still stored. The session may
    // well be alive, so there's an error to show and no notice.
    @Test func aFailedRefreshThatKeepsTheTokenLeavesNoNotice() async throws {
        let stack = try await setup(token: Self.expired); stack.server.refreshStatus = 500
        let result = await stack.engine.sync(trigger: .launch)
        #expect(!result.sessionRejected && result.error != nil)
        #expect(stack.keychain.token == Self.expired)
        #expect(!stack.cursor.sessionEnded())
    }

    // MARK: The notice's lifetime

    @Test func theNoticeOutlivesTheRunAndTheApp() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        let health = await stack.engine.health(online: true)
        #expect(health.level == .warning && health.message == Self.notice)
        #expect(await stack.engine.sessionEnded())
        // Being offline doesn't change what the user has to do.
        #expect(await stack.engine.health(online: false).message == Self.notice)
        // A relaunch builds a new engine over the same stored state.
        let relaunched = engine(stack.db, stack.server, stack.keychain, stack.cursor,
                                auth: auth(stack.server, stack.keychain, stack.cursor))
        #expect(await relaunched.health(online: true).message == Self.notice)
        #expect(await relaunched.sessionEnded())
    }

    // Signed out, a pull to refresh still reaches the engine. It finds no token, and the notice
    // has to survive it.
    @Test func aRunWithNoTokenKeepsTheNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        let again = await stack.engine.sync(trigger: .manual)
        #expect(again.notSignedIn && again.sessionRejected)
        let push = await stack.engine.pushNow()
        #expect(push.notSignedIn && push.sessionRejected)
        #expect(stack.cursor.sessionEnded())
    }

    @Test func aSignedOutDeviceReportsNoEndedSession() async throws {
        let stack = try await setup(); stack.keychain.token = nil
        let result = await stack.engine.sync(trigger: .manual)
        #expect(result.notSignedIn && !result.sessionRejected)
        #expect(await stack.engine.sessionEnded() == false)
    }

    @Test func aNewSessionSpendsTheNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        stack.keychain.token = Self.jwt   // the user signed in again
        #expect(await stack.engine.health(online: true).message != Self.notice)
        #expect(await stack.engine.sessionEnded() == false)
        stack.server.refreshStatus = 200
        _ = await stack.engine.sync(trigger: .signIn)
        #expect(!stack.cursor.sessionEnded())
    }

    // A session exists as soon as a run holds a token. Its first run failing doesn't bring the
    // old notice back.
    @Test func aNewSessionSpendsTheNoticeEvenWhenItsFirstRunFails() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        stack.keychain.token = Self.jwt
        stack.server.refreshStatus = 500
        let result = await stack.engine.sync(trigger: .signIn)
        #expect(result.error != nil && !result.sessionRejected)
        #expect(!stack.cursor.sessionEnded())
    }

    @Test func aPushOnlyRunSpendsTheNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)

        stack.keychain.token = Self.jwt
        stack.server.refreshStatus = 200
        _ = await stack.engine.pushNow()
        #expect(!stack.cursor.sessionEnded())
    }

    // A token is stored, so a session exists, whatever an old mark says. A token read that fails
    // must not stop sync for a signed-in user.
    @Test func aStoredTokenOutranksAStaleMark() async throws {
        let stack = try await setup(token: Self.expired); stack.server.refreshStatus = 500
        stack.cursor.markSessionEnded()
        let result = await stack.engine.sync(trigger: .launch)
        #expect(!result.sessionRejected)
        #expect(await stack.engine.sessionEnded() == false)
    }

    @Test func signingOutSpendsTheNotice() async throws {
        let stack = try await setup(); stack.server.refreshStatus = 401
        _ = await stack.engine.sync(trigger: .manual)
        await stack.engine.resetCursor()
        #expect(!stack.cursor.sessionEnded())
        #expect(await stack.engine.health(online: true).message != Self.notice)
    }
}
