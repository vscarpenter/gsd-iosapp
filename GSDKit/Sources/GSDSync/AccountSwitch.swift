import Foundation

/// Pure decision for the cross-account guard (design 2026-06-10 Fix C): the §7.4 first-sync
/// seed would silently upload the PREVIOUS account's local tasks into a DIFFERENT account —
/// that needs explicit user consent. `public` — the App's SessionStore routes on it.
public enum AccountSwitch {
    public enum Decision: Equatable, Sendable { case proceed, prompt }

    /// Where the app keeps the account it has accepted for this device's tasks. `SessionStore`
    /// writes it through `accept` when a sign-in proceeds or the user chooses, and the engine reads
    /// it through `isAccepted` before every run (docs/2026-12-19-account-choice-hold.md).
    public static let acceptedOwnerKey = "gsd.lastOwnerId"

    /// The account accepted for this device's tasks, if any.
    public static func acceptedOwner(in defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: acceptedOwnerKey)
    }

    /// Record `owner` as the account accepted for this device's tasks.
    public static func accept(_ owner: String, in defaults: UserDefaults = .standard) {
        defaults.set(owner, forKey: acceptedOwnerKey)
    }

    /// Whether `owner` is the account the app has accepted. No stored account accepts none.
    public static func isAccepted(_ owner: String, in defaults: UserDefaults = .standard) -> Bool {
        acceptedOwner(in: defaults) == owner
    }

    /// `.prompt` only when a previous owner is known, the new owner differs, and there are
    /// local active tasks to leak. First-ever sign-in (no recorded owner) and same-account
    /// re-auth keep today's behavior. Archived tasks never sync, so they don't gate this.
    public static func evaluate(lastOwnerId: String?, newOwnerId: String,
                                hasLocalActiveTasks: Bool) -> Decision {
        guard let lastOwnerId, lastOwnerId != newOwnerId, hasLocalActiveTasks else { return .proceed }
        return .prompt
    }
}
