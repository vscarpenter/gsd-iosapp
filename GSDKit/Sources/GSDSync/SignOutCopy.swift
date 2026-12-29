import Foundation

/// What the sign-out and account-switch dialogs say about changes that haven't synced
/// (docs/2026-12-29-safer-sign-out.md). Android says the same in `strings.xml`.
///
/// Edits and deletes differ on purpose. The next sign-in uploads every task on the device, but it
/// drops the deletes queued before it, so a deleted task comes back when the account still lists it.
public enum SignOutCopy {
    public static let unsyncedBody = String(localized: "Edits stay on this device and upload the next time you sign in. Tasks you deleted may come back.")

    public static func unsyncedTitle(count: Int) -> String {
        count == 1 ? String(localized: "1 change hasn't synced") : String(localized: "\(count) changes haven't synced")
    }

    public static func everywhereBody(unsynced count: Int) -> String {
        let body = String(localized: "This ends every session for this account, on this device and every other one, including AI assistants set up with a token from it. Each one will need to sign in again.")
        return count == 0 ? body : "\(body)\n\n\(unsyncedTitle(count: count)). \(unsyncedBody)"
    }

    /// Nil when everything has synced, so the account-switch prompt reads as it always has.
    public static func startFreshNote(unsynced count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: String(localized: "1 change on this device hasn't synced. Starting fresh erases it.")
        default: String(localized: "\(count) changes on this device haven't synced. Starting fresh erases them.")
        }
    }
}
