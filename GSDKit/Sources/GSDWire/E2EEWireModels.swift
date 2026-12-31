import Foundation
import GSDModel

// MARK: - Vault & Lifecycle Wire Models

public struct VaultKdfParams: Codable, Equatable, Sendable {
    public let iterations: Int
    public init(iterations: Int) { self.iterations = iterations }
}

public struct VaultRecord: Codable, Equatable, Sendable {
    public let id: String
    public let user: String
    public let vaultUuid: String
    public let state: String
    public let vaultVersion: Int
    public let keyVersion: Int
    public let passphraseVersion: Int
    public let recoveryVersion: Int
    public let kdf: String
    public let kdfParams: VaultKdfParams
    public let kdfSalt: String
    public let recoverySalt: String
    public let vaultAuthSalt: String
    public let wrappedDekPassphrase: String
    public let wrappedDekRecovery: String
    public let vaultAuthHash: String
    public let pendingKeyVersion: Int?
    public let pendingPassphraseVersion: Int?
    public let pendingRecoveryVersion: Int?
    public let pendingKdf: String?
    public let pendingKdfParams: VaultKdfParams?
    public let pendingKdfSalt: String?
    public let pendingRecoverySalt: String?
    public let pendingVaultAuthSalt: String?
    public let pendingWrappedDekPassphrase: String?
    public let pendingWrappedDekRecovery: String?
    public let pendingVaultAuthHash: String?

    public init(
        id: String, user: String, vaultUuid: String, state: String,
        vaultVersion: Int, keyVersion: Int, passphraseVersion: Int, recoveryVersion: Int,
        kdf: String, kdfParams: VaultKdfParams, kdfSalt: String, recoverySalt: String,
        vaultAuthSalt: String, wrappedDekPassphrase: String, wrappedDekRecovery: String,
        vaultAuthHash: String,
        pendingKeyVersion: Int? = nil, pendingPassphraseVersion: Int? = nil,
        pendingRecoveryVersion: Int? = nil, pendingKdf: String? = nil,
        pendingKdfParams: VaultKdfParams? = nil, pendingKdfSalt: String? = nil,
        pendingRecoverySalt: String? = nil, pendingVaultAuthSalt: String? = nil,
        pendingWrappedDekPassphrase: String? = nil, pendingWrappedDekRecovery: String? = nil,
        pendingVaultAuthHash: String? = nil
    ) {
        self.id = id; self.user = user; self.vaultUuid = vaultUuid; self.state = state
        self.vaultVersion = vaultVersion; self.keyVersion = keyVersion
        self.passphraseVersion = passphraseVersion; self.recoveryVersion = recoveryVersion
        self.kdf = kdf; self.kdfParams = kdfParams; self.kdfSalt = kdfSalt
        self.recoverySalt = recoverySalt; self.vaultAuthSalt = vaultAuthSalt
        self.wrappedDekPassphrase = wrappedDekPassphrase; self.wrappedDekRecovery = wrappedDekRecovery
        self.vaultAuthHash = vaultAuthHash
        self.pendingKeyVersion = pendingKeyVersion; self.pendingPassphraseVersion = pendingPassphraseVersion
        self.pendingRecoveryVersion = pendingRecoveryVersion; self.pendingKdf = pendingKdf
        self.pendingKdfParams = pendingKdfParams; self.pendingKdfSalt = pendingKdfSalt
        self.pendingRecoverySalt = pendingRecoverySalt; self.pendingVaultAuthSalt = pendingVaultAuthSalt
        self.pendingWrappedDekPassphrase = pendingWrappedDekPassphrase
        self.pendingWrappedDekRecovery = pendingWrappedDekRecovery
        self.pendingVaultAuthHash = pendingVaultAuthHash
    }

