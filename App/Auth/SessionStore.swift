import Foundation
import Observation
import GSDSync

/// App-facing auth state (§8). Wraps `AuthService` for SwiftUI: signed-in/account/in-progress/error.
/// Keeps auth UI-state OUT of the pure `AuthService` (the `TaskStore` `@MainActor @Observable` precedent).
/// The email is cached in `UserDefaults` for an instant offline launch restore; the token lives in the
/// Keychain. Build + MANUAL (the wrapped `AuthService` logic is unit-tested in Group B).
@MainActor
@Observable
final class SessionStore {
    private(set) var email: String?
    private(set) var inProgress = false
    private(set) var lastError: String?
    /// The last "Sign Out Everywhere" couldn't be confirmed. Settings says "You're still signed in",
    /// so it shows this only while that's true: a later sync can still end the session.
    private(set) var signOutEverywhereFailed = false
    /// What to tell the user about which account they landed on, or nil when there is
    /// nothing worth saying (Google/GitHub). Reset on sign-out.
    ///
    /// Was a relay-email-only flag, which under-warned: signing in with Apple at all lands
    /// a different PocketBase user than Google/GitHub does, whether or not the address is
    /// a private relay, and that used to be entirely silent.
    private(set) var accountNote: AppleIdentity.AccountNote?

    /// Set when a DIFFERENT account signed in while local tasks exist (design 2026-06-10
    /// Fix C); the ContentView dialog resolves it. Sync stays parked until resolved: the engine
    /// moves no task as an account that isn't accepted (docs/2026-12-19-account-choice-hold.md).
    struct PendingAccountSwitch: Equatable {
        let newOwnerId: String
        let newEmail: String?
        /// Changes the previous account never received. "Start fresh" erases them.
        let unsyncedCount: Int
    }
    private(set) var pendingAccountSwitch: PendingAccountSwitch?

    enum AccountSwitchResolution { case merge, fresh, cancel }

    private let auth: AuthService
    private let tokenStore: TokenStore
    private let coordinator: SyncCoordinator?
    private let emailKey = "gsd.accountEmail"
    private let providerKey = "gsd.accountProvider"
    /// Reads the database when the task list hasn't loaded, so "not loaded yet" never passes for
    /// "no tasks" (`TaskStore.hasStoredTasks`).
    private let hasLocalActiveTasks: @MainActor () async -> Bool
    private let eraseLocal: @MainActor () async throws -> Void

    init(auth: AuthService, tokenStore: TokenStore, coordinator: SyncCoordinator? = nil,
         hasLocalActiveTasks: @escaping @MainActor () async -> Bool = { false },
         eraseLocal: @escaping @MainActor () async throws -> Void = {}) {
        self.auth = auth
        self.tokenStore = tokenStore
        self.coordinator = coordinator
        self.hasLocalActiveTasks = hasLocalActiveTasks
        self.eraseLocal = eraseLocal
        if tokenStore.load() != nil {
            let cached = UserDefaults.standard.string(forKey: emailKey)
            email = cached
            accountNote = AppleIdentity.accountNote(
                provider: UserDefaults.standard.string(forKey: providerKey) ?? "",
                email: cached)
            // Backfill the owner baseline for installs that signed in before Fix C shipped —
            // without it, the first account switch after upgrading couldn't be detected.
            if AccountSwitch.acceptedOwner() == nil, let id = auth.currentUserId() {
                AccountSwitch.accept(id)
            }
        }
    }

    /// Token-presence is the truth, not the cached email: when the server rejects the session
    /// (401 → Keychain cleared mid-session), Settings must offer sign-in again instead of
    /// showing a signed-in account whose syncs silently no-op.
    var isSignedIn: Bool { tokenStore.load() != nil }

