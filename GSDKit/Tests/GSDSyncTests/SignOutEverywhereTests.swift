import Testing
import Foundation
@testable import GSDSync
@testable import GSDWire

/// "Sign out everywhere" asks the server to end every session for the account. The answer decides
/// what the app may claim, so each one is pinned here (docs/2026-12-29-safer-sign-out.md). The rules
/// match the web's `signOutEverywhere`.
struct SignOutEverywhereTests {
    final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
        private(set) var token: String?
        init(_ t: String? = nil) { token = t }
        func load() -> String? { token }
        func save(_ t: String) { token = t }
        func clear() { token = nil }
    }

    struct NoPresenter: WebAuthPresenting {
        func present(authURL: URL, callbackURLScheme: String) async throws -> URL { throw AuthError.cancelled }
    }

    /// Answers every request with `status`, or fails like a phone with no connection when it's nil.
    final class Server: RequestExecuting, @unchecked Sendable {
        let status: Int?
        private(set) var requests: [URLRequest] = []
        init(_ status: Int?) { self.status = status }
        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            guard let status else { throw URLError(.notConnectedToInternet) }
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static let now = Date(timeIntervalSince1970: 2_000_000_000)
    /// User "u1", far from expiry.
    private static let live = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjo5OTk5OTk5OTk5fQ.x"
    /// User "u1", already expired at `now`.
    private static let expired = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjoxOTk5OTk5MDAwfQ.old"

    private func service(_ server: Server, _ store: TokenStore) -> AuthService {
        AuthService(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
                    presenter: NoPresenter(), tokenStore: store, config: .live, now: { Self.now })
    }

    @Test func aConfirmedRevokeEndsEverySessionAndThisOne() async throws {
        let store = InMemoryTokenStore(Self.live); let server = Server(204)
        #expect(try await service(server, store).signOutEverywhere() == .everywhere)
        #expect(store.token == nil)
        #expect(server.requests.count == 1)
        #expect(server.requests.first?.httpMethod == "DELETE")
        #expect(server.requests.first?.url?.path == "/api/gsd/sessions")
        #expect(server.requests.first?.value(forHTTPHeaderField: "Authorization") == Self.live)
    }

    @Test func aServerWithoutTheRouteSignsOutOnlyThisDevice() async throws {
        let store = InMemoryTokenStore(Self.live)
        #expect(try await service(Server(404), store).signOutEverywhere() == .thisDeviceOnly)
        #expect(store.token == nil)
    }

    // The first try worked and its reply was lost. The retry is refused because every token,
    // this one included, has already stopped working.
    @Test func aRefusedUnexpiredTokenMeansTheSessionsHaveAlreadyEnded() async throws {
        let store = InMemoryTokenStore(Self.live)
        #expect(try await service(Server(401), store).signOutEverywhere() == .everywhere)
        #expect(store.token == nil)
    }

    // An expired token is refused whether or not the other sessions ended, so nothing is claimed.
    @Test func aRefusedExpiredTokenProvesNothingAndStaysSignedIn() async throws {
        let store = InMemoryTokenStore(Self.expired)
        await #expect(throws: PocketBaseError.http(status: 401, body: "")) {
            try await service(Server(401), store).signOutEverywhere()
        }
        #expect(store.token == Self.expired)
    }

    @Test(arguments: [403, 429, 500, 503])
    func anyOtherAnswerStaysSignedIn(status: Int) async throws {
        let store = InMemoryTokenStore(Self.live)
        await #expect(throws: PocketBaseError.http(status: status, body: "")) {
            try await service(Server(status), store).signOutEverywhere()
        }
        #expect(store.token == Self.live)
    }

    @Test func offlineStaysSignedIn() async throws {
        let store = InMemoryTokenStore(Self.live)
        await #expect(throws: URLError.self) { try await service(Server(nil), store).signOutEverywhere() }
        #expect(store.token == Self.live)
    }

    @Test func aSignedOutDeviceAsksTheServerNothing() async throws {
        let server = Server(204)
        await #expect(throws: AuthError.notSignedIn) {
            try await service(server, InMemoryTokenStore()).signOutEverywhere()
        }
        #expect(server.requests.isEmpty)
    }
}
