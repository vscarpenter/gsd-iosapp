import Foundation
import Testing
import GSDModel
import GSDStore
@testable import GSDWire
@testable import GSDSync

struct E2EESyncTests {
    private static let ownerId = "user_e2ee_ios"
    private static let now = Date(timeIntervalSince1970: 1_798_718_400) // 2026-12-31T12:00:00Z

    private static func jwt(id: String = ownerId) -> String {
        let h = E2EECrypto.encodeBase64Url(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8))
        let p = E2EECrypto.encodeBase64Url(Data("{\"id\":\"\(id)\",\"exp\":9999999999}".utf8))
        return "\(h).\(p).sig"
    }

    private static func makeVault(
        dek: Data, vaultUuid: String = "uuid-ios-1", state: String = "active",
        vaultVersion: Int = 1, keyVersion: Int = 1
    ) throws -> VaultRecord {
        let kdfSalt = try E2EECrypto.randomBytes(32)
        let recSalt = try E2EECrypto.randomBytes(32)
        let authSalt = try E2EECrypto.randomBytes(32)
        let proof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: authSalt, userId: ownerId,
            vaultUuid: vaultUuid, keyVersion: keyVersion, vaultVersion: vaultVersion
        )
        let wrap = E2EECrypto.encodeBase64Url(Data(repeating: 0x33, count: 60))
        return VaultRecord(
            id: "v_rec_1", user: ownerId, vaultUuid: vaultUuid, state: state,
            vaultVersion: vaultVersion, keyVersion: keyVersion, passphraseVersion: 1, recoveryVersion: 1,
            kdf: "pbkdf2-sha256", kdfParams: VaultKdfParams(iterations: 600_000),
            kdfSalt: E2EECrypto.encodeBase64Url(kdfSalt),
            recoverySalt: E2EECrypto.encodeBase64Url(recSalt),
            vaultAuthSalt: E2EECrypto.encodeBase64Url(authSalt),
            wrappedDekPassphrase: wrap, wrappedDekRecovery: wrap,
            vaultAuthHash: proof.hashHex,
            pendingKeyVersion: nil, pendingPassphraseVersion: nil, pendingRecoveryVersion: nil,
            pendingKdf: nil, pendingKdfParams: nil, pendingKdfSalt: nil, pendingRecoverySalt: nil,
            pendingVaultAuthSalt: nil, pendingWrappedDekPassphrase: nil, pendingWrappedDekRecovery: nil,
            pendingVaultAuthHash: nil
        )
    }

    @Test func evaluatorCoversAllTenVaultStatesAndTofuInvariants() throws {
        let dek = try E2EECrypto.randomBytes(32)
        let v1 = try Self.makeVault(dek: dek, vaultUuid: "u1", state: "active", vaultVersion: 2, keyVersion: 1)
        let validKey = StoredE2EEKey(ownerId: Self.ownerId, vaultUuid: "u1", keyVersion: 1, dekBase64Url: E2EECrypto.encodeBase64Url(dek))
        let pinV2 = E2EEPin(ownerId: Self.ownerId, vaultUuid: "u1", vaultVersion: 2, keyVersion: 1)

        // 1. plaintext
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: false, enrollEnabled: true, accountMode: "legacy_opt_in", vault: nil),
            pin: nil, storedKey: nil
        ) == .plaintext(enrollEnabled: true))

        // 2. newE2EEDefault
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: false, enrollEnabled: true, accountMode: "new_e2ee_default", vault: nil),
            pin: nil, storedKey: nil
        ) == .newE2EEDefault)

        // 3. e2eeRequired
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: false, enrollEnabled: true, accountMode: "e2ee_required", vault: nil),
            pin: nil, storedKey: nil
        ) == .e2eeRequired)

        // 4. vaultMissing (had pin, server reports no vault)
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: false, enrollEnabled: true, accountMode: "legacy_opt_in", vault: nil),
            pin: pinV2, storedKey: validKey
        ) == .vaultMissing(pin: pinV2))

        // 5. vaultChanged (different vault_uuid)
        let vOther = try Self.makeVault(dek: dek, vaultUuid: "u2", state: "active", vaultVersion: 1, keyVersion: 1)
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: true, enrollEnabled: true, accountMode: "e2ee", vault: vOther),
            pin: pinV2, storedKey: validKey
        ) == .vaultChanged(pin: pinV2, vault: vOther))

        // 6. vaultRollback (vaultVersion regressed 2 -> 1)
        let vOld = try Self.makeVault(dek: dek, vaultUuid: "u1", state: "active", vaultVersion: 1, keyVersion: 1)
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: true, enrollEnabled: true, accountMode: "e2ee", vault: vOld),
            pin: pinV2, storedKey: validKey
        ) == .vaultRollback(pin: pinV2, vault: vOld))

        // 7. active
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: true, enrollEnabled: true, accountMode: "e2ee", vault: v1),
            pin: pinV2, storedKey: validKey
        ) == .active(vault: v1))

        // 8. locked (no stored key)
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: true, enrollEnabled: true, accountMode: "e2ee", vault: v1),
            pin: pinV2, storedKey: nil
        ) == .locked(vault: v1))

        // 9. migrating
        let vMig = try Self.makeVault(dek: dek, vaultUuid: "u1", state: "migrating", vaultVersion: 2, keyVersion: 1)
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: true, enrollEnabled: true, accountMode: "e2ee", vault: vMig),
            pin: pinV2, storedKey: validKey
        ) == .migrating(vault: vMig, hasKey: true))

        // 10. rotating
        let vRot = try Self.makeVault(dek: dek, vaultUuid: "u1", state: "rotating", vaultVersion: 2, keyVersion: 1)
        #expect(E2EEStateEvaluator.evaluate(
            ownerId: Self.ownerId,
            status: VaultStatusResponse(hasVault: true, enrollEnabled: true, accountMode: "e2ee", vault: vRot),
            pin: pinV2, storedKey: validKey
        ) == .rotating(vault: vRot, hasKey: true))
    }

    final class FakeE2EEServer: RequestExecuting, @unchecked Sendable {
        var vault: VaultRecord?
        var records: [String: EncryptedTaskRecord] = [:]
        var lastPatchedBody: Data?
        var force401 = false
        var erasedEncrypted = false

        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            if force401 {
                return (Data(#"{"message":"Unauthorized"}"#.utf8), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/collections/users/auth-refresh" {
                let body = #"{"token":"t","record":{"id":"\#(E2EESyncTests.ownerId)","email":"u@example.test"}}"#
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/gsd/e2ee/vault" && method == "GET" {
                struct Resp: Encodable { let hasVault: Bool; let enrollEnabled: Bool; let accountMode: String; let vault: VaultRecord? }
                let data = try JSONEncoder().encode(Resp(hasVault: vault != nil, enrollEnabled: true, accountMode: vault != nil ? "e2ee" : "legacy_opt_in", vault: vault))
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/collections/encrypted_tasks/records" && method == "GET" {
                struct Page: Encodable { let page: Int; let perPage: Int; let totalItems: Int; let totalPages: Int; let items: [EncryptedTaskRecord] }
                let items = Array(records.values)
                let data = try JSONEncoder().encode(Page(page: 1, perPage: 200, totalItems: items.count, totalPages: 1, items: items))
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/collections/encrypted_tasks/records" && method == "POST" {
                let obj = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                let id = "enc_\(UUID().uuidString.prefix(8))"
                let rec = EncryptedTaskRecord(
                    id: id, owner: obj["owner"] as! String, taskId: obj["task_id"] as! String,
                    clientUpdatedAt: obj["client_updated_at"] as! String,
                    deviceId: obj["device_id"] as! String, encVersion: 1,
                    keyVersion: obj["key_version"] as! Int, ciphertext: obj["ciphertext"] as! String,
                    created: "2026-12-31 12:00:00.000Z", updated: "2026-12-31 12:00:00.000Z"
                )
                records[id] = rec
                return (try JSONEncoder().encode(rec), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path.hasPrefix("/api/gsd/encrypted-tasks/") && method == "PATCH" {
                lastPatchedBody = request.httpBody
                let id = String(path.split(separator: "/").last!)
                guard var existing = records[id] else {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                }
                let env = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                let expected = env["expected_version"] as! String
                guard existing.clientUpdatedAt == expected else {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 412, httpVersion: nil, headerFields: nil)!)
                }
                let patch = env["data"] as! [String: Any]
                existing = EncryptedTaskRecord(
                    id: existing.id, owner: existing.owner, taskId: existing.taskId,
                    clientUpdatedAt: patch["client_updated_at"] as! String,
                    deviceId: patch["device_id"] as! String, encVersion: 1,
                    keyVersion: patch["key_version"] as! Int, ciphertext: patch["ciphertext"] as! String,
                    created: existing.created, updated: "2026-12-31 12:05:00.000Z"
                )
                records[id] = existing
                return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/gsd/encrypted-tasks" && method == "DELETE" {
                erasedEncrypted = true
                records.removeAll()
                return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test func syncEngineRunsEncryptedPushPullPreEncryptCasBumpFailClosedDecryptAndPausedGuards() async throws {
        let dek = try E2EECrypto.randomBytes(32)
        let vault = try Self.makeVault(dek: dek)
        let server = FakeE2EEServer()
        server.vault = vault

        let db = try AppDatabase.inMemory()
        let taskRepo = GRDBTaskRepository(db, now: { Self.now })
        let queueRepo = GRDBSyncQueueRepository(db)
        let suiteName = "e2ee-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cursor = SyncCursor(defaults: defaults)
        let pinStore = E2EEPinStore(defaults: defaults)
        let keyStore = InMemoryE2EEKeyStore()

        let engine = SyncEngine(
            client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: server),
            tasks: taskRepo, queue: queueRepo, cursor: cursor, deviceId: "ios-dev",
            tokenProvider: { Self.jwt() }, rawToken: { Self.jwt() }, now: { Self.now },
            throttleMs: 0, e2eeKeyStore: keyStore, e2eePinStore: pinStore
        )

        // 1. Locked vault -> sync pauses cleanly, erase refuses!
        let lockedRes = await engine.sync(trigger: .manual)
        #expect(lockedRes.e2eePaused == .locked(vault: vault))
        let lockedErase = await engine.eraseAllRemote()
        #expect(lockedErase.error != nil)
        #expect(!server.erasedEncrypted)

        // 2. Unlock vault -> local task seeds & pushes as ciphertext!
        keyStore.save(StoredE2EEKey(ownerId: Self.ownerId, vaultUuid: vault.vaultUuid, keyVersion: 1, dekBase64Url: E2EECrypto.encodeBase64Url(dek)))
        let localTask = Task(id: "task-ios-1", title: "Confidential iOS Task", description: "Secret notes",
                             urgent: true, important: true, createdAt: Self.now, updatedAt: Self.now)
        try await taskRepo.upsert(localTask)

        let firstSync = await engine.sync(trigger: .manual)
        #expect(firstSync.error == nil)
        #expect(firstSync.e2eePaused == nil)
        #expect(firstSync.pushed == 1)
        #expect(server.records.count == 1)
        let storedRec = try #require(server.records.values.first)
        #expect(!storedRec.ciphertext.contains("Confidential"))
        #expect(try E2EEWireMapper.decrypt(storedRec, dek: dek).title == "Confidential iOS Task")

        // 3. Same-millisecond update -> +1ms CAS bump computed BEFORE encrypting so AAD matches wire!
        let sameMsUpdate = Task(id: "task-ios-1", title: "Bumped Same MS", description: "Updated",
                                urgent: true, important: true, createdAt: Self.now, updatedAt: Self.now)
        try await taskRepo.upsert(sameMsUpdate)
        try await queueRepo.enqueue(SyncQueueItem(
            id: "q-bump", taskId: "task-ios-1", operation: .update,
            timestamp: Int(Self.now.timeIntervalSince1970 * 1000), payload: sameMsUpdate
        ))
        let pushRes = await engine.pushNow()
        #expect(pushRes.error == nil)
        #expect(pushRes.pushed == 1)
        let afterBump = try #require(server.records.values.first)
        #expect(afterBump.clientUpdatedAt == "2026-12-31T12:00:00.001Z")
        #expect(try E2EEWireMapper.decrypt(afterBump, dek: dek).title == "Bumped Same MS")

        // 4. Corrupted remote ciphertext -> pull fails closed and NEVER advances cursor!
        let badRec = EncryptedTaskRecord(
            id: afterBump.id, owner: afterBump.owner, taskId: afterBump.taskId,
            clientUpdatedAt: afterBump.clientUpdatedAt, deviceId: "other-dev",
            encVersion: 1, keyVersion: 1,
            ciphertext: String(afterBump.ciphertext.dropLast(4)) + "AAAA",
            created: afterBump.created, updated: "2026-12-31 12:10:00.000Z"
        )
        server.records[afterBump.id] = badRec
        let cursorBeforeCorrupt = cursor.loadEncrypted()
        let corruptRes = await engine.sync(trigger: .manual)
        #expect(corruptRes.error != nil)
        #expect(cursor.loadEncrypted() == cursorBeforeCorrupt)

        // Restore valid record -> eraseAllRemote uses atomic DELETE /api/gsd/encrypted-tasks!
        server.records[afterBump.id] = afterBump
        let eraseRes = await engine.eraseAllRemote()
        #expect(eraseRes.error == nil)
        #expect(server.erasedEncrypted)
        #expect(server.records.isEmpty)

        // 5. 401 session refusal wipes DEK from keyStore while preserving TOFU pin!
        server.force401 = true
        _ = await engine.sync(trigger: .manual)
        #expect(keyStore.load(for: Self.ownerId) == nil)
        #expect(pinStore.load(for: Self.ownerId)?.vaultUuid == vault.vaultUuid)
    }
}