    /// Web-redirect OAuth for every provider (`"google"`, `"apple"`, `"github"`). Apple rides the same
    /// path as the rest — its native sheet was retired (Option A: one PocketBase provider, a Services-ID
    /// `client_id`). Silent on cancel, generic banner otherwise. Sets `accountNote` so any Apple
    /// sign-in surfaces the §8.4 "separate account" hint, not only a "Hide My Email" one.
    func signIn(provider: String) async {
        inProgress = true; lastError = nil; signOutEverywhereFailed = false
        defer { inProgress = false }
        // Before the token exists, so no sync or push can run ahead of the sign-in drop.
        await coordinator?.beginSignIn(previousOwner: AccountSwitch.acceptedOwner())
        do {
            let result = try await auth.signIn(provider: provider)
            email = result.record.email
            accountNote = AppleIdentity.accountNote(provider: provider, email: result.record.email)
            UserDefaults.standard.set(result.record.email, forKey: emailKey)
            UserDefaults.standard.set(provider, forKey: providerKey)
            await routeAfterSignIn(result)   // same/first account → seed+pull; different → dialog (Fix C)
        } catch AuthError.cancelled {
            // user dismissed — silent, stay signed out, no banner
        } catch {
            lastError = String(localized: "Sign-in failed. Please try again.")
        }
    }

    func signOut() {
        auth.signOut()
        signOutEverywhereFailed = false
        email = nil
        accountNote = nil
        pendingAccountSwitch = nil
        UserDefaults.standard.removeObject(forKey: emailKey)
        UserDefaults.standard.removeObject(forKey: providerKey)
        // The accepted owner is deliberately KEPT. Remembering the previous owner is what lets the
        // next sign-in detect an account switch (Fix C).
        coordinator?.signedOut()   // tear down + reset cursor; local tasks kept
    }

    /// Ends every session for the account, then signs out here. When the server can't confirm that the
    /// other sessions ended, this device stays signed in and says so.
    func signOutEverywhere() async {
        inProgress = true; lastError = nil; signOutEverywhereFailed = false
        defer { inProgress = false }
        do {
            let ended = try await auth.signOutEverywhere()
            signOut()
            if ended == .thisDeviceOnly {
                lastError = String(localized: "Signed out on this device. This server can't end your other sessions.")
            }
        } catch AuthError.notSignedIn {
            signOut()   // the session ended first, so only this device's own state is left to clear
        } catch {
            signOutEverywhereFailed = true
        }
    }

    /// How many changes a sign-out would leave unsynced.
    func unsyncedCount() async -> Int { await coordinator?.unsyncedCount() ?? 0 }

    /// In-app account deletion (App Store 5.1.1(v)). `AccountDeleter` tries `DELETE /api/gsd/account`
    /// first and falls back to erasing remote tasks then the user record only on a 404. Local
    /// teardown happens ONLY after the remote delete is confirmed, so a failure leaves local data
    /// untouched (offline-first: never wipe local while the remote account survives). Sync stays held
    /// throughout, and a failure that removed server tasks signs out, or the next sync would read
    /// those tasks as deleted and remove the local copies.
    func deleteAccount(eraseLocalData: Bool) async {
        inProgress = true; lastError = nil
        defer { inProgress = false }

        let auth = self.auth
        let coordinator = self.coordinator
        let deleter = AccountDeleter(
            deleteViaRoute: { try await auth.deleteAccountViaRoute() },
            erasePass: { await coordinator?.eraseRemoteTasksPass() ?? .empty },
            deleteUserRecord: { try await auth.deleteAccount() })

        coordinator?.holdForAccountDeletion()
        let outcome = await deleter.delete()
        switch outcome {
        case .deleted:
            if eraseLocalData {
                // Best-effort: the remote account is already gone, so there's no safe fallback.
                // (Unlike `apply(.fresh)`, a throw here can't undo the deletion.)
                try? await eraseLocal()
            }
            signOut()
        case .sessionExpired:
            lastError = String(localized: "Your session expired. Sign in again to delete your account.")
            signOut()   // clear the dead session so Settings offers sign-in again
        case .failed(let remoteTasksErased):
            lastError = remoteTasksErased
                ? String(localized: "Some or all of your synced tasks were removed from the server, but your account wasn't deleted. Your tasks on this device are safe. Sign in and try again to finish.")
                : String(localized: "Couldn't delete your account right now. Check your connection and try again.")
            if outcome.endsSession {
                signOut()
            } else {
                coordinator?.releaseAfterFailedAccountDeletion()
            }
        }
    }

