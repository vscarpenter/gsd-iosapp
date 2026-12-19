import Testing
import Foundation
@testable import GSDSync
@testable import GSDWire

/// A token refresh is a network round trip, and the session can change while it's out: the user
/// signs out, another account signs in, or a second refresh of the same session answers first.
/// The answer belongs to the token the request was sent with, so it's applied only while that
/// token is still the stored one. After that, the store says what the session is: empty means
/// signed out, and a newer token means a live session whose token the caller should use.
struct AuthServiceRefreshRaceTests {
    final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
        private(set) var token: String?
        init(_ t: String? = nil) { token = t }
        func load() -> String? { token }
        func save(_ t: String) { token = t }
        func clear() { token = nil }
    }

    final class LockedTokenStore: TokenStore, @unchecked Sendable {
        private let lock = NSLock()
        private var token: String?
        init(_ t: String?) { token = t }
        func load() -> String? { lock.withLock { token } }
        func save(_ t: String) { lock.withLock { token = t } }
        func clear() { lock.withLock { token = nil } }
    }

    /// Holds each auth-refresh until two are out, then lets both answer.
    final class BothInFlightExecutor: RequestExecuting, @unchecked Sendable {
        actor Gate {
            private var waiting: [CheckedContinuation<Void, Never>] = []
            private(set) var arrivals = 0
            func arrive() async {
                arrivals += 1
                await withCheckedContinuation { continuation in
                    waiting.append(continuation)
                    if waiting.count == 2 { waiting.forEach { $0.resume() }; waiting = [] }
                }
            }
        }
        let gate = Gate()
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            await gate.arrive()
            return (Data(#"{"token":"refreshed","record":{"id":"u1","email":"e@x"}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// Answers auth-refresh after running `whileOut`, which stands in for what the user did meanwhile.
    final class MidFlightExecutor: RequestExecuting, @unchecked Sendable {
        var status = 200
        var whileOut: () -> Void = {}
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            whileOut()
            let body = status == 200
                ? #"{"token":"refreshed","record":{"id":"u1","email":"e@x"}}"#
                : #"{"message":"The request requires valid record authorization token."}"#
            return (Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_000_000_000)
    /// Expires 30 seconds after `now`, so `validToken` refreshes it.
    private static let nearExpiry = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjoxMDAwMDAwMDMwfQ.sig"

    private func service(_ store: TokenStore, _ exec: any RequestExecuting) -> AuthService {
        struct NoPresenter: WebAuthPresenting {
            func present(authURL: URL, callbackURLScheme: String) async throws -> URL { throw AuthError.cancelled }
        }
        return AuthService(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: exec),
                           presenter: NoPresenter(), tokenStore: store, config: .live, now: { Self.now })
    }

    @Test func aRefreshAnswerThatLandsAfterSignOutIsNotSaved() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.whileOut = { store.clear() }
        await #expect(throws: AuthError.notSignedIn) { _ = try await service(store, exec).refresh() }
        #expect(store.token == nil)
    }

    @Test func aRefreshAnswerForAnEndedSessionDoesNotReplaceANewOne() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.whileOut = { store.clear(); store.save("another-account") }
        await #expect(throws: AuthError.sessionChanged) { _ = try await service(store, exec).refresh() }
        #expect(store.token == "another-account")
    }

    // The refusal is for the old token. It isn't the new session's news, so it reads as a change.
    @Test func aRejectedRefreshForAnEndedSessionDoesNotClearANewOne() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.status = 401
        exec.whileOut = { store.clear(); store.save("another-account") }
        await #expect(throws: AuthError.sessionChanged) { _ = try await service(store, exec).refresh() }
        #expect(store.token == "another-account")
    }

    @Test func aRejectedRefreshAfterSignOutReadsAsSignedOut() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.status = 401
        exec.whileOut = { store.clear() }
        #expect(try await service(store, exec).validToken() == nil)
    }

    // Foreground starts a sync, the realtime connection, and a health read together, and each asks
    // for a valid token. The first answer to land changes the store for the others. That session
    // is alive, so every caller gets its token. A nil here reads as "signed out" to the caller.
    @Test func aSiblingRefreshThatSavedFirstKeepsTheSessionSignedIn() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.whileOut = { store.save("sibling-refreshed") }
        #expect(try await service(store, exec).validToken() == "sibling-refreshed")
        #expect(store.token == "sibling-refreshed")
    }

    // The same case with two real requests out together. Which one saves first isn't fixed, and
    // both orders must leave both callers with the session's token.
    @Test func twoRefreshesOfOneLiveSessionBothGetAToken() async throws {
        let store = LockedTokenStore(Self.nearExpiry); let exec = BothInFlightExecutor()
        let auth = service(store, exec)
        async let first = auth.validToken()
        async let second = auth.validToken()
        let tokens = try await [first, second]
        #expect(await exec.gate.arrivals == 2)   // both requests were out together
        #expect(tokens == ["refreshed", "refreshed"])
        #expect(store.load() == "refreshed")
    }

    @Test func validTokenIsNilWhenSignOutLandsDuringItsRefresh() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.whileOut = { store.clear() }
        #expect(try await service(store, exec).validToken() == nil)
        #expect(store.token == nil)
    }

    // A failed refresh never hands back the token of a session that ended. The caller gets the
    // token of the session that exists now.
    @Test func aFailedRefreshDoesNotHandBackAnEndedSessionsToken() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.status = 500
        exec.whileOut = { store.clear(); store.save("another-account") }
        #expect(try await service(store, exec).validToken() == "another-account")
    }

    @Test func anUnchangedSessionStillSavesItsRefreshedToken() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        #expect(try await service(store, exec).validToken() == "refreshed")
        #expect(store.token == "refreshed")
    }
}