    enum CodingKeys: String, CodingKey {
        case id, user, state, kdf
        case vaultUuid = "vault_uuid"
        case vaultVersion = "vault_version"
        case keyVersion = "key_version"
        case passphraseVersion = "passphrase_version"
        case recoveryVersion = "recovery_version"
        case kdfParams = "kdf_params"
        case kdfSalt = "kdf_salt"
        case recoverySalt = "recovery_salt"
        case vaultAuthSalt = "vault_auth_salt"
        case wrappedDekPassphrase = "wrapped_dek_passphrase"
        case wrappedDekRecovery = "wrapped_dek_recovery"
        case vaultAuthHash = "vault_auth_hash"
        case pendingKeyVersion = "pending_key_version"
        case pendingPassphraseVersion = "pending_passphrase_version"
        case pendingRecoveryVersion = "pending_recovery_version"
        case pendingKdf = "pending_kdf"
        case pendingKdfParams = "pending_kdf_params"
        case pendingKdfSalt = "pending_kdf_salt"
        case pendingRecoverySalt = "pending_recovery_salt"
        case pendingVaultAuthSalt = "pending_vault_auth_salt"
        case pendingWrappedDekPassphrase = "pending_wrapped_dek_passphrase"
        case pendingWrappedDekRecovery = "pending_wrapped_dek_recovery"
        case pendingVaultAuthHash = "pending_vault_auth_hash"
    }
}

public struct VaultStatusResponse: Decodable, Equatable, Sendable {
    public let hasVault: Bool
    public let enrollEnabled: Bool
    public let accountMode: String
    public let vault: VaultRecord?

    public init(hasVault: Bool, enrollEnabled: Bool, accountMode: String, vault: VaultRecord?) {
        self.hasVault = hasVault
        self.enrollEnabled = enrollEnabled
        self.accountMode = accountMode
        self.vault = vault
    }

    enum CodingKeys: String, CodingKey {
        case hasVault, enrollEnabled, accountMode, vault
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hasVault = try c.decodeIfPresent(Bool.self, forKey: .hasVault) ?? false
        enrollEnabled = try c.decodeIfPresent(Bool.self, forKey: .enrollEnabled) ?? false
        accountMode = try c.decodeIfPresent(String.self, forKey: .accountMode) ?? "legacy_opt_in"
        vault = try c.decodeIfPresent(VaultRecord.self, forKey: .vault)
    }
}

package struct VaultMutationResponse: Decodable, Sendable {
    package let vault: VaultRecord
}

package struct VaultCreateRequest: Encodable, Sendable {
    package let vaultUuid: String
    package let kdf: String
    package let kdfParams: VaultKdfParams
    package let kdfSalt: String
    package let recoverySalt: String
    package let vaultAuthSalt: String
    package let wrappedDekPassphrase: String
    package let wrappedDekRecovery: String
    package let vaultAuthHash: String
    package let deviceId: String

    package init(
        vaultUuid: String, kdf: String, kdfParams: VaultKdfParams, kdfSalt: String,
        recoverySalt: String, vaultAuthSalt: String, wrappedDekPassphrase: String,
        wrappedDekRecovery: String, vaultAuthHash: String, deviceId: String
    ) {
        self.vaultUuid = vaultUuid; self.kdf = kdf; self.kdfParams = kdfParams
        self.kdfSalt = kdfSalt; self.recoverySalt = recoverySalt; self.vaultAuthSalt = vaultAuthSalt
        self.wrappedDekPassphrase = wrappedDekPassphrase; self.wrappedDekRecovery = wrappedDekRecovery
        self.vaultAuthHash = vaultAuthHash; self.deviceId = deviceId
    }

    enum CodingKeys: String, CodingKey {
        case kdf
        case vaultUuid = "vault_uuid"
        case kdfParams = "kdf_params"
        case kdfSalt = "kdf_salt"
        case recoverySalt = "recovery_salt"
        case vaultAuthSalt = "vault_auth_salt"
        case wrappedDekPassphrase = "wrapped_dek_passphrase"
        case wrappedDekRecovery = "wrapped_dek_recovery"
        case vaultAuthHash = "vault_auth_hash"
        case deviceId = "device_id"
    }
}