    // MARK: Account switch (design 2026-06-10 Fix C)

    /// Same/first account → record owner + start sync (today's behavior). Different account
    /// with local tasks → park sync and let the dialog decide.
    private func routeAfterSignIn(_ result: AuthResult) async {
        let hasTasks = await hasLocalActiveTasks()
        switch AccountSwitch.evaluate(lastOwnerId: AccountSwitch.acceptedOwner(), newOwnerId: result.record.id,
                                      hasLocalActiveTasks: hasTasks) {
        case .proceed:
            AccountSwitch.accept(result.record.id)
            coordinator?.start(trigger: .signIn)
        case .prompt:
            pendingAccountSwitch = PendingAccountSwitch(newOwnerId: result.record.id,
                                                        newEmail: result.record.email,
                                                        unsyncedCount: await unsyncedCount())
        }
    }

    /// The stored session's account, when the app hasn't accepted it for this device's tasks.
    private var unacceptedOwner: String? {
        guard let owner = auth.currentUserId(), !AccountSwitch.isAccepted(owner) else { return nil }
        return owner
    }

    /// Launch only, before the launch sync. Sign-in accepts or asks as soon as the token lands, so
    /// an unaccepted account here means the app quit in between, on this build or an older one.
    /// It asks again when this device holds tasks, and accepts the account when it holds none.
    func resumeAccountChoice() async {
        guard pendingAccountSwitch == nil, unacceptedOwner != nil else { return }
        let hasTasks = await hasLocalActiveTasks()
        let unsynced = await unsyncedCount()
        // Checked again after the reads: a sign-out or a sign-in can land while they run.
        guard pendingAccountSwitch == nil, let owner = unacceptedOwner else { return }
        switch AccountSwitch.evaluate(lastOwnerId: AccountSwitch.acceptedOwner(), newOwnerId: owner,
                                      hasLocalActiveTasks: hasTasks) {
        case .proceed:
            AccountSwitch.accept(owner)
        case .prompt:
            pendingAccountSwitch = PendingAccountSwitch(newOwnerId: owner, newEmail: email, unsyncedCount: unsynced)
        }
    }

    /// Synchronous claim (nil-out) so a button action and the dialog's dismiss binding can
    /// never double-resolve; the async work runs after the claim.
    func resolveAccountSwitch(_ resolution: AccountSwitchResolution) {
        guard let pending = pendingAccountSwitch else { return }
        pendingAccountSwitch = nil
        _Concurrency.Task { await self.apply(resolution, pending: pending) }
    }

    /// Outside-tap dismissal: runs one runloop turn AFTER any button action (which claims
    /// synchronously), so it only fires when the dialog was dismissed without a choice.
    func cancelAccountSwitchIfUnresolved() {
        guard pendingAccountSwitch != nil else { return }
        resolveAccountSwitch(.cancel)
    }

    private func apply(_ resolution: AccountSwitchResolution,
                       pending: PendingAccountSwitch) async {
        switch resolution {
        case .merge:
            AccountSwitch.accept(pending.newOwnerId)
            coordinator?.start(trigger: .signIn)
        case .fresh:
            do {
                try await eraseLocal()
            } catch {
                lastError = String(localized: "Couldn't clear this device — signed out instead. Please try again.")
                signOut()
                return
            }
            AccountSwitch.accept(pending.newOwnerId)
            coordinator?.start(trigger: .signIn)
        case .cancel:
            signOut()   // no half-signed-in limbo (signed-in UI, parked sync)
        }
    }

    /// Manual "Sync Now" (Settings). The launch/after-sign-in triggers fire from the coordinator.
    func syncNow() async { await coordinator?.syncNow() }
}
