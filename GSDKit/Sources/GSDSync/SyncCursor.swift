import Foundation
import GSDWire
import GSDStore   // AppGroupDefaults

/// The pull cursor — the max SERVER-stamped `updated` seen, persisted in PocketBase's space
/// form in App-Group defaults (design 2026-06-10 Fix B: device clocks are irrelevant to pull
/// completeness; LWW still resolves on `client_updated_at`). Client-side it's only parsed back
/// to a `Date` or sent as the server-side filter value (the server does the comparison) — no
/// client code relies on string ordering. `nil` ⇒ never synced (triggers the first-sign-in
/// seed). Cleared on sign-out and when another account adopts it; the contract version survives
/// both. A legacy CLIENT-time cursor (`gsd.sync.lastSyncAt`) migrates on
/// read with a 24 h rewind (old client stamps are usually near server time; re-pulls are
/// idempotent via the LWW equal-ms no-op) and is retired on the first advance.
// @unchecked Sendable: the engine (an actor) holds this as a dependency and the App constructs
// it in a different isolation domain (C3). It wraps a thread-safe `UserDefaults` (mirrors the
// `nonisolated(unsafe)` treatment of `AppGroupDefaults.shared`) + immutable keys — safe to send.
public struct SyncCursor: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "gsd.sync.lastServerUpdated"
    private let encryptedKey = "gsd.sync.lastEncryptedUpdated"
    private let legacyKey = "gsd.sync.lastSyncAt"
    private let versionKey = "gsd.sync.contractVersion"
    private let signInDropKey = "gsd.sync.signInDropOwed"
    private let ownerKey = "gsd.sync.cursorOwner"
    private let sessionEndedKey = "gsd.sync.sessionEnded"

    /// The pull contract this build speaks, numbered like the web's `PULL_CURSOR_VERSION` so
    /// the two histories read the same. Bump it when a build is the first to read a newly
    /// synced field: a cursor stamped with an older version, or none, pulls everything once
    /// and merges same-version records, which backfills the field onto rows an older build
    /// pulled and stored without it (docs/2026-10-27-synced-field-backfill.md). 3: `saved_at`.
    /// 4: `focus_date` and `focus_rank` (top three). `TopThree` holds each field's first contract.
    static let contractVersion = 4

    // public so the App can construct it (C3) and pass it to the public SyncEngine.init;
    // load/advance/clear stay internal — only the same-module engine calls them.
    public init(defaults: UserDefaults = AppGroupDefaults.shared) { self.defaults = defaults }

    func load() -> String? {
        if let current = defaults.string(forKey: key) { return current }
        guard let legacy = defaults.string(forKey: legacyKey),
              let date = WireDate.parse(legacy) else { return nil }
        return WireDate.formatPocketBase(date.addingTimeInterval(-24 * 60 * 60))
    }

    /// Advance to `maxApplied − 5 s` (server-stamped, so no client-clock clamp; the small
    /// rewind covers same-second write overlap). No-op when `maxApplied` is nil.
    func advance(maxApplied: Date?) {
        guard let maxApplied else { return }
        defaults.set(WireDate.formatPocketBase(maxApplied.addingTimeInterval(-5)), forKey: key)
        defaults.set(Self.contractVersion, forKey: versionKey)
        defaults.removeObject(forKey: legacyKey)
    }

    func loadEncrypted() -> String? {
        defaults.string(forKey: encryptedKey)
    }

    func advanceEncrypted(maxApplied: Date?) {
        guard let maxApplied else { return }
        defaults.set(WireDate.formatPocketBase(maxApplied.addingTimeInterval(-5)), forKey: encryptedKey)
        defaults.set(Self.contractVersion, forKey: versionKey)
    }

    /// The contract the local rows were last pulled under. 0 when none is stored: a build from
    /// before the contract existed, or a fresh install.
    func storedVersion() -> Int { defaults.integer(forKey: versionKey) }

    /// The stored version alone decides (top three spec C4-1). A missing cursor doesn't exempt a
    /// device: an older build that signed out has none, and its rows still lack the field. A fresh
    /// install has no rows, so its backfill changes nothing.
    func needsBackfill() -> Bool { storedVersion() < Self.contractVersion }

    func markBackfilled() { defaults.set(Self.contractVersion, forKey: versionKey) }

    /// Sign-out forgets the cursor and keeps the version. Only a completed pull stamps one, and
    /// forgetting it would make this build's next sync read as an older build's (C4-1, C4-3).
    func clear() {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: encryptedKey)
        defaults.removeObject(forKey: legacyKey)
    }

    /// The cursor belongs to one account. A session the server ends skips sign-out's `clear()`, so the
    /// next account to sign in would inherit it: no first-sync seed, older records never pulled, and
    /// reconcile deleting every kept task the new account doesn't list. A cursor stamped for another
    /// account is forgotten here instead, as sign-out forgets it. One with no stamp came from a
    /// build before this, and it stays, or the upgrade would seed and upload every task again.
    /// Android `OwnerChange.adopt` (docs/2026-12-19-cursor-follows-account.md).
    func adopt(owner: String) {
        if let stamped = defaults.string(forKey: ownerKey), stamped != owner { clear() }
        defaults.set(owner, forKey: ownerKey)
    }

    /// A cursor with no stamp takes the owner the app remembers from before this sign-in, so the
    /// run that follows can tell a switch from a return. A stamp is the engine's own record and is
    /// never replaced here.
    func claimIfUnstamped(for owner: String) {
        guard defaults.string(forKey: ownerKey) == nil else { return }
        defaults.set(owner, forKey: ownerKey)
    }

    // MARK: Resurrect on sight (spec-resurrect-on-sight.md, section 5)

    /// Tasks deleted while signed out, remembered at the next sign-in so they come back when the
    /// account lists them. Sign-out keeps them, as it keeps the version, and Erase all data clears
    /// them (`TaskStore.eraseAllData`).
    func rememberedDeletes() -> Set<String> {
        Set(defaults.stringArray(forKey: AppGroupDefaults.Key.resurrectOnSight) ?? [])
    }

    func rememberDeletes(_ ids: some Sequence<String>) { saveRemembered(rememberedDeletes().union(ids)) }

    /// Forget exactly `ids`. An id remembered since the caller read the list survives.
    func forgetRememberedDeletes(_ ids: Set<String>) { saveRemembered(rememberedDeletes().subtracting(ids)) }

    /// A sign-in has begun and its drop hasn't run yet. Set before the token exists, so the next
    /// engine run of any kind drops first. It records order, not who signed out: the drop itself
    /// still decides by the cursor.
    func markSignInDropOwed() { defaults.set(true, forKey: signInDropKey) }
    func signInDropOwed() -> Bool { defaults.bool(forKey: signInDropKey) }
    func clearSignInDropOwed() { defaults.removeObject(forKey: signInDropKey) }

    /// The server refused the last session's token, and no session has started since. It's stored
    /// so the device can still say "sign in again" after a relaunch
    /// (docs/2026-12-19-rejected-session.md).
    public func markSessionEnded() { defaults.set(true, forKey: sessionEndedKey) }
    func sessionEnded() -> Bool { defaults.bool(forKey: sessionEndedKey) }
    func clearSessionEnded() { defaults.removeObject(forKey: sessionEndedKey) }

    private func saveRemembered(_ ids: Set<String>) {
        if ids.isEmpty { defaults.removeObject(forKey: AppGroupDefaults.Key.resurrectOnSight) }
        else { defaults.set(ids.sorted(), forKey: AppGroupDefaults.Key.resurrectOnSight) }
    }
}