package struct VaultPatchRequest: Encodable, Sendable {
    package let expectedVaultVersion: Int
    package let authProof: String
    package let nextAuthHash: String
    package let kdf: String?
    package let kdfParams: VaultKdfParams?
    package let kdfSalt: String?
    package let wrappedDekPassphrase: String?
    package let recoverySalt: String?
    package let wrappedDekRecovery: String?

    package init(
        expectedVaultVersion: Int, authProof: String, nextAuthHash: String,
        kdf: String?, kdfParams: VaultKdfParams?, kdfSalt: String?,
        wrappedDekPassphrase: String?, recoverySalt: String?, wrappedDekRecovery: String?
    ) {
        self.expectedVaultVersion = expectedVaultVersion; self.authProof = authProof
        self.nextAuthHash = nextAuthHash; self.kdf = kdf; self.kdfParams = kdfParams
        self.kdfSalt = kdfSalt; self.wrappedDekPassphrase = wrappedDekPassphrase
        self.recoverySalt = recoverySalt; self.wrappedDekRecovery = wrappedDekRecovery
    }

    enum CodingKeys: String, CodingKey {
        case kdf
        case expectedVaultVersion = "expected_vault_version"
        case authProof = "auth_proof"
        case nextAuthHash = "next_auth_hash"
        case kdfParams = "kdf_params"
        case kdfSalt = "kdf_salt"
        case wrappedDekPassphrase = "wrapped_dek_passphrase"
        case recoverySalt = "recovery_salt"
        case wrappedDekRecovery = "wrapped_dek_recovery"
    }
}

package struct VaultResetPayload: Encodable, Sendable {
    package let vaultUuid: String
    package let kdf: String
    package let kdfParams: VaultKdfParams
    package let kdfSalt: String
    package let recoverySalt: String
    package let vaultAuthSalt: String
    package let wrappedDekPassphrase: String
    package let wrappedDekRecovery: String
    package let vaultAuthHash: String

    package init(
        vaultUuid: String, kdf: String, kdfParams: VaultKdfParams, kdfSalt: String,
        recoverySalt: String, vaultAuthSalt: String, wrappedDekPassphrase: String,
        wrappedDekRecovery: String, vaultAuthHash: String
    ) {
        self.vaultUuid = vaultUuid; self.kdf = kdf; self.kdfParams = kdfParams
        self.kdfSalt = kdfSalt; self.recoverySalt = recoverySalt; self.vaultAuthSalt = vaultAuthSalt
        self.wrappedDekPassphrase = wrappedDekPassphrase; self.wrappedDekRecovery = wrappedDekRecovery
        self.vaultAuthHash = vaultAuthHash
    }

    enum CodingKeys: String, CodingKey {
        case kdf
        case vaultUuid = "vault_uuid"
        case kdfParams = "kdf_params"
        case kdfSalt = "kdf_salt"
        case recoverySalt = "recovery_salt"
        case vaultAuthSalt = "vault_auth_salt"
        case wrappedDekPassphrase = "wrapped_dek_passphrase"
        case wrappedDekRecovery = "wrapped_dek_recovery"
        case vaultAuthHash = "vault_auth_hash"
    }
}

package struct VaultResetRequest: Encodable, Sendable {
    package let confirm: String
    package let vault: VaultResetPayload
    package init(confirm: String, vault: VaultResetPayload) {
        self.confirm = confirm; self.vault = vault
    }
}

package struct MigrationSourceResponse: Decodable, Sendable {
    package let page: Int
    package let perPage: Int
    package let totalItems: Int
    package let totalPages: Int
    package let items: [PocketBaseTaskRecord]
}

package struct MigrateBatchItem: Encodable, Sendable {
    package let taskId: String
    package let clientUpdatedAt: String
    package let deviceId: String
    package let encVersion: Int
    package let keyVersion: Int
    package let ciphertext: String

    package init(taskId: String, clientUpdatedAt: String, deviceId: String,
                 encVersion: Int, keyVersion: Int, ciphertext: String) {
        self.taskId = taskId; self.clientUpdatedAt = clientUpdatedAt; self.deviceId = deviceId
        self.encVersion = encVersion; self.keyVersion = keyVersion; self.ciphertext = ciphertext
    }

    enum CodingKeys: String, CodingKey {
        case ciphertext
        case taskId = "task_id"
        case clientUpdatedAt = "client_updated_at"
        case deviceId = "device_id"
        case encVersion = "enc_version"
        case keyVersion = "key_version"
    }
}

package struct MigrateBatchRequest: Encodable, Sendable {
    package let deviceId: String
    package let items: [MigrateBatchItem]

    package init(deviceId: String, items: [MigrateBatchItem]) {
        self.deviceId = deviceId; self.items = items
    }

    enum CodingKeys: String, CodingKey {
        case items
        case deviceId = "device_id"
    }
}

package struct FinalizeMigrationResponse: Decodable, Sendable {
    package let migratedCount: Int
    package let vault: VaultRecord?
}

