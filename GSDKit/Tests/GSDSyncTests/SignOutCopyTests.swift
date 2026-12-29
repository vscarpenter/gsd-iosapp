import Testing
@testable import GSDSync

/// The approved wording (docs/2026-12-29-safer-sign-out.md). Android says the same in `strings.xml`.
struct SignOutCopyTests {
    private let edits = "Edits stay on this device and upload the next time you sign in. Tasks you deleted may come back."
    private let everySession = "This ends every session for this account, on this device and every other one, "
        + "including AI assistants set up with a token from it. Each one will need to sign in again."

    @Test func theTitleCountsTheChanges() {
        #expect(SignOutCopy.unsyncedTitle(count: 1) == "1 change hasn't synced")
        #expect(SignOutCopy.unsyncedTitle(count: 3) == "3 changes haven't synced")
    }

    @Test func theBodySaysWhatHappensToEditsAndDeletes() {
        #expect(SignOutCopy.unsyncedBody == edits)
    }

    @Test func signingOutEverywhereMentionsUnsyncedChangesOnlyWhenThereAreSome() {
        #expect(SignOutCopy.everywhereBody(unsynced: 0) == everySession)
        #expect(SignOutCopy.everywhereBody(unsynced: 2) == "\(everySession)\n\n2 changes haven't synced. \(edits)")
    }

    @Test func startingFreshSaysWhatItErases() {
        #expect(SignOutCopy.startFreshNote(unsynced: 0) == nil)
        #expect(SignOutCopy.startFreshNote(unsynced: 1)
            == "1 change on this device hasn't synced. Starting fresh erases it.")
        #expect(SignOutCopy.startFreshNote(unsynced: 3)
            == "3 changes on this device haven't synced. Starting fresh erases them.")
    }
}
