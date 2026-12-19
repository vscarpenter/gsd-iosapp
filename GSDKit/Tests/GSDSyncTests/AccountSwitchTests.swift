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

    @Test func acceptingAnAccountMakesItTheAcceptedOne() {
        let defaults = defaults()
        AccountSwitch.accept("u1", in: defaults)
        #expect(AccountSwitch.acceptedOwner(in: defaults) == "u1")
        AccountSwitch.accept("u2", in: defaults)
        #expect(AccountSwitch.isAccepted("u2", in: defaults))
        #expect(!AccountSwitch.isAccepted("u1", in: defaults))
    }

    // The app writes through `accept` and the engine reads through `isAccepted`, each with its
    // default store. If those defaults ever differed, every signed-in user would be held for good.
    @Test func theWriterAndTheReaderShareOneStoreByDefault() {
        let before = AccountSwitch.acceptedOwner()
        defer {
            if let before { AccountSwitch.accept(before) }
            else { UserDefaults.standard.removeObject(forKey: AccountSwitch.acceptedOwnerKey) }
        }
        let probe = "probe-\(UUID().uuidString)"
        AccountSwitch.accept(probe)
        #expect(AccountSwitch.isAccepted(probe))
        #expect(AccountSwitch.acceptedOwner() == probe)
        #expect(UserDefaults.standard.string(forKey: AccountSwitch.acceptedOwnerKey) == probe)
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