package struct RotationStartRequest: Encodable, Sendable {
    package let expectedVaultVersion: Int
    package let authProof: String
    package let nextAuthHash: String
    package let pendingKeyVersion: Int
    package let pendingPassphraseVersion: Int
    package let pendingRecoveryVersion: Int
    package let pendingKdf: String
    package let pendingKdfParams: VaultKdfParams
    package let pendingKdfSalt: String
    package let pendingRecoverySalt: String
    package let pendingVaultAuthSalt: String
    package let pendingWrappedDekPassphrase: String
    package let pendingWrappedDekRecovery: String
    package let pendingVaultAuthHash: String
    package let deviceId: String

    package init(
        expectedVaultVersion: Int, authProof: String, nextAuthHash: String,
        pendingKeyVersion: Int, pendingPassphraseVersion: Int, pendingRecoveryVersion: Int,
        pendingKdf: String, pendingKdfParams: VaultKdfParams, pendingKdfSalt: String,
        pendingRecoverySalt: String, pendingVaultAuthSalt: String,
        pendingWrappedDekPassphrase: String, pendingWrappedDekRecovery: String,
        pendingVaultAuthHash: String, deviceId: String
    ) {
        self.expectedVaultVersion = expectedVaultVersion; self.authProof = authProof
        self.nextAuthHash = nextAuthHash; self.pendingKeyVersion = pendingKeyVersion
        self.pendingPassphraseVersion = pendingPassphraseVersion
        self.pendingRecoveryVersion = pendingRecoveryVersion; self.pendingKdf = pendingKdf
        self.pendingKdfParams = pendingKdfParams; self.pendingKdfSalt = pendingKdfSalt
        self.pendingRecoverySalt = pendingRecoverySalt; self.pendingVaultAuthSalt = pendingVaultAuthSalt
        self.pendingWrappedDekPassphrase = pendingWrappedDekPassphrase
        self.pendingWrappedDekRecovery = pendingWrappedDekRecovery
        self.pendingVaultAuthHash = pendingVaultAuthHash; self.deviceId = deviceId
    }

    enum CodingKeys: String, CodingKey {
        case expectedVaultVersion = "expected_vault_version"
        case authProof = "auth_proof"
        case nextAuthHash = "next_auth_hash"
        case pendingKeyVersion = "pending_key_version"
        case pendingPassphraseVersion = "pending_passphrase_version"
        case pendingRecoveryVersion = "pending_recovery_version"
        case pendingKdf = "pending_kdf"
        case pendingKdfParams = "pending_kdf_params"
        case pendingKdfSalt = "pending_kdf_salt"
        case pendingRecoverySalt = "pending_recovery_salt"
        case pendingVaultAuthSalt = "pending_vault_auth_salt"
        case pendingWrappedDekPassphrase = "pending_wrapped_dek_passphrase"
        case pendingWrappedDekRecovery = "pending_wrapped_dek_recovery"
        case pendingVaultAuthHash = "pending_vault_auth_hash"
        case deviceId = "device_id"
    }
}

package struct RotationStartResponse: Decodable, Sendable {
    package let state: String
    package let remaining: Int
    package let vault: VaultRecord
}

package struct RotationSourceResponse: Decodable, Sendable {
    package let remaining: Int
    package let items: [EncryptedTaskRecord]
}

package struct RotationBatchItem: Encodable, Sendable {
    package let taskId: String
    package let expectedVersion: String
    package let keyVersion: Int
    package let ciphertext: String

    package init(taskId: String, expectedVersion: String, keyVersion: Int, ciphertext: String) {
        self.taskId = taskId; self.expectedVersion = expectedVersion
        self.keyVersion = keyVersion; self.ciphertext = ciphertext
    }

    enum CodingKeys: String, CodingKey {
        case ciphertext
        case taskId = "task_id"
        case expectedVersion = "expected_version"
        case keyVersion = "key_version"
    }
}

package struct RotationBatchRequest: Encodable, Sendable {
    package let deviceId: String
    package let items: [RotationBatchItem]

    package init(deviceId: String, items: [RotationBatchItem]) {
        self.deviceId = deviceId; self.items = items
    }

    enum CodingKeys: String, CodingKey {
        case items
        case deviceId = "device_id"
    }
}

