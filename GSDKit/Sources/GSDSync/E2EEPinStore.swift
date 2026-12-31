import Foundation
import GSDStore

/// Local TOFU pin for an account's E2EE vault, preventing silent downgrade or rollback attacks.
public struct E2EEPin: Codable, Equatable, Sendable {
    public let ownerId: String
    public let vaultUuid: String
    public let vaultVersion: Int
    public let keyVersion: Int

    public init(ownerId: String, vaultUuid: String, vaultVersion: Int, keyVersion: Int) {
        self.ownerId = ownerId
        self.vaultUuid = vaultUuid
        self.vaultVersion = vaultVersion
        self.keyVersion = keyVersion
    }
}

/// Persists the monotonic E2EE TOFU pin in App-Group defaults (preserved across sign-out and 401;
/// cleared only on Erase All Data, account switch, or explicit vault-reset acknowledgement).
public struct E2EEPinStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "gsd.e2ee.pin"

    public init(defaults: UserDefaults = AppGroupDefaults.shared) {
        self.defaults = defaults
    }

    public func load(for ownerId: String) -> E2EEPin? {
        guard let data = defaults.data(forKey: key),
              let pin = try? JSONDecoder().decode(E2EEPin.self, from: data),
              pin.ownerId == ownerId else {
            return nil
        }
        return pin
    }

    public func save(_ pin: E2EEPin) {
        guard let data = try? JSONEncoder().encode(pin) else { return }
        defaults.set(data, forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }
}
