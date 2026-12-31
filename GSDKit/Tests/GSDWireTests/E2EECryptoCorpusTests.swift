import Foundation
import Testing
@testable import GSDWire

/// Pins Apple CryptoKit + CommonCrypto `GSD-E2EE-v1` byte-for-byte against the canonical
/// cross-platform corpus (`tests/fixtures/cross-platform/e2ee-crypto-corpus.json`).
struct E2EECryptoCorpusTests {
    private static func loadCorpus() throws -> [String: Any] {
        let url = try #require(
            Bundle.module.url(forResource: "e2ee-crypto-corpus", withExtension: "json", subdirectory: "Fixtures")
        )
        let data = try Data(contentsOf: url)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func encodeLPMatchesVectorByteForByte() throws {
        let corpus = try Self.loadCorpus()
        let vec = try #require(corpus["encodeLPVector"] as? [String: Any])
        let fields = try #require(vec["fields"] as? [String])
        let expected = try #require(vec["expectedBase64Url"] as? String)
        #expect(E2EECrypto.encodeBase64Url(E2EECrypto.encodeLP(fields)) == expected)
    }

    @Test func bucketedPaddingMatchesVectorsAndRejectsTampering() throws {
        let corpus = try Self.loadCorpus()
        let vectors = try #require(corpus["paddingVectors"] as? [[String: Any]])
        for vec in vectors {
            let plain: Data
            if let utf8 = vec["plaintextUtf8"] as? String {
                plain = Data(utf8.utf8)
            } else {
                let len = try #require(vec["plaintextBytesLength"] as? Int)
                plain = Data(repeating: 0x61, count: len)
            }
            let expectedBucket = try #require(vec["expectedBucketBytes"] as? Int)
            let padded = try E2EECrypto.padPlaintext(plain)
            #expect(padded.count == expectedBucket)
            if let expectedB64 = vec["expectedPaddedBase64Url"] as? String {
                #expect(E2EECrypto.encodeBase64Url(padded) == expectedB64)
            }
            #expect(try E2EECrypto.unpadPlaintext(padded) == plain)

            if padded.count > 4 + plain.count {
                var tampered = padded
                tampered[tampered.count - 1] = 1
                #expect(throws: E2EEError.self) {
                    _ = try E2EECrypto.unpadPlaintext(tampered)
                }
            }
        }
    }

    @Test func recoveryKeyMatchesFormattingAliasesAndRejectsInvalidCases() throws {
        let corpus = try Self.loadCorpus()
        let vec = try #require(corpus["recoveryKeyVector"] as? [String: Any])
        let raw = try E2EECrypto.decodeBase64Url(try #require(vec["rawKeyBase64Url"] as? String))
        let formatted = try #require(vec["formatted"] as? String)
        let aliases = try #require(vec["normalizedAliases"] as? [String])
        let invalidCases = try #require(vec["invalidCases"] as? [String])

        #expect(try E2EECrypto.formatRecoveryKey(raw) == formatted)
        #expect(try E2EECrypto.parseRecoveryKey(formatted) == raw)
        for alias in aliases {
            #expect(try E2EECrypto.parseRecoveryKey(alias) == raw)
        }
        for invalid in invalidCases {
            #expect(throws: E2EEError.self) {
                _ = try E2EECrypto.parseRecoveryKey(invalid)
            }
        }
    }

    @Test func vaultKdfsAadsWrappingAndAuthProofsMatchCorpus() async throws {
        let corpus = try Self.loadCorpus()
        let v = try #require(corpus["vaultVector"] as? [String: Any])
        let recVec = try #require(corpus["recoveryKeyVector"] as? [String: Any])

        let userId = try #require(v["userId"] as? String)
        let vaultUuid = try #require(v["vaultUuid"] as? String)
        let dek1 = try E2EECrypto.decodeBase64Url(try #require(v["dek1Base64Url"] as? String))
        let dek2 = try E2EECrypto.decodeBase64Url(try #require(v["dek2Base64Url"] as? String))
        let passNfc = try #require(v["passphraseNfc"] as? String)
        let passNfd = try #require(v["passphraseNfd"] as? String)
        let iterations = try #require(v["iterations"] as? Int)
        let kdfSaltStr = try #require(v["kdfSaltBase64Url"] as? String)
        let recSaltStr = try #require(v["recoverySaltBase64Url"] as? String)
        let kdfSalt = try E2EECrypto.decodeBase64Url(kdfSaltStr)
        let recSalt = try E2EECrypto.decodeBase64Url(recSaltStr)
        let authSalt1 = try E2EECrypto.decodeBase64Url(try #require(v["vaultAuthSalt1Base64Url"] as? String))
        let authSalt2 = try E2EECrypto.decodeBase64Url(try #require(v["vaultAuthSalt2Base64Url"] as? String))
        let rawRec = try E2EECrypto.decodeBase64Url(try #require(recVec["rawKeyBase64Url"] as? String))

        let passKekNfc = try await E2EECrypto.derivePassphraseKekAsync(passphrase: passNfc, salt: kdfSalt, iterations: iterations)
        let passKekNfd = try E2EECrypto.derivePassphraseKek(passphrase: passNfd, salt: kdfSalt, iterations: iterations)
        #expect(E2EECrypto.encodeBase64Url(passKekNfc) == (v["expectedPassphraseKekBase64Url"] as? String))
        #expect(passKekNfd == passKekNfc)

        let recKek = try E2EECrypto.deriveRecoveryKek(recoveryKey: rawRec, recoverySalt: recSalt, userId: userId, vaultUuid: vaultUuid)
        #expect(E2EECrypto.encodeBase64Url(recKek) == (v["expectedRecoveryKekBase64Url"] as? String))

        let passAad = E2EECrypto.buildPassphraseWrapAad(
            userId: userId, vaultUuid: vaultUuid, keyVersion: 1, passphraseVersion: 1,
            kdf: "pbkdf2-sha256", iterations: iterations, kdfSalt: kdfSaltStr
        )
        #expect(E2EECrypto.encodeBase64Url(passAad) == (v["expectedPassphraseWrapAadBase64Url"] as? String))

        let recAad = E2EECrypto.buildRecoveryWrapAad(
            userId: userId, vaultUuid: vaultUuid, keyVersion: 1, recoveryVersion: 1, recoverySalt: recSaltStr
        )
        #expect(E2EECrypto.encodeBase64Url(recAad) == (v["expectedRecoveryWrapAadBase64Url"] as? String))

        let wrappedPass = try E2EECrypto.wrapDek(
            dek: dek1, kek: passKekNfc, aad: passAad,
            iv: try E2EECrypto.decodeBase64Url(try #require(v["wrapIvPassphraseBase64Url"] as? String))
        )
        #expect(wrappedPass == (v["expectedWrappedDekPassphrase"] as? String))
        #expect(try E2EECrypto.unwrapDek(wrapped: wrappedPass, kek: passKekNfc, aad: passAad) == dek1)

        let wrappedRec = try E2EECrypto.wrapDek(
            dek: dek1, kek: recKek, aad: recAad,
            iv: try E2EECrypto.decodeBase64Url(try #require(v["wrapIvRecoveryBase64Url"] as? String))
        )
        #expect(wrappedRec == (v["expectedWrappedDekRecovery"] as? String))
        #expect(try E2EECrypto.unwrapDek(wrapped: wrappedRec, kek: recKek, aad: recAad) == dek1)

        let proofs = try #require(v["vaultAuthProofs"] as? [String: [String: String]])
        let p11 = E2EECrypto.deriveVaultAuthProof(dek: dek1, vaultAuthSalt: authSalt1, userId: userId, vaultUuid: vaultUuid, keyVersion: 1, vaultVersion: 1)
        #expect(p11.proofBase64Url == proofs["kv1_vv1"]?["proofBase64Url"])
        #expect(p11.hashHex == proofs["kv1_vv1"]?["hashHex"])

        let p12 = E2EECrypto.deriveVaultAuthProof(dek: dek1, vaultAuthSalt: authSalt1, userId: userId, vaultUuid: vaultUuid, keyVersion: 1, vaultVersion: 2)
        #expect(p12.proofBase64Url == proofs["kv1_vv2"]?["proofBase64Url"])
        #expect(p12.hashHex == proofs["kv1_vv2"]?["hashHex"])

        let p22 = E2EECrypto.deriveVaultAuthProof(dek: dek2, vaultAuthSalt: authSalt2, userId: userId, vaultUuid: vaultUuid, keyVersion: 2, vaultVersion: 2)
        #expect(p22.proofBase64Url == proofs["kv2_vv2_pending_or_fastpath"]?["proofBase64Url"])
        #expect(p22.hashHex == proofs["kv2_vv2_pending_or_fastpath"]?["hashHex"])

        let p23 = E2EECrypto.deriveVaultAuthProof(dek: dek2, vaultAuthSalt: authSalt2, userId: userId, vaultUuid: vaultUuid, keyVersion: 2, vaultVersion: 3)
        #expect(p23.proofBase64Url == proofs["kv2_vv3_post_finalize"]?["proofBase64Url"])
        #expect(p23.hashHex == proofs["kv2_vv3_post_finalize"]?["hashHex"])
    }

    @Test func taskVectorsDecryptAndFailClosedOnTamperedAad() throws {
        let corpus = try Self.loadCorpus()
        let v = try #require(corpus["vaultVector"] as? [String: Any])
        let dek1 = try E2EECrypto.decodeBase64Url(try #require(v["dek1Base64Url"] as? String))
        let dek2 = try E2EECrypto.decodeBase64Url(try #require(v["dek2Base64Url"] as? String))
        let taskVectors = try #require(corpus["taskVectors"] as? [[String: Any]])

        for vec in taskVectors {
            let dekRef = try #require(vec["dekRef"] as? String)
            let dek = dekRef == "dek1" ? dek1 : dek2
            let metaDict = try #require(vec["meta"] as? [String: Any])
            let meta = TaskAadMeta(
                owner: try #require(metaDict["owner"] as? String),
                taskId: try #require(metaDict["taskId"] as? String),
                clientUpdatedAt: try #require(metaDict["clientUpdatedAt"] as? String),
                encVersion: try #require(metaDict["encVersion"] as? Int),
                keyVersion: try #require(metaDict["keyVersion"] as? Int)
            )
            #expect(E2EECrypto.encodeBase64Url(E2EECrypto.buildTaskAad(meta)) == (vec["expectedAadBase64Url"] as? String))

            let expectedCt = try #require(vec["expectedCiphertext"] as? String)
            let plainData = try E2EECrypto.decryptTaskPayload(dek: dek, meta: meta, ciphertext: expectedCt)
            let parsed = try #require(try JSONSerialization.jsonObject(with: plainData) as? [String: Any])
            let expectedPayload = try #require(vec["payload"] as? [String: Any])
            #expect(parsed["title"] as? String == expectedPayload["title"] as? String)
            #expect(parsed["description"] as? String == expectedPayload["description"] as? String)
            #expect(parsed["v"] as? Int == 1)

            // Re-encrypting the exact decrypted UTF-8 JSON bytes with vector salt & IV must reproduce expectedCiphertext byte-for-byte!
            let reenc = try E2EECrypto.encryptTaskPayload(
                dek: dek,
                meta: meta,
                payloadJson: plainData,
                recordSalt: try E2EECrypto.decodeBase64Url(try #require(vec["recordSaltBase64Url"] as? String)),
                iv: try E2EECrypto.decodeBase64Url(try #require(vec["ivBase64Url"] as? String))
            )
            #expect(reenc == expectedCt)

            // Also verify E2EEWireMapper.decrypt produces a valid PocketBaseTaskRecord!
            let wireRec = EncryptedTaskRecord(
                id: "pb_vec",
                owner: meta.owner,
                taskId: meta.taskId,
                clientUpdatedAt: meta.clientUpdatedAt,
                deviceId: "vec-dev",
                encVersion: meta.encVersion,
                keyVersion: meta.keyVersion,
                ciphertext: expectedCt
            )
            let mapped = try E2EEWireMapper.decrypt(wireRec, dek: dek)
            #expect(mapped.title == expectedPayload["title"] as? String)
            #expect(mapped.clientUpdatedAt == meta.clientUpdatedAt)

            // Tampering clientUpdatedAt in AAD MUST fail closed!
            let badMeta = TaskAadMeta(
                owner: meta.owner, taskId: meta.taskId, clientUpdatedAt: "2099-01-01T00:00:00.000Z",
                encVersion: meta.encVersion, keyVersion: meta.keyVersion
            )
            #expect(throws: E2EEError.self) {
                _ = try E2EECrypto.decryptTaskPayload(dek: dek, meta: badMeta, ciphertext: expectedCt)
            }
        }
    }
}
