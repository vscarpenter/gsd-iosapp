import Testing
import Foundation
@testable import GSDSync
@testable import GSDWire

/// `AuthService` reports an ended session at the moment it forgets a token the server refused, and
/// at no other time. Every token read goes through it (a sync, the realtime connection, a health
/// read), so the "session ended" notice can't depend on which of them met the refusal
/// (docs/2026-12-19-rejected-session.md).
struct AuthServiceSessionRefusedTests {
    final class Keychain: TokenStore, @unchecked Sendable {
        private(set) var token: String?
        init(_ token: String?) { self.token = token }
        func load() -> String? { token }
        func save(_ token: String) { self.token = token }
        func clear() { token = nil }
    }

    final class Reports: @unchecked Sendable {
        private(set) var count = 0
        func add() { count += 1 }
    }

    /// Answers auth-refresh with `status`, after `whileOut` stands in for what the user did meanwhile.
    final class Refresh: RequestExecuting, @unchecked Sendable {
        var status = 401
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

    struct NoPresenter: WebAuthPresenting {
        func present(authURL: URL, callbackURLScheme: String) async throws -> URL { throw AuthError.cancelled }
    }

    private static let now = Date(timeIntervalSince1970: 1_000_000_000)
    // id "u1", expires 30 seconds after `now`, so every token read refreshes it first
    private static let nearExpiry = "eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InUxIiwiZXhwIjoxMDAwMDAwMDMwfQ.sig"

    private func service(_ keychain: Keychain, _ exec: Refresh, _ reports: Reports) -> AuthService {
        AuthService(client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: exec),
                    presenter: NoPresenter(), tokenStore: keychain, config: .live, now: { Self.now },
                    onSessionRefused: { reports.add() })
    }

    @Test func aRefusedRefreshForgetsTheTokenAndReportsIt() async throws {
        let keychain = Keychain(Self.nearExpiry); let exec = Refresh(); let reports = Reports()
        exec.status = 401
        await #expect(throws: PocketBaseError.self) { _ = try await service(keychain, exec, reports).validToken() }
        #expect(keychain.token == nil)
        #expect(reports.count == 1)
    }

    // PocketBase refuses a token with a 401. A 403 more likely comes from something in front of
    // the server, so it ends no session, and the token is used while it still has life left.
    @Test func aRefreshAnswered403KeepsTheSession() async throws {
        let keychain = Keychain(Self.nearExpiry); let exec = Refresh(); let reports = Reports()
        exec.status = 403
        #expect(try await service(keychain, exec, reports).validToken() == Self.nearExpiry)
        #expect(keychain.token == Self.nearExpiry)
        #expect(reports.count == 0)
    }

    @Test func aRefreshThatFailsAnotherWayReportsNothing() async throws {
        let keychain = Keychain(Self.nearExpiry); let exec = Refresh(); let reports = Reports()
        exec.status = 500
        #expect(try await service(keychain, exec, reports).validToken() == Self.nearExpiry)
        #expect(reports.count == 0)
    }

    // The user ended this session, not the server.
    @Test func aRefusalThatLandsAfterSignOutReportsNothing() async throws {
        let keychain = Keychain(Self.nearExpiry); let exec = Refresh(); let reports = Reports()
        exec.whileOut = { keychain.clear() }
        #expect(try await service(keychain, exec, reports).validToken() == nil)
        #expect(reports.count == 0)
    }

    @Test func aRefusalForAnOlderTokenReportsNothing() async throws {
        let keychain = Keychain(Self.nearExpiry); let exec = Refresh(); let reports = Reports()
        exec.whileOut = { keychain.save("a-newer-session") }
        #expect(try await service(keychain, exec, reports).validToken() == "a-newer-session")
        #expect(reports.count == 0)
    }

    @Test func forgettingTheStoredTokenReportsItOnce() {
        let keychain = Keychain("refused"); let reports = Reports()
        let auth = service(keychain, Refresh(), reports)
        auth.forget(refusedToken: "refused")
        auth.forget(refusedToken: "refused")   // a second run's late answer for the same token
        #expect(keychain.token == nil)
        #expect(reports.count == 1)
    }

    @Test func forgettingATokenThatIsNoLongerStoredReportsNothing() {
        let keychain = Keychain("a-newer-session"); let reports = Reports()
        service(keychain, Refresh(), reports).forget(refusedToken: "refused")
        #expect(keychain.token == "a-newer-session")
        #expect(reports.count == 0)
    }

    @Test func signingOutReportsNothing() {
        let keychain = Keychain("tok"); let reports = Reports()
        service(keychain, Refresh(), reports).signOut()
        #expect(keychain.token == nil)
        #expect(reports.count == 0)
    }
}
