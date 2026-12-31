import Foundation
import Security
import GSDModel

/// Persisted unlocked E2EE key bundle stored in the App Group Keychain (never backed up to iCloud).
public struct StoredE2EEKey: Codable, Equatable, Sendable {
    public let ownerId: String
    public let vaultUuid: String
    public let keyVersion: Int
    public let dekBase64Url: String

    public init(ownerId: String, vaultUuid: String, keyVersion: Int, dekBase64Url: String) {
        self.ownerId = ownerId
        self.vaultUuid = vaultUuid
        self.keyVersion = keyVersion
        self.dekBase64Url = dekBase64Url
    }

    public func dekBytes() throws -> Data {
        let data = try E2EECrypto.decodeBase64Url(dekBase64Url)
        guard data.count == E2EEConstants.dekBytes else {
            throw E2EEError.invalidKey("Stored DEK length is invalid")
        }
        return data
    }
}

/// Abstract DEK store so tests use in-memory storage and the live app + Share Extension share the Keychain.
public protocol E2EEKeyStore: Sendable {
    func load(for ownerId: String) -> StoredE2EEKey?
    @discardableResult func save(_ key: StoredE2EEKey) -> Bool
    func clear()
}

/// App-Group Keychain store for the unlocked DEK (`group.dev.vinny.gsd`).
/// Uses `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` + `kSecUseDataProtectionKeychain: true`
/// so the key is shared with `GSDShareExtension` and survives background refresh without ever
/// migrating to iCloud Keychain or encrypted device backups.
public final class SharedE2EEKeychain: E2EEKeyStore, Sendable {
    public static let shared = SharedE2EEKeychain()
    public static let service = "dev.vinny.gsd.e2ee"
    public static let account = "vault-dek-v1"
    public static let accessGroup = AppGroup.id

    private init() {}

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrAccessGroup as String: Self.accessGroup,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    public func load(for ownerId: String) -> StoredE2EEKey? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let stored = try? JSONDecoder().decode(StoredE2EEKey.self, from: data),
              stored.ownerId == ownerId else {
            return nil
        }
        return stored
    }

    @discardableResult
    public func save(_ key: StoredE2EEKey) -> Bool {
        guard let data = try? JSONEncoder().encode(key) else { return false }
        SecItemDelete(baseQuery as CFDictionary)
        var add = baseQuery
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    public func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// Thread-safe in-memory DEK store for unit tests and isolated demo harness launches.
public final class InMemoryE2EEKeyStore: E2EEKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: StoredE2EEKey?

    public init(_ initial: StoredE2EEKey? = nil) { self.stored = initial }

    public func load(for ownerId: String) -> StoredE2EEKey? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, stored.ownerId == ownerId else { return nil }
        return stored
    }

    @discardableResult
    public func save(_ key: StoredE2EEKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        stored = key
        return true
    }

    public func clear() {
        lock.lock(); defer { lock.unlock() }
        stored = nil
    }
}
