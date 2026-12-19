import Testing
import Foundation
@testable import GSDSync
@testable import GSDWire

struct AccountSwitchTests {
    @Test func firstEverSignInProceeds() {
        #expect(AccountSwitch.evaluate(lastOwnerId: nil, newOwnerId: "u1",
                                       hasLocalActiveTasks: true) == .proceed)
    }
    @Test func sameAccountProceeds() {
        #expect(AccountSwitch.evaluate(lastOwnerId: "u1", newOwnerId: "u1",
                                       hasLocalActiveTasks: true) == .proceed)
    }
    @Test func differentAccountWithNoLocalTasksProceeds() {
        #expect(AccountSwitch.evaluate(lastOwnerId: "u1", newOwnerId: "u2",
                                       hasLocalActiveTasks: false) == .proceed)
    }
    @Test func differentAccountWithLocalTasksPrompts() {
        #expect(AccountSwitch.evaluate(lastOwnerId: "u1", newOwnerId: "u2",
                                       hasLocalActiveTasks: true) == .prompt)
    }

    // MARK: The accepted account (docs/2026-12-19-account-choice-hold.md)

    private func defaults() -> UserDefaults { UserDefaults(suiteName: "accepted.\(UUID().uuidString)")! }

    @Test func theAcceptedAccountIsTheOneStored() {
        let defaults = defaults()
        defaults.set("u1", forKey: AccountSwitch.acceptedOwnerKey)
        #expect(AccountSwitch.isAccepted("u1", in: defaults))
        #expect(!AccountSwitch.isAccepted("u2", in: defaults))
    }

    @Test func noAccountIsAcceptedUntilOneIsStored() {
        #expect(!AccountSwitch.isAccepted("u1", in: defaults()))
    }

    // Installs in the field already hold their owner under this name. A new name would read as
    // "nothing accepted" and forget which account the device's tasks belong to.
    @Test func theKeyIsTheOneInstallsAlreadyHold() {
        #expect(AccountSwitch.acceptedOwnerKey == "gsd.lastOwnerId")
    }
}
