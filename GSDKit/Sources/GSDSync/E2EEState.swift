import Foundation
import GSDWire

/// Complete 10-state client E2EE state machine (mirroring web `lib/sync/e2ee/state.ts`).
public enum E2EEStatus: Equatable, Sendable {
    case plaintext(enrollEnabled: Bool)
    case newE2EEDefault
    case e2eeRequired
    case locked(vault: VaultRecord)
    case migrating(vault: VaultRecord, hasKey: Bool)
    case rotating(vault: VaultRecord, hasKey: Bool)
    case active(vault: VaultRecord)
    case vaultMissing(pin: E2EEPin)
    case vaultChanged(pin: E2EEPin, vault: VaultRecord)
    case vaultRollback(pin: E2EEPin, vault: VaultRecord)

    public var isSyncPaused: Bool {
        switch self {
        case .plaintext, .active: false
        case .newE2EEDefault, .e2eeRequired, .locked, .migrating, .rotating,
             .vaultMissing, .vaultChanged, .vaultRollback: true
        }
    }

    public var isEncryptedActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var activeVault: VaultRecord? {
        switch self {
        case .active(let v), .locked(let v), .migrating(let v, _),
             .rotating(let v, _), .vaultChanged(_, let v), .vaultRollback(_, let v):
            return v
        case .plaintext, .newE2EEDefault, .e2eeRequired, .vaultMissing:
            return nil
        }
    }

    /// Calm, actionable message shown in `SyncHealth` and Settings when sync is paused for E2EE.
    public var pausedMessage: String? {
        switch self {
        case .plaintext, .active:
            return nil
        case .newE2EEDefault, .e2eeRequired:
            return String(localized: "Set up end-to-end encryption in Settings to start syncing.")
        case .locked:
            return String(localized: "Sync is paused — unlock your encryption vault in Settings.")
        case .migrating:
            return String(localized: "Encryption migration is in progress — open Settings to finish.")
        case .rotating:
            return String(localized: "Encryption key rotation is in progress — open Settings to resume or wait.")
        case .vaultMissing:
            return String(localized: "Security warning: your server encryption vault is missing. Sync is paused.")
        case .vaultChanged:
            return String(localized: "Your encryption vault was reset on another device. Review in Settings.")
        case .vaultRollback:
            return String(localized: "Security warning: server encryption vault version rolled back. Sync is paused.")
        }
    }
}

public enum E2EEStateEvaluator {
    public static func evaluate(
        ownerId: String,
        status: VaultStatusResponse,
        pin: E2EEPin?,
        storedKey: StoredE2EEKey?
    ) -> E2EEStatus {
        guard status.hasVault, let vault = status.vault else {
            if let pin { return .vaultMissing(pin: pin) }
            if status.accountMode == "e2ee_required" { return .e2eeRequired }
            if status.accountMode == "new_e2ee_default" { return .newE2EEDefault }
            return .plaintext(enrollEnabled: status.enrollEnabled)
        }

        // Enforce monotonic TOFU pin invariants BEFORE unlocking or syncing.
        if let pin {
            if pin.vaultUuid != vault.vaultUuid {
                return .vaultChanged(pin: pin, vault: vault)
            }
            if vault.vaultVersion < pin.vaultVersion || vault.keyVersion < pin.keyVersion {
                return .vaultRollback(pin: pin, vault: vault)
            }
        }

        let hasMatchingKey = verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: storedKey)

        switch vault.state {
        case "migrating":
            return .migrating(vault: vault, hasKey: hasMatchingKey)
        case "rotating":
            return .rotating(vault: vault, hasKey: hasMatchingKey)
        case "active":
            return hasMatchingKey ? .active(vault: vault) : .locked(vault: vault)
        default:
            return .locked(vault: vault)
        }
    }

    public static func verifyStoredKey(ownerId: String, vault: VaultRecord, storedKey: StoredE2EEKey?) -> Bool {
        guard let storedKey,
              storedKey.ownerId == ownerId,
              storedKey.vaultUuid == vault.vaultUuid,
              storedKey.keyVersion == vault.keyVersion,
              let dek = try? storedKey.dekBytes(),
              let authSalt = try? E2EECrypto.decodeBase64Url(vault.vaultAuthSalt) else {
            return false
        }
        let proof = E2EECrypto.deriveVaultAuthProof(
            dek: dek,
            vaultAuthSalt: authSalt,
            userId: ownerId,
            vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion,
            vaultVersion: vault.vaultVersion
        )
        return E2EECrypto.constantTimeEqual(Data(proof.hashHex.utf8), Data(vault.vaultAuthHash.utf8))
    }
}
