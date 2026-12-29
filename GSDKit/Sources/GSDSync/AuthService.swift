import Foundation
import GSDWire

/// What `AuthService.signOutEverywhere` did.
public enum SessionsEnded: Equatable, Sendable {
    case everywhere
    /// The server has no route to end sessions, so only this device signed out.
    case thisDeviceOnly
}

/// Stateful-PKCE auth orchestration over the seams (§8). Stateless across calls — per-attempt
/// `{state, codeVerifier}` are LOCAL to `signIn`, never cached. `public`. PROBE-VERIFIED (17/17).
public struct AuthService: Sendable {
    private let client: PocketBaseClient
    private let presenter: WebAuthPresenting
    private let tokenStore: TokenStore
    private let config: AuthConfig
    private let refreshSkew: TimeInterval
    private let now: @Sendable () -> Date
    private let onSessionRefused: @Sendable () -> Void

    /// `refreshSkew` defaults to 7 days: PocketBase auth tokens live ~14 days, so any sync in the
    /// back half of the lifetime extends the session. (A seconds-scale skew means an active user's
    /// token silently expires — refresh would only fire if a sync landed inside that tiny window.)
    ///
    /// `onSessionRefused` runs each time this service forgets a token because the server refused
    /// it, whoever asked: a sync, the realtime connection, or a health read. The App marks the
    /// ended session there, so the notice doesn't depend on the caller.
    public init(client: PocketBaseClient, presenter: WebAuthPresenting, tokenStore: TokenStore,
                config: AuthConfig, refreshSkew: TimeInterval = 7 * 24 * 60 * 60,
                now: @escaping @Sendable () -> Date = { Date() },
                onSessionRefused: @escaping @Sendable () -> Void = {}) {
        self.client = client; self.presenter = presenter; self.tokenStore = tokenStore
        self.config = config; self.refreshSkew = refreshSkew; self.now = now
        self.onSessionRefused = onSessionRefused
    }

    /// ONE auth-methods fetch; hold `{state, codeVerifier}` locally; present; validate state; exchange; store.
    public func signIn(provider: String) async throws -> AuthResult {
        let methods = try await client.authMethods()
        guard let p = methods.providers.first(where: { $0.name == provider }) else {
            throw AuthError.providerNotFound(provider)
        }
        let authURL = try buildAuthURL(p.authURL, redirectURI: config.redirectURI)
        let callback = try await presenter.present(authURL: authURL, callbackURLScheme: config.callbackScheme)
        let (code, state) = parseCallback(callback)
        guard state == p.state else { throw AuthError.stateMismatch }
        guard let code else { throw AuthError.missingCode }
        let result = try await client.authWithOAuth2(
            provider: provider, code: code, codeVerifier: p.codeVerifier, redirectURL: config.redirectURI)
        tokenStore.save(result.token)
        return result
    }

    public func signOut() { tokenStore.clear() }

    /// Ends every session for the account, then signs out here. PocketBase tokens are stateless, so the
    /// server ends them all at once by changing the account's token key. The rules match the web's
    /// `signOutEverywhere` (docs/2026-12-29-safer-sign-out.md).
    ///
    /// Any answer that leaves the other sessions in doubt throws and keeps this one, so nobody believes
    /// a lost phone is signed out when it isn't. The stored token is sent as is: a refresh first would
    /// only mint another token for the server to end.
    public func signOutEverywhere() async throws -> SessionsEnded {
        guard let token = tokenStore.load() else { throw AuthError.notSignedIn }
        let ended: SessionsEnded
        do {
            try await client.sendNoContent(client.authedRequest(path: "/api/gsd/sessions", method: "DELETE", token: token))
            ended = .everywhere
        } catch where Self.status(of: error) == 404 {
            ended = .thisDeviceOnly
        } catch where Self.isSessionRefusal(error) && !JWT.expiresWithin(0, of: token, now: now()) {
            // The key has already changed, for example when an earlier try worked and its reply was lost.
            ended = .everywhere
        }
        tokenStore.clear()
        return ended
    }

    /// Forget a token the server refused, so the device reads as signed out and Settings offers
    /// sign-in again. Only that token goes: a sign-in may have stored a newer one while the refusal
    /// was on its way (web `forgetRefusedToken`). If the store is already empty, the user signed
    /// out first, and there's no ended session to report.
    public func forget(refusedToken: String) {
        guard tokenStore.load() == refusedToken else { return }
        tokenStore.clear()
        onSessionRefused()
    }

    /// The signed-in PocketBase user id from the STORED token (no validation, no refresh) —
    /// the App's account-switch guard records this as the last-known owner. nil when signed
    /// out or the token is unparseable.
    public func currentUserId() -> String? {
        tokenStore.load().flatMap { JWT.userId($0) }
    }