package struct RotationFinalizeRequest: Encodable, Sendable {
    package let expectedVaultVersion: Int
    package let pendingAuthProof: String
    package let nextNewAuthHash: String

    package init(expectedVaultVersion: Int, pendingAuthProof: String, nextNewAuthHash: String) {
        self.expectedVaultVersion = expectedVaultVersion
        self.pendingAuthProof = pendingAuthProof
        self.nextNewAuthHash = nextNewAuthHash
    }

    enum CodingKeys: String, CodingKey {
        case expectedVaultVersion = "expected_vault_version"
        case pendingAuthProof = "pending_auth_proof"
        case nextNewAuthHash = "next_new_auth_hash"
    }
}

package struct RotationAbortRequest: Encodable, Sendable {
    package let expectedVaultVersion: Int
    package let authProof: String
    package let nextAuthHash: String

    package init(expectedVaultVersion: Int, authProof: String, nextAuthHash: String) {
        self.expectedVaultVersion = expectedVaultVersion
        self.authProof = authProof
        self.nextAuthHash = nextAuthHash
    }

    enum CodingKeys: String, CodingKey {
        case expectedVaultVersion = "expected_vault_version"
        case authProof = "auth_proof"
        case nextAuthHash = "next_auth_hash"
    }
}

package struct SessionRevokeOthersResponse: Decodable, Sendable {
    package let token: String
}

// MARK: - Encrypted Task Wire Record & Payload Mapping

package struct EncryptedTaskRecord: Codable, Equatable, Sendable, RemoteTaskKeyed {
    package let id: String
    package let owner: String
    package let taskId: String
    package let clientUpdatedAt: String
    package let deviceId: String
    package let encVersion: Int
    package let keyVersion: Int
    package let ciphertext: String
    package let created: String
    package let updated: String

    enum CodingKeys: String, CodingKey {
        case id, owner, ciphertext, created, updated
        case taskId = "task_id"
        case clientUpdatedAt = "client_updated_at"
        case deviceId = "device_id"
        case encVersion = "enc_version"
        case keyVersion = "key_version"
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        owner = try c.decodeIfPresent(String.self, forKey: .owner) ?? ""
        taskId = try c.decode(String.self, forKey: .taskId)
        clientUpdatedAt = try c.decodeIfPresent(String.self, forKey: .clientUpdatedAt) ?? ""
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        encVersion = try c.decodeIfPresent(Int.self, forKey: .encVersion) ?? 1
        keyVersion = try c.decodeIfPresent(Int.self, forKey: .keyVersion) ?? 1
        ciphertext = try c.decodeIfPresent(String.self, forKey: .ciphertext) ?? ""
        created = try c.decodeIfPresent(String.self, forKey: .created) ?? ""
        updated = try c.decodeIfPresent(String.self, forKey: .updated) ?? ""
    }

    package init(id: String, owner: String, taskId: String, clientUpdatedAt: String,
                 deviceId: String, encVersion: Int, keyVersion: Int, ciphertext: String,
                 created: String = "", updated: String = "") {
        self.id = id; self.owner = owner; self.taskId = taskId
        self.clientUpdatedAt = clientUpdatedAt; self.deviceId = deviceId
        self.encVersion = encVersion; self.keyVersion = keyVersion
        self.ciphertext = ciphertext; self.created = created; self.updated = updated
    }
}

package struct EncryptedTaskWriteBody: Encodable, Equatable, Sendable {
    package let owner: String
    package let taskId: String
    package let clientUpdatedAt: String
    package let deviceId: String
    package let encVersion: Int
    package let keyVersion: Int
    package let ciphertext: String

    enum CodingKeys: String, CodingKey {
        case owner, ciphertext
        case taskId = "task_id"
        case clientUpdatedAt = "client_updated_at"
        case deviceId = "device_id"
        case encVersion = "enc_version"
        case keyVersion = "key_version"
    }
}

/// Time entry inside the encrypted JSON payload. Accepts both iOS (`minutes`) and Web/MCP (`endedAt`, `notes`).
private struct EncryptedTimeEntry: Codable {
    let id: String
    let startedAt: String
    let endedAt: String?
    let notes: String?
    let minutes: Int?

    func toWireTimeEntry() -> WireTimeEntry {
        if let minutes { return WireTimeEntry(id: id, startedAt: startedAt, minutes: minutes) }
        if let start = WireDate.parse(startedAt), let endStr = endedAt, let end = WireDate.parse(endStr) {
            let mins = max(0, Int((end.timeIntervalSince(start) / 60).rounded(.down)))
            return WireTimeEntry(id: id, startedAt: startedAt, minutes: mins)
        }
        return WireTimeEntry(id: id, startedAt: startedAt, minutes: 0)
    }
}

