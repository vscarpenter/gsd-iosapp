import Foundation
import GSDWire
import GSDStore

public struct E2EEProgress: Equatable, Sendable {
    public let completed: Int
    public let total: Int
    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

public enum E2EEVaultOperationError: Error, LocalizedError, Sendable {
    case notSignedIn
    case passphraseTooShort
    case vaultNotActive
    case keyUnavailable
    case alreadyMigrating
    case invalidState(String)

    public var errorDescription: String? {
        switch self {
        case .notSignedIn: return String(localized: "Sign in to manage end-to-end encryption.")
        case .passphraseTooShort: return String(localized: "Encryption passphrase must be at least 12 characters.")
        case .vaultNotActive: return String(localized: "Your encryption vault must be active and unlocked.")
        case .keyUnavailable: return String(localized: "Unlock your encryption vault first.")
        case .alreadyMigrating: return String(localized: "An encryption migration is already in progress.")
        case .invalidState(let msg): return msg
        }
    }
}

/// Complete client-side E2EE vault lifecycle actor: enable/migrate, unlock, change passphrase,
/// unlocked-device passphrase reset, regenerate recovery key, export MCP key JSON, full DEK rotation
/// (`key_version` N → N+1 via `rotation_staging`), and atomic vault reset.
public actor E2EEVaultManager {
    private let client: PocketBaseClient
    private let keyStore: any E2EEKeyStore
    private let pinStore: E2EEPinStore
    private let deviceId: String
    private let tokenProvider: @Sendable () async throws -> String?
    private let onNewSessionToken: (@Sendable (String) -> Void)?

    public init(
        client: PocketBaseClient,
        keyStore: any E2EEKeyStore = SharedE2EEKeychain.shared,
        pinStore: E2EEPinStore = E2EEPinStore(),
        deviceId: String,
        tokenProvider: @escaping @Sendable () async throws -> String?,
        onNewSessionToken: (@Sendable (String) -> Void)? = nil
    ) {
        self.client = client
        self.keyStore = keyStore
        self.pinStore = pinStore
        self.deviceId = deviceId
        self.tokenProvider = tokenProvider
        self.onNewSessionToken = onNewSessionToken
    }

    // MARK: State Evaluation

    public func refreshStatus() async throws -> E2EEStatus {
        let (token, ownerId) = try await requireSession()
        let response = try await client.fetchVaultStatus(token: token)
        let pin = pinStore.load(for: ownerId)
        let storedKey = keyStore.load(for: ownerId)
        let state = E2EEStateEvaluator.evaluate(ownerId: ownerId, status: response, pin: pin, storedKey: storedKey)
        // Advance monotonic TOFU pin whenever vault is valid and unlocked/matched.
        if case .active(let vault) = state {
            updatePinIfNewer(ownerId: ownerId, vault: vault)
        }
        return state
    }

    // MARK: Enable & Migrate

    /// Create a new E2EE vault, encrypt all existing plaintext tasks in batches of 50, finalize
    /// migration, persist DEK in Keychain, and update the monotonic TOFU pin.
    /// Returns the formatted 56-char Recovery Key (`GSD1-XXXX-...`).
    public func enableAndMigrate(
        passphrase: String,
        recoveryKeyRaw: Data? = nil,
        onProgress: (@Sendable (E2EEProgress) async -> Void)? = nil
    ) async throws -> (vault: VaultRecord, recoveryKey: String) {
        guard passphrase.count >= 12 else { throw E2EEVaultOperationError.passphraseTooShort }
        let (token, ownerId) = try await requireSession()

        let dek = try E2EECrypto.randomBytes(E2EEConstants.dekBytes)
        let recRaw = try recoveryKeyRaw ?? E2EECrypto.randomBytes(E2EEConstants.recoveryKeyBytes)
        let formattedRecovery = try E2EECrypto.formatRecoveryKey(recRaw)
        let vaultUuid = UUID().uuidString.lowercased()
        let kdfSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let recoverySalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let authSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let kdfSaltB64 = E2EECrypto.encodeBase64Url(kdfSalt)
        let recSaltB64 = E2EECrypto.encodeBase64Url(recoverySalt)
        let authSaltB64 = E2EECrypto.encodeBase64Url(authSalt)

        let passKek = try await E2EECrypto.derivePassphraseKekAsync(
            passphrase: passphrase, salt: kdfSalt, iterations: E2EEConstants.pbkdf2DefaultIterations
        )
        let recKek = try E2EECrypto.deriveRecoveryKek(
            recoveryKey: recRaw, recoverySalt: recoverySalt, userId: ownerId, vaultUuid: vaultUuid
        )
        let passAad = E2EECrypto.buildPassphraseWrapAad(
            userId: ownerId, vaultUuid: vaultUuid, keyVersion: 1, passphraseVersion: 1,
            kdf: "pbkdf2-sha256", iterations: E2EEConstants.pbkdf2DefaultIterations, kdfSalt: kdfSaltB64
        )
        let recAad = E2EECrypto.buildRecoveryWrapAad(
            userId: ownerId, vaultUuid: vaultUuid, keyVersion: 1, recoveryVersion: 1, recoverySalt: recSaltB64
        )
        let wrappedPass = try E2EECrypto.wrapDek(dek: dek, kek: passKek, aad: passAad)
        let wrappedRec = try E2EECrypto.wrapDek(dek: dek, kek: recKek, aad: recAad)
        let authProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vaultUuid, keyVersion: 1, vaultVersion: 1
        )

        let createReq = VaultCreateRequest(
            vaultUuid: vaultUuid,
            kdf: "pbkdf2-sha256",
            kdfParams: VaultKdfParams(iterations: E2EEConstants.pbkdf2DefaultIterations),
            kdfSalt: kdfSaltB64,
            recoverySalt: recSaltB64,
            vaultAuthSalt: authSaltB64,
            wrappedDekPassphrase: wrappedPass,
            wrappedDekRecovery: wrappedRec,
            vaultAuthHash: authProof.hashHex,
            deviceId: deviceId
        )
        var vault = try await client.createVault(createReq, token: token)
        persistUnlockedKey(ownerId: ownerId, vault: vault, dek: dek)

        if vault.state == "migrating" {
            vault = try await drainAndFinalizeMigration(
                token: token, ownerId: ownerId, vault: vault, dek: dek, onProgress: onProgress
            )
            persistUnlockedKey(ownerId: ownerId, vault: vault, dek: dek)
        }
        return (vault, formattedRecovery)
    }

