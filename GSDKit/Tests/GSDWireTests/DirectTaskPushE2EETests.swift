import Foundation
import Testing
import GSDModel
@testable import GSDWire

struct DirectTaskPushE2EETests {
    final class E2EERecordingExecutor: RequestExecuting, @unchecked Sendable {
        var vaultStatusJson = #"{"hasVault":false,"enrollEnabled":false,"accountMode":"legacy_opt_in","vault":null}"#
        private(set) var requests: [URLRequest] = []

        func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let path = request.url?.path ?? ""
            if path == "/api/gsd/e2ee/vault" {
                return (Data(vaultStatusJson.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/collections/encrypted_tasks/records" {
                let resp = #"{"id":"enc_new","owner":"user-1","task_id":"t-e2ee","client_updated_at":"2026-12-31T12:00:00.000Z","device_id":"dev-A","enc_version":1,"key_version":1,"ciphertext":"x"}"#
                return (Data(resp.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let resp = #"{"id":"plain_new","task_id":"t-e2ee","title":"Secret","urgent":false,"important":false}"#
            return (Data(resp.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func jwt(id: String = "user-1", exp: Int = 9_999_999_999) -> String {
        let h = E2EECrypto.encodeBase64Url(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8))
        let p = E2EECrypto.encodeBase64Url(Data("{\"id\":\"\(id)\",\"exp\":\(exp)}".utf8))
        return "\(h).\(p).sig"
    }

    private let now = Date(timeIntervalSince1970: 1_798_718_400)
    private var task: Task {
        Task(id: "t-e2ee", title: "Top Secret Share", description: "https://private.example",
             urgent: true, important: true, createdAt: now, updatedAt: now, tags: ["private"])
    }

    private func activeVaultJson(dek: Data, vaultUuid: String = "v-1", state: String = "active", keyVersion: Int = 1) throws -> String {
        let salt = try E2EECrypto.randomBytes(32)
        let proof = E2EECrypto.deriveVaultAuthProof(
            dek: dek, vaultAuthSalt: salt, userId: "user-1", vaultUuid: vaultUuid, keyVersion: keyVersion, vaultVersion: 1
        )
        let b64 = E2EECrypto.encodeBase64Url(salt)
        let wrap = E2EECrypto.encodeBase64Url(Data(repeating: 0x11, count: 60))
        return """
        {"hasVault":true,"enrollEnabled":true,"accountMode":"e2ee","vault":{
          "id":"vault_1","user":"user-1","vault_uuid":"\(vaultUuid)","state":"\(state)",
          "vault_version":1,"key_version":\(keyVersion),"passphrase_version":1,"recovery_version":1,
          "kdf":"pbkdf2-sha256","kdf_params":{"iterations":600000},
          "kdf_salt":"\(b64)","recovery_salt":"\(b64)","vault_auth_salt":"\(b64)",
          "wrapped_dek_passphrase":"\(wrap)","wrapped_dek_recovery":"\(wrap)",
          "vault_auth_hash":"\(proof.hashHex)"
        }}
        """
    }

    @Test func encryptsAndPushesToEncryptedTasksWhenVaultIsActiveAndUnlocked() async throws {
        let dek = try E2EECrypto.randomBytes(32)
        let exec = E2EERecordingExecutor()
        exec.vaultStatusJson = try activeVaultJson(dek: dek)
        let keyStore = InMemoryE2EEKeyStore(StoredE2EEKey(
            ownerId: "user-1", vaultUuid: "v-1", keyVersion: 1, dekBase64Url: E2EECrypto.encodeBase64Url(dek)
        ))
        let push = DirectTaskPush(
            client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: exec),
            token: { jwt() }, deviceID: { "dev-A" }, defaultReminder: { 15 }, now: { now },
            e2eeKeyStore: keyStore, checkVaultBeforePush: true
        )
        let outcome = await push.attempt(task)
        #expect(outcome == .pushed(recordID: "enc_new"))
        #expect(exec.requests.count == 2)
        let post = try #require(exec.requests.last)
        #expect(post.url?.path == "/api/collections/encrypted_tasks/records")
        let body = try #require(post.httpBody)
        let rawStr = String(decoding: body, as: UTF8.self)
        #expect(!rawStr.contains("Top Secret Share"))
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let wireRec = EncryptedTaskRecord(
            id: "enc_new", owner: "user-1", taskId: "t-e2ee",
            clientUpdatedAt: try #require(json["client_updated_at"] as? String),
            deviceId: "dev-A", encVersion: 1, keyVersion: 1,
            ciphertext: try #require(json["ciphertext"] as? String)
        )
        let decrypted = try E2EEWireMapper.decrypt(wireRec, dek: dek)
        #expect(decrypted.title == "Top Secret Share")
    }

    @Test func skipsWithE2EELockedWhenVaultLockedOrKeyVersionMismatched() async throws {
        let dek = try E2EECrypto.randomBytes(32)
        let exec = E2EERecordingExecutor()
        exec.vaultStatusJson = try activeVaultJson(dek: dek, keyVersion: 2)
        let staleStore = InMemoryE2EEKeyStore(StoredE2EEKey(
            ownerId: "user-1", vaultUuid: "v-1", keyVersion: 1, dekBase64Url: E2EECrypto.encodeBase64Url(dek)
        ))
        let push = DirectTaskPush(
            client: PocketBaseClient(baseURL: "https://api.vinny.io", executor: exec),
            token: { jwt() }, deviceID: { "dev-A" }, defaultReminder: { 15 }, now: { now },
            e2eeKeyStore: staleStore, checkVaultBeforePush: true
        )
        let outcome = await push.attempt(task)
        #expect(outcome == .skipped(.e2eeLocked))
        #expect(exec.requests.count == 1) // vault GET only; zero plaintext leak!
    }
}