/// Canonical `GSD-E2EE-v1` encrypted task JSON payload (`v: 1`).
private struct EncryptedTaskPayloadV1: Codable {
    let v: Int
    let title: String
    let description: String
    let urgent: Bool
    let important: Bool
    let quadrant: String
    let dueDate: String
    let completed: Bool
    let completedAt: String
    let recurrence: String
    let tags: [String]
    let subtasks: [Subtask]
    let dependencies: [String]
    let notificationEnabled: Bool
    let notificationSent: Bool
    let notifyBefore: Int?
    let lastNotificationAt: String
    let estimatedMinutes: Int?
    let timeSpent: Int
    let timeEntries: [EncryptedTimeEntry]
    let snoozedUntil: String
    let savedAt: String?
    let focusDate: String?
    let focusRank: Double?
    let clientCreatedAt: String

    enum CodingKeys: String, CodingKey {
        case v, title, description, urgent, important, quadrant
        case dueDate = "due_date"
        case completed
        case completedAt = "completed_at"
        case recurrence, tags, subtasks, dependencies
        case notificationEnabled = "notification_enabled"
        case notificationSent = "notification_sent"
        case notifyBefore = "notify_before"
        case lastNotificationAt = "last_notification_at"
        case estimatedMinutes = "estimated_minutes"
        case timeSpent = "time_spent"
        case timeEntries = "time_entries"
        case snoozedUntil = "snoozed_until"
        case savedAt = "saved_at"
        case focusDate = "focus_date"
        case focusRank = "focus_rank"
        case clientCreatedAt = "client_created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        guard v == E2EEConstants.payloadVersion else {
            throw E2EEError.invalidPayload("Unsupported payload version \(v)")
        }
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        urgent = try c.decodeIfPresent(Bool.self, forKey: .urgent) ?? false
        important = try c.decodeIfPresent(Bool.self, forKey: .important) ?? false
        quadrant = try c.decodeIfPresent(String.self, forKey: .quadrant) ?? ""
        dueDate = try c.decodeIfPresent(String.self, forKey: .dueDate) ?? ""
        completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt) ?? ""
        recurrence = try c.decodeIfPresent(String.self, forKey: .recurrence) ?? "none"
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        subtasks = try c.decodeIfPresent([Subtask].self, forKey: .subtasks) ?? []
        dependencies = try c.decodeIfPresent([String].self, forKey: .dependencies) ?? []
        notificationEnabled = try c.decodeIfPresent(Bool.self, forKey: .notificationEnabled) ?? true
        notificationSent = try c.decodeIfPresent(Bool.self, forKey: .notificationSent) ?? false
        notifyBefore = try? c.decodeIfPresent(Int.self, forKey: .notifyBefore)
        lastNotificationAt = try c.decodeIfPresent(String.self, forKey: .lastNotificationAt) ?? ""
        estimatedMinutes = try? c.decodeIfPresent(Int.self, forKey: .estimatedMinutes)
        timeSpent = try c.decodeIfPresent(Int.self, forKey: .timeSpent) ?? 0
        timeEntries = try c.decodeIfPresent([EncryptedTimeEntry].self, forKey: .timeEntries) ?? []
        snoozedUntil = try c.decodeIfPresent(String.self, forKey: .snoozedUntil) ?? ""
        savedAt = try c.decodeIfPresent(String.self, forKey: .savedAt)
        focusDate = try? c.decodeIfPresent(String.self, forKey: .focusDate)
        focusRank = try? c.decodeIfPresent(Double.self, forKey: .focusRank)
        clientCreatedAt = try c.decodeIfPresent(String.self, forKey: .clientCreatedAt) ?? ""
    }

    init(record: PocketBaseTaskRecord) {
        self.v = E2EEConstants.payloadVersion
        self.title = record.title
        self.description = record.description
        self.urgent = record.urgent
        self.important = record.important
        self.quadrant = record.quadrant
        self.dueDate = record.dueDate
        self.completed = record.completed
        self.completedAt = record.completedAt
        self.recurrence = record.recurrence
        self.tags = record.tags
        self.subtasks = record.subtasks
        self.dependencies = record.dependencies
        self.notificationEnabled = record.notificationEnabled
        self.notificationSent = record.notificationSent
        self.notifyBefore = record.notifyBefore
        self.lastNotificationAt = record.lastNotificationAt
        self.estimatedMinutes = record.estimatedMinutes
        self.timeSpent = record.timeSpent
        self.timeEntries = record.timeEntries.map {
            EncryptedTimeEntry(id: $0.id, startedAt: $0.startedAt, endedAt: nil, notes: nil, minutes: $0.minutes)
        }
        self.snoozedUntil = record.snoozedUntil
        self.savedAt = record.savedAt ?? ""
        self.focusDate = record.focusDate ?? ""
        self.focusRank = record.focusRank ?? 0
        self.clientCreatedAt = record.clientCreatedAt
    }
}