    public func resumeMigration(
        passphrase: String? = nil,
        recoveryKey: String? = nil,
        onProgress: (@Sendable (E2EEProgress) async -> Void)? = nil
    ) async throws -> VaultRecord {
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "migrating" else {
            throw E2EEVaultOperationError.invalidState("No migration in progress.")
        }
        let dek: Data
        if let existing = keyStore.load(for: ownerId),
           E2EEStateEvaluator.verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: existing) {
            dek = try existing.dekBytes()
        } else {
            dek = try await unwrapDekWithCredential(ownerId: ownerId, vault: vault, passphrase: passphrase, recoveryKey: recoveryKey)
            persistUnlockedKey(ownerId: ownerId, vault: vault, dek: dek)
        }
        let finalized = try await drainAndFinalizeMigration(
            token: token, ownerId: ownerId, vault: vault, dek: dek, onProgress: onProgress
        )
        persistUnlockedKey(ownerId: ownerId, vault: finalized, dek: dek)
        return finalized
    }

    public func abortMigration() async throws {
        let (token, _) = try await requireSession()
        try await client.abortMigration(token: token)
        keyStore.clear()
        pinStore.clear()
    }

    // MARK: Unlock

    public func unlock(passphrase: String? = nil, recoveryKey: String? = nil) async throws -> VaultRecord {
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault else {
            throw E2EEVaultOperationError.invalidState("No encryption vault found for this account.")
        }
        if let pin = pinStore.load(for: ownerId) {
            if pin.vaultUuid != vault.vaultUuid {
                throw E2EEVaultOperationError.invalidState("Vault was reset on another device. Confirm the reset first.")
            }
            if vault.vaultVersion < pin.vaultVersion || vault.keyVersion < pin.keyVersion {
                throw E2EEVaultOperationError.invalidState("Server vault version rolled back.")
            }
        }
        let dek = try await unwrapDekWithCredential(ownerId: ownerId, vault: vault, passphrase: passphrase, recoveryKey: recoveryKey)
        persistUnlockedKey(ownerId: ownerId, vault: vault, dek: dek)
        return vault
    }

    // MARK: Passphrase Change, Unlocked-Device Recovery, Recovery Key Regeneration & MCP Export

    public func changePassphrase(currentPassphrase: String, newPassphrase: String) async throws -> VaultRecord {
        guard newPassphrase.count >= 12 else { throw E2EEVaultOperationError.passphraseTooShort }
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "active" else { throw E2EEVaultOperationError.vaultNotActive }
        let dek = try await unwrapDekWithCredential(ownerId: ownerId, vault: vault, passphrase: currentPassphrase, recoveryKey: nil)
        return try await rewrapPassphrase(token: token, ownerId: ownerId, vault: vault, dek: dek, newPassphrase: newPassphrase)
    }

    /// Unlocked-device passphrase recovery (called ONLY after OS `LAContext` device-owner verification succeeds!).
    public func resetPassphraseFromUnlockedDevice(newPassphrase: String) async throws -> VaultRecord {
        guard newPassphrase.count >= 12 else { throw E2EEVaultOperationError.passphraseTooShort }
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "active" else { throw E2EEVaultOperationError.vaultNotActive }
        guard let stored = keyStore.load(for: ownerId),
              E2EEStateEvaluator.verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: stored) else {
            throw E2EEVaultOperationError.keyUnavailable
        }
        let dek = try stored.dekBytes()
        return try await rewrapPassphrase(token: token, ownerId: ownerId, vault: vault, dek: dek, newPassphrase: newPassphrase)
    }

    public func regenerateRecoveryKey() async throws -> (vault: VaultRecord, recoveryKey: String) {
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "active" else { throw E2EEVaultOperationError.vaultNotActive }
        guard let stored = keyStore.load(for: ownerId),
              E2EEStateEvaluator.verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: stored) else {
            throw E2EEVaultOperationError.keyUnavailable
        }
        let dek = try stored.dekBytes()
        let authSalt = try E2EECrypto.decodeBase64Url(vault.vaultAuthSalt)
        let currentProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion
        )
        let nextProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion + 1
        )
        let (recRaw, formatted) = try E2EECrypto.generateRecoveryKey()
        let newRecSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let newRecSaltB64 = E2EECrypto.encodeBase64Url(newRecSalt)
        let recKek = try E2EECrypto.deriveRecoveryKek(
            recoveryKey: recRaw, recoverySalt: newRecSalt, userId: ownerId, vaultUuid: vault.vaultUuid
        )
        let recAad = E2EECrypto.buildRecoveryWrapAad(
            userId: ownerId, vaultUuid: vault.vaultUuid, keyVersion: vault.keyVersion,
            recoveryVersion: vault.recoveryVersion + 1, recoverySalt: newRecSaltB64
        )
        let wrappedRec = try E2EECrypto.wrapDek(dek: dek, kek: recKek, aad: recAad)
        let patch = VaultPatchRequest(
            expectedVaultVersion: vault.vaultVersion,
            authProof: currentProof.proofBase64Url,
            nextAuthHash: nextProof.hashHex,
            kdf: nil, kdfParams: nil, kdfSalt: nil, wrappedDekPassphrase: nil,
            recoverySalt: newRecSaltB64, wrappedDekRecovery: wrappedRec
        )
        let updated = try await client.patchVault(patch, token: token)
        persistUnlockedKey(ownerId: ownerId, vault: updated, dek: dek)
        return (updated, formatted)
    }

    public func exportMcpKeyJSON() async throws -> String {
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "active" else { throw E2EEVaultOperationError.vaultNotActive }
        guard let stored = keyStore.load(for: ownerId),
              E2EEStateEvaluator.verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: stored) else {
            throw E2EEVaultOperationError.keyUnavailable
        }
        struct McpExport: Encodable {
            let format: String
            let ownerId: String
            let vaultUuid: String
            let keyVersion: Int
            let dekBase64Url: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(McpExport(
            format: "gsd-e2ee-mcp-key-v1",
            ownerId: ownerId,
            vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion,
            dekBase64Url: stored.dekBase64Url
        ))
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Full DEK Rotation (key_version N → N+1 via rotation_staging)

    public func rotateDek(
        newPassphrase: String,
        revokeOtherSessions: Bool = false,
        onProgress: (@Sendable (E2EEProgress) async -> Void)? = nil
    ) async throws -> (vault: VaultRecord, recoveryKey: String) {
        guard newPassphrase.count >= 12 else { throw E2EEVaultOperationError.passphraseTooShort }
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "active" else { throw E2EEVaultOperationError.vaultNotActive }
        guard let stored = keyStore.load(for: ownerId),
              E2EEStateEvaluator.verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: stored) else {
            throw E2EEVaultOperationError.keyUnavailable
        }
        let oldDek = try stored.dekBytes()
        let newDek = try E2EECrypto.randomBytes(E2EEConstants.dekBytes)
        let (newRecRaw, formattedRecovery) = try E2EECrypto.generateRecoveryKey()

        let pendingKeyVer = vault.keyVersion + 1
        let pendingPassVer = vault.passphraseVersion + 1
        let pendingRecVer = vault.recoveryVersion + 1
        let newKdfSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let newRecSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let newAuthSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let newKdfSaltB64 = E2EECrypto.encodeBase64Url(newKdfSalt)
        let newRecSaltB64 = E2EECrypto.encodeBase64Url(newRecSalt)
        let newAuthSaltB64 = E2EECrypto.encodeBase64Url(newAuthSalt)

        let oldAuthSalt = try E2EECrypto.decodeBase64Url(vault.vaultAuthSalt)
        let oldCurProof = E2EECrypto.deriveVaultAuthProof(
            dek: oldDek, vaultAuthSalt: oldAuthSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion
        )
        let oldNextProof = E2EECrypto.deriveVaultAuthProof(
            dek: oldDek, vaultAuthSalt: oldAuthSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion + 1
        )
        let pendingProof = E2EECrypto.deriveVaultAuthProof(
            dek: newDek, vaultAuthSalt: newAuthSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: pendingKeyVer, vaultVersion: vault.vaultVersion + 1
        )
        let postFinalizeProof = E2EECrypto.deriveVaultAuthProof(
            dek: newDek, vaultAuthSalt: newAuthSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: pendingKeyVer, vaultVersion: vault.vaultVersion + 2
        )

        let passKek = try await E2EECrypto.derivePassphraseKekAsync(
            passphrase: newPassphrase, salt: newKdfSalt, iterations: E2EEConstants.pbkdf2DefaultIterations
        )
        let recKek = try E2EECrypto.deriveRecoveryKek(
            recoveryKey: newRecRaw, recoverySalt: newRecSalt, userId: ownerId, vaultUuid: vault.vaultUuid
        )
        let passAad = E2EECrypto.buildPassphraseWrapAad(
            userId: ownerId, vaultUuid: vault.vaultUuid, keyVersion: pendingKeyVer,
            passphraseVersion: pendingPassVer, kdf: "pbkdf2-sha256",
            iterations: E2EEConstants.pbkdf2DefaultIterations, kdfSalt: newKdfSaltB64
        )
        let recAad = E2EECrypto.buildRecoveryWrapAad(
            userId: ownerId, vaultUuid: vault.vaultUuid, keyVersion: pendingKeyVer,
            recoveryVersion: pendingRecVer, recoverySalt: newRecSaltB64
        )
        let startReq = RotationStartRequest(
            expectedVaultVersion: vault.vaultVersion,
            authProof: oldCurProof.proofBase64Url,
            nextAuthHash: oldNextProof.hashHex,
            pendingKeyVersion: pendingKeyVer,
            pendingPassphraseVersion: pendingPassVer,
            pendingRecoveryVersion: pendingRecVer,
            pendingKdf: "pbkdf2-sha256",
            pendingKdfParams: VaultKdfParams(iterations: E2EEConstants.pbkdf2DefaultIterations),
            pendingKdfSalt: newKdfSaltB64,
            pendingRecoverySalt: newRecSaltB64,
            pendingVaultAuthSalt: newAuthSaltB64,
            pendingWrappedDekPassphrase: try E2EECrypto.wrapDek(dek: newDek, kek: passKek, aad: passAad),
            pendingWrappedDekRecovery: try E2EECrypto.wrapDek(dek: newDek, kek: recKek, aad: recAad),
            pendingVaultAuthHash: pendingProof.hashHex,
            deviceId: deviceId
        )

        let started = try await client.startRotation(startReq, token: token)
        var finalVault = started.vault

        if started.state == "rotating" {
            let total = started.remaining
            var completed = 0
            while true {
                let page = try await client.fetchRotationSource(perPage: 50, token: token)
                if page.items.isEmpty { break }
                var batchItems: [RotationBatchItem] = []
                batchItems.reserveCapacity(page.items.count)
                for row in page.items {
                    let metaOld = TaskAadMeta(
                        owner: ownerId, taskId: row.taskId, clientUpdatedAt: row.clientUpdatedAt,
                        encVersion: row.encVersion, keyVersion: row.keyVersion
                    )
                    let plainJson = try E2EECrypto.decryptTaskPayload(dek: oldDek, meta: metaOld, ciphertext: row.ciphertext)
                    let metaNew = TaskAadMeta(
                        owner: ownerId, taskId: row.taskId, clientUpdatedAt: row.clientUpdatedAt,
                        encVersion: E2EEConstants.envelopeVersion, keyVersion: pendingKeyVer
                    )
                    let newCt = try E2EECrypto.encryptTaskPayload(dek: newDek, meta: metaNew, payloadJson: plainJson)
                    batchItems.append(RotationBatchItem(
                        taskId: row.taskId,
                        expectedVersion: row.clientUpdatedAt,
                        keyVersion: pendingKeyVer,
                        ciphertext: newCt
                    ))
                }
                try await client.uploadRotationBatch(RotationBatchRequest(deviceId: deviceId, items: batchItems), token: token)
                completed += batchItems.count
                await onProgress?(E2EEProgress(completed: completed, total: max(total, completed)))
            }
            let finReq = RotationFinalizeRequest(
                expectedVaultVersion: started.vault.vaultVersion,
                pendingAuthProof: pendingProof.proofBase64Url,
                nextNewAuthHash: postFinalizeProof.hashHex
            )
            finalVault = try await client.finalizeRotation(finReq, token: token)
        }

        persistUnlockedKey(ownerId: ownerId, vault: finalVault, dek: newDek)

        if revokeOtherSessions {
            let refreshed = try await client.revokeOtherSessions(token: token)
            onNewSessionToken?(refreshed.token)
        }
        return (finalVault, formattedRecovery)
    }

    public func abortRotation() async throws -> VaultRecord {
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault, vault.state == "rotating" else {
            throw E2EEVaultOperationError.invalidState("No key rotation in progress.")
        }
        guard let stored = keyStore.load(for: ownerId),
              E2EEStateEvaluator.verifyStoredKey(ownerId: ownerId, vault: vault, storedKey: stored) else {
            throw E2EEVaultOperationError.keyUnavailable
        }
        let dek = try stored.dekBytes()
        let authSalt = try E2EECrypto.decodeBase64Url(vault.vaultAuthSalt)
        let curProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion
        )
        let nextProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion + 1
        )
        let aborted = try await client.abortRotation(RotationAbortRequest(
            expectedVaultVersion: vault.vaultVersion,
            authProof: curProof.proofBase64Url,
            nextAuthHash: nextProof.hashHex
        ), token: token)
        persistUnlockedKey(ownerId: ownerId, vault: aborted, dek: dek)
        return aborted
    }

    // MARK: Atomic Vault Reset & Vault-Changed Acknowledgement

    public func resetVault(newPassphrase: String) async throws -> (vault: VaultRecord, recoveryKey: String) {
        guard newPassphrase.count >= 12 else { throw E2EEVaultOperationError.passphraseTooShort }
        let (token, ownerId) = try await requireSession()

        let dek = try E2EECrypto.randomBytes(E2EEConstants.dekBytes)
        let (recRaw, formattedRecovery) = try E2EECrypto.generateRecoveryKey()
        let vaultUuid = UUID().uuidString.lowercased()
        let kdfSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let recSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let authSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let kdfSaltB64 = E2EECrypto.encodeBase64Url(kdfSalt)
        let recSaltB64 = E2EECrypto.encodeBase64Url(recSalt)
        let authSaltB64 = E2EECrypto.encodeBase64Url(authSalt)

        let passKek = try await E2EECrypto.derivePassphraseKekAsync(
            passphrase: newPassphrase, salt: kdfSalt, iterations: E2EEConstants.pbkdf2DefaultIterations
        )
        let recKek = try E2EECrypto.deriveRecoveryKek(
            recoveryKey: recRaw, recoverySalt: recSalt, userId: ownerId, vaultUuid: vaultUuid
        )
        let passAad = E2EECrypto.buildPassphraseWrapAad(
            userId: ownerId, vaultUuid: vaultUuid, keyVersion: 1, passphraseVersion: 1,
            kdf: "pbkdf2-sha256", iterations: E2EEConstants.pbkdf2DefaultIterations, kdfSalt: kdfSaltB64
        )
        let recAad = E2EECrypto.buildRecoveryWrapAad(
            userId: ownerId, vaultUuid: vaultUuid, keyVersion: 1, recoveryVersion: 1, recoverySalt: recSaltB64
        )
        let authProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vaultUuid, keyVersion: 1, vaultVersion: 1
        )
        let req = VaultResetRequest(
            confirm: "RESET_VAULT",
            vault: VaultResetPayload(
                vaultUuid: vaultUuid,
                kdf: "pbkdf2-sha256",
                kdfParams: VaultKdfParams(iterations: E2EEConstants.pbkdf2DefaultIterations),
                kdfSalt: kdfSaltB64,
                recoverySalt: recSaltB64,
                vaultAuthSalt: authSaltB64,
                wrappedDekPassphrase: try E2EECrypto.wrapDek(dek: dek, kek: passKek, aad: passAad),
                wrappedDekRecovery: try E2EECrypto.wrapDek(dek: dek, kek: recKek, aad: recAad),
                vaultAuthHash: authProof.hashHex
            )
        )
        let freshVault = try await client.resetVault(req, token: token)
        persistUnlockedKey(ownerId: ownerId, vault: freshVault, dek: dek)
        return (freshVault, formattedRecovery)
    }

    public func acknowledgeVaultChanged(passphrase: String? = nil, recoveryKey: String? = nil) async throws -> VaultRecord {
        let (token, ownerId) = try await requireSession()
        let status = try await client.fetchVaultStatus(token: token)
        guard let vault = status.vault else {
            throw E2EEVaultOperationError.invalidState("No encryption vault found on server.")
        }
        let dek = try await unwrapDekWithCredential(ownerId: ownerId, vault: vault, passphrase: passphrase, recoveryKey: recoveryKey)
        persistUnlockedKey(ownerId: ownerId, vault: vault, dek: dek)
        return vault
    }

    // MARK: Lifecycle Cleanup

    /// Sign-out clears the unlocked DEK from Keychain while keeping the TOFU pin.
    public func signOutCleanup() {
        keyStore.clear()
    }

    /// Erase All Data clears BOTH the unlocked DEK and the TOFU pin.
    public func eraseLocalCleanup() {
        keyStore.clear()
        pinStore.clear()
    }

    // MARK: Private Helpers

    private func requireSession() async throws -> (token: String, ownerId: String) {
        guard let token = try await tokenProvider(), let ownerId = JWT.userId(token) else {
            throw E2EEVaultOperationError.notSignedIn
        }
        return (token, ownerId)
    }

    private func persistUnlockedKey(ownerId: String, vault: VaultRecord, dek: Data) {
        let key = StoredE2EEKey(
            ownerId: ownerId,
            vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion,
            dekBase64Url: E2EECrypto.encodeBase64Url(dek)
        )
        keyStore.save(key)
        pinStore.save(E2EEPin(
            ownerId: ownerId,
            vaultUuid: vault.vaultUuid,
            vaultVersion: vault.vaultVersion,
            keyVersion: vault.keyVersion
        ))
    }

    private func updatePinIfNewer(ownerId: String, vault: VaultRecord) {
        let existing = pinStore.load(for: ownerId)
        if existing == nil || existing?.vaultVersion != vault.vaultVersion || existing?.keyVersion != vault.keyVersion {
            pinStore.save(E2EEPin(
                ownerId: ownerId,
                vaultUuid: vault.vaultUuid,
                vaultVersion: vault.vaultVersion,
                keyVersion: vault.keyVersion
            ))
        }
    }

    private func unwrapDekWithCredential(
        ownerId: String, vault: VaultRecord, passphrase: String?, recoveryKey: String?
    ) async throws -> Data {
        try E2EECrypto.validateKdfParams(kdf: vault.kdf, iterations: vault.kdfParams.iterations)
        let dek: Data
        if let passphrase, !passphrase.isEmpty {
            let salt = try E2EECrypto.decodeBase64Url(vault.kdfSalt)
            let kek = try await E2EECrypto.derivePassphraseKekAsync(
                passphrase: passphrase, salt: salt, iterations: vault.kdfParams.iterations
            )
            let aad = E2EECrypto.buildPassphraseWrapAad(
                userId: ownerId, vaultUuid: vault.vaultUuid, keyVersion: vault.keyVersion,
                passphraseVersion: vault.passphraseVersion, kdf: vault.kdf,
                iterations: vault.kdfParams.iterations, kdfSalt: vault.kdfSalt
            )
            dek = try E2EECrypto.unwrapDek(wrapped: vault.wrappedDekPassphrase, kek: kek, aad: aad)
        } else if let recoveryKey, !recoveryKey.isEmpty {
            let rawRec = try E2EECrypto.parseRecoveryKey(recoveryKey)
            let recSalt = try E2EECrypto.decodeBase64Url(vault.recoverySalt)
            let kek = try E2EECrypto.deriveRecoveryKek(
                recoveryKey: rawRec, recoverySalt: recSalt, userId: ownerId, vaultUuid: vault.vaultUuid
            )
            let aad = E2EECrypto.buildRecoveryWrapAad(
                userId: ownerId, vaultUuid: vault.vaultUuid, keyVersion: vault.keyVersion,
                recoveryVersion: vault.recoveryVersion, recoverySalt: vault.recoverySalt
            )
            dek = try E2EECrypto.unwrapDek(wrapped: vault.wrappedDekRecovery, kek: kek, aad: aad)
        } else {
            throw E2EEError.decryptFailed("Enter your encryption passphrase or Recovery Key.")
        }
        let authSalt = try E2EECrypto.decodeBase64Url(vault.vaultAuthSalt)
        let proof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion
        )
        guard E2EECrypto.constantTimeEqual(Data(proof.hashHex.utf8), Data(vault.vaultAuthHash.utf8)) else {
            throw E2EEError.keyMismatch
        }
        return dek
    }

    private func rewrapPassphrase(
        token: String, ownerId: String, vault: VaultRecord, dek: Data, newPassphrase: String
    ) async throws -> VaultRecord {
        let authSalt = try E2EECrypto.decodeBase64Url(vault.vaultAuthSalt)
        let curProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion
        )
        let nextProof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId, vaultUuid: vault.vaultUuid,
            keyVersion: vault.keyVersion, vaultVersion: vault.vaultVersion + 1
        )
        let newSalt = try E2EECrypto.randomBytes(E2EEConstants.saltBytes)
        let newSaltB64 = E2EECrypto.encodeBase64Url(newSalt)
        let newKek = try await E2EECrypto.derivePassphraseKekAsync(
            passphrase: newPassphrase, salt: newSalt, iterations: E2EEConstants.pbkdf2DefaultIterations
        )
        let aad = E2EECrypto.buildPassphraseWrapAad(
            userId: ownerId, vaultUuid: vault.vaultUuid, keyVersion: vault.keyVersion,
            passphraseVersion: vault.passphraseVersion + 1, kdf: "pbkdf2-sha256",
            iterations: E2EEConstants.pbkdf2DefaultIterations, kdfSalt: newSaltB64
        )
        let wrapped = try E2EECrypto.wrapDek(dek: dek, kek: newKek, aad: aad)
        let patch = VaultPatchRequest(
            expectedVaultVersion: vault.vaultVersion,
            authProof: curProof.proofBase64Url,
            nextAuthHash: nextProof.hashHex,
            kdf: "pbkdf2-sha256",
            kdfParams: VaultKdfParams(iterations: E2EEConstants.pbkdf2DefaultIterations),
            kdfSalt: newSaltB64,
            wrappedDekPassphrase: wrapped,
            recoverySalt: nil,
            wrappedDekRecovery: nil
        )
        let updated = try await client.patchVault(patch, token: token)
        persistUnlockedKey(ownerId: ownerId, vault: updated, dek: dek)
        return updated
    }

    private func drainAndFinalizeMigration(
        token: String,
        ownerId: String,
        vault: VaultRecord,
        dek: Data,
        onProgress: (@Sendable (E2EEProgress) async -> Void)?
    ) async throws -> VaultRecord {
        var page = 1
        var total = 0
        var completed = 0
        while true {
            let src = try await client.fetchMigrationSource(page: page, perPage: 50, token: token)
            total = src.totalItems
            if !src.items.isEmpty {
                var batch: [MigrateBatchItem] = []
                batch.reserveCapacity(src.items.count)
                for var rec in src.items {
                    if rec.owner.isEmpty { rec.owner = ownerId }
                    if rec.clientUpdatedAt.isEmpty {
                        rec.clientUpdatedAt = rec.updated.isEmpty ? WireDate.format(Date()) : rec.updated
                    }
                    let enc = try E2EEWireMapper.encrypt(rec, dek: dek, keyVersion: vault.keyVersion)
                    batch.append(MigrateBatchItem(
                        taskId: enc.taskId,
                        clientUpdatedAt: enc.clientUpdatedAt,
                        deviceId: enc.deviceId.isEmpty ? deviceId : enc.deviceId,
                        encVersion: enc.encVersion,
                        keyVersion: enc.keyVersion,
                        ciphertext: enc.ciphertext
                    ))
                }
                try await client.uploadMigrationBatch(MigrateBatchRequest(deviceId: deviceId, items: batch), token: token)
                completed += batch.count
                await onProgress?(E2EEProgress(completed: completed, total: max(total, completed)))
            }
            if page >= src.totalPages || src.items.isEmpty { break }
            page += 1
        }
        let fin = try await client.finalizeMigration(token: token)
        if let updatedVault = fin.vault { return updatedVault }
        let refreshed = try await client.fetchVaultStatus(token: token)
        guard let active = refreshed.vault else {
            throw E2EEVaultOperationError.invalidState("Migration finalized but vault could not be reloaded.")
        }
        return active
    }
}