    /// A usable token, refreshing proactively near expiry; nil if signed out. A transient refresh
    /// failure (offline, 5xx) falls back to the stored token while it still has life left — the
    /// next sync retries the refresh. Throws only when no usable token remains (caller prompts re-auth).
    ///
    /// When the session changed while the refresh was out, the store says what the session is now.
    /// Empty means signed out, so nil. A newer token means a live session, from a sibling refresh
    /// or another sign-in, so the caller gets that token.
    public func validToken() async throws -> String? {
        guard let token = tokenStore.load() else { return nil }
        guard JWT.expiresWithin(refreshSkew, of: token, now: now()) else { return token }
        do {
            return try await refresh().token
        } catch AuthError.notSignedIn {
            return nil
        } catch AuthError.sessionChanged {
            return tokenStore.load()
        } catch {
            if tokenStore.load() == token, !JWT.expiresWithin(0, of: token, now: now()) { return token }
            throw error
        }
    }

    /// Preferred account deletion (B-08): `DELETE /api/gsd/account` erases tasks and the user in one
    /// server transaction. The route is absent on api.vinny.io today (404), so the 404 is thrown
    /// untouched with the token kept: `AccountDeleter` falls back to the client-side erase.
    public func deleteAccountViaRoute() async throws {
        try await deleteAuthed(path: "/api/gsd/account")
    }

    /// Fallback step: deletes the signed-in user's PocketBase account record (App Store 5.1.1(v)).
    /// The caller MUST have erased the user's tasks first: once the record is gone the token is
    /// invalid and tasks can no longer be removed.
    public func deleteAccount() async throws {
        guard let id = currentUserId() else { throw AuthError.notSignedIn }
        try await deleteAuthed(path: "/api/collections/users/records/\(id)")
    }

    /// On a confirmed delete, and on a 401/403 where the session is already dead, the Keychain token
    /// is cleared; any other failure leaves it so the user can retry.
    private func deleteAuthed(path: String) async throws {
        guard currentUserId() != nil, let token = try await validToken() else { throw AuthError.notSignedIn }
        do {
            try await client.sendNoContent(client.authedRequest(path: path, method: "DELETE", token: token))
        } catch {
            if Self.isAuthRejection(error) { tokenStore.clear() }
            throw error
        }
        tokenStore.clear()
    }

    /// Extend a still-valid JWT (no refresh-token). The Keychain is cleared ONLY when the server
    /// refuses the token itself, with a 401. A transient network or server failure must not sign
    /// the user out (offline-first: airplane mode during a refresh is routine, not a session loss).
    /// A 403 counts as transient too: PocketBase answers a refused token with a 401, so a 403 more
    /// likely comes from something in front of the server. The web's `refreshAuthOutcome` keeps the
    /// token on a 403 as well, though it stops that run.
    ///
    /// The session can change while the request is out: a sign-out, another account's sign-in, or
    /// a second refresh of the same session that answers first. The answer belongs to the token it
    /// was sent with, so it's saved, or clears the Keychain, only while that token is still the
    /// stored one. Otherwise a late answer would sign the device back in, or end a newer session.
    /// An answer that isn't applied throws what the store says instead: `notSignedIn` when it's
    /// empty, `sessionChanged` when it holds a newer token.
    ///
    /// The check and the write are two store calls, so a sign-out can still land between them.
    /// That window was a network round trip, and it's now two adjacent calls.
    @discardableResult
    public func refresh() async throws -> AuthResult {
        guard let token = tokenStore.load() else { throw AuthError.notSignedIn }
        let result: AuthResult
        do {
            result = try await client.authRefresh(token: token)
        } catch {
            guard tokenStore.load() == token else { throw sessionChange() }
            if Self.isSessionRefusal(error) { tokenStore.clear(); onSessionRefused() }
            throw error
        }
        guard tokenStore.load() == token else { throw sessionChange() }
        tokenStore.save(result.token)
        return result
    }

    /// What the store says once it no longer holds the token a request was sent with.
    private func sessionChange() -> AuthError {
        tokenStore.load() == nil ? .notSignedIn : .sessionChanged
    }

    /// Account deletion's rule: a 401 or a 403 means this session can't delete anything.
    private static func isAuthRejection(_ error: Error) -> Bool {
        status(of: error) == 401 || status(of: error) == 403
    }

    /// The refresh call's rule: only a 401 says the server refused this token.
    private static func isSessionRefusal(_ error: Error) -> Bool {
        status(of: error) == 401
    }

    private static func status(of error: Error) -> Int? {
        switch error {
        case PocketBaseError.http(let status, _), PocketBaseError.pocketBase(let status, _): status
        default: nil
        }
    }

    // MARK: helpers (internal — exercised via signIn; PROBE-VERIFIED)
    func buildAuthURL(_ base: String, redirectURI: String) throws -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let enc = redirectURI.addingPercentEncoding(withAllowedCharacters: allowed) ?? redirectURI
        guard let url = URL(string: base + enc) else { throw AuthError.presentationFailed }
        return url
    }
    func parseCallback(_ url: URL) -> (code: String?, state: String?) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return (items.first { $0.name == "code" }?.value, items.first { $0.name == "state" }?.value)
    }
}