package enum E2EEWireMapper {
    /// Encrypt a wire task record into an `EncryptedTaskWriteBody`.
    /// IMPORTANT: callers MUST apply any `+1ms` `LWW.guardedVersion` bump to `record.clientUpdatedAt`
    /// BEFORE calling this function so the AAD's `client_updated_at` matches the wire column!
    package static func encrypt(
        _ record: PocketBaseTaskRecord, dek: Data, keyVersion: Int
    ) throws -> EncryptedTaskWriteBody {
        let payload = EncryptedTaskPayloadV1(record: record)
        let jsonData = try JSONEncoder().encode(payload)
        let meta = TaskAadMeta(
            owner: record.owner,
            taskId: record.taskId,
            clientUpdatedAt: record.clientUpdatedAt,
            encVersion: E2EEConstants.envelopeVersion,
            keyVersion: keyVersion
        )
        let ct = try E2EECrypto.encryptTaskPayload(dek: dek, meta: meta, payloadJson: jsonData)
        return EncryptedTaskWriteBody(
            owner: record.owner,
            taskId: record.taskId,
            clientUpdatedAt: record.clientUpdatedAt,
            deviceId: record.deviceId,
            encVersion: E2EEConstants.envelopeVersion,
            keyVersion: keyVersion,
            ciphertext: ct
        )
    }

    /// Decrypt an `EncryptedTaskRecord` back into a `PocketBaseTaskRecord` using raw wire `client_updated_at` in AAD.
    package static func decrypt(
        _ wire: EncryptedTaskRecord, dek: Data
    ) throws -> PocketBaseTaskRecord {
        let meta = TaskAadMeta(
            owner: wire.owner,
            taskId: wire.taskId,
            clientUpdatedAt: wire.clientUpdatedAt,
            encVersion: wire.encVersion,
            keyVersion: wire.keyVersion
        )
        let plainData = try E2EECrypto.decryptTaskPayload(dek: dek, meta: meta, ciphertext: wire.ciphertext)
        let payload: EncryptedTaskPayloadV1
        do {
            payload = try JSONDecoder().decode(EncryptedTaskPayloadV1.self, from: plainData)
        } catch let err as E2EEError {
            throw err
        } catch {
            throw E2EEError.invalidPayload("Malformed encrypted task JSON payload")
        }
        return PocketBaseTaskRecord(
            id: wire.id,
            taskId: wire.taskId,
            owner: wire.owner,
            title: payload.title,
            description: payload.description,
            urgent: payload.urgent,
            important: payload.important,
            quadrant: payload.quadrant,
            dueDate: payload.dueDate,
            completed: payload.completed,
            completedAt: payload.completedAt,
            recurrence: payload.recurrence,
            tags: payload.tags,
            subtasks: payload.subtasks,
            dependencies: payload.dependencies,
            notificationEnabled: payload.notificationEnabled,
            notificationSent: payload.notificationSent,
            notifyBefore: payload.notifyBefore ?? 0,
            lastNotificationAt: payload.lastNotificationAt,
            estimatedMinutes: payload.estimatedMinutes,
            timeSpent: payload.timeSpent,
            timeEntries: payload.timeEntries.map { $0.toWireTimeEntry() },
            snoozedUntil: payload.snoozedUntil,
            clientUpdatedAt: wire.clientUpdatedAt,
            clientCreatedAt: payload.clientCreatedAt.isEmpty ? wire.created : payload.clientCreatedAt,
            deviceId: wire.deviceId,
            updated: wire.updated,
            savedAt: payload.savedAt,
            focusDate: payload.focusDate,
            focusRank: payload.focusRank
        )
    }
}
