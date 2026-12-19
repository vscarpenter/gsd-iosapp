import Testing
import Foundation
@testable import GSDSync
@testable import GSDWire

/// A token refresh is a network round trip, and the session can change while it's out: the user
/// signs out, or signs out and another account signs in. The answer belongs to the token the
/// request was sent with, so it's applied only while that token is still the stored one.
struct AuthServiceRefreshRaceTests {
    final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
        private(set) var token: String?
        init(_ t: String? = nil) { token = t }
        func load() -> String? { token }
        func save(_ t: String) { token = t }
        func clear() { token = nil }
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

    private func service(_ store: TokenStore, _ exec: MidFlightExecutor) -> AuthService {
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
        await #expect(throws: AuthError.notSignedIn) { _ = try await service(store, exec).refresh() }
        #expect(store.token == "another-account")
    }

    @Test func aRejectedRefreshForAnEndedSessionDoesNotClearANewOne() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.status = 401
        exec.whileOut = { store.clear(); store.save("another-account") }
        await #expect(throws: PocketBaseError.self) { _ = try await service(store, exec).refresh() }
        #expect(store.token == "another-account")
    }

    @Test func validTokenIsNilWhenSignOutLandsDuringItsRefresh() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.whileOut = { store.clear() }
        #expect(try await service(store, exec).validToken() == nil)
        #expect(store.token == nil)
    }

    // A failed refresh falls back to the token it was for, never to one stored since.
    @Test func aFailedRefreshDoesNotHandBackAnEndedSessionsToken() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        exec.status = 500
        exec.whileOut = { store.clear(); store.save("another-account") }
        await #expect(throws: PocketBaseError.self) { _ = try await service(store, exec).validToken() }
    }

    @Test func anUnchangedSessionStillSavesItsRefreshedToken() async throws {
        let store = InMemoryTokenStore(Self.nearExpiry); let exec = MidFlightExecutor()
        #expect(try await service(store, exec).validToken() == "refreshed")
        #expect(store.token == "refreshed")
    }
}
