import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Constants for the cross-platform `GSD-E2EE-v1` protocol.
public enum E2EEConstants {
    public static let envelopeVersion = 1
    public static let payloadVersion = 1
    public static let dekBytes = 32
    public static let saltBytes = 32
    public static let recordSaltBytes = 16
    public static let ivBytes = 12
    public static let tagBytes = 16
    public static let wrappedDekBytes = 60
    public static let recoveryKeyBytes = 32
    public static let recoveryChecksumBytes = 3
    public static let recoveryTotalBytes = 35
    public static let recoveryBase32Length = 56
    public static let recoveryPrefix = "GSD1"
    public static let minBucketBytes = 256
    public static let smallBucketThreshold = 4096
    public static let largeBucketBytes = 1024
    public static let minPlaintextBytes = 2
    public static let maxPlaintextBytes = 1_500_000
    public static let minCiphertextBytes = 301
    public static let maxCiphertextBase64Length = 2_097_152
    public static let pbkdf2DefaultIterations = 600_000
    public static let pbkdf2MinIterations = 600_000
    public static let pbkdf2MaxIterations = 5_000_000
}

/// Fail-closed cryptographic and vault validation errors.
public enum E2EEError: Error, Equatable, Sendable, LocalizedError {
    case invalidEncoding(String)
    case invalidPadding(String)
    case invalidKdf(String)
    case invalidKey(String)
    case invalidRecoveryKey(String)
    case invalidCiphertext(String)
    case decryptFailed(String)
    case invalidPayload(String)
    case randomFailure
    case keyMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidEncoding(let msg),
             .invalidPadding(let msg),
             .invalidKdf(let msg),
             .invalidKey(let msg),
             .invalidRecoveryKey(let msg),
             .invalidCiphertext(let msg),
             .decryptFailed(let msg),
             .invalidPayload(let msg):
            return msg
        case .randomFailure:
            return "Unable to generate cryptographically secure random bytes."
        case .keyMismatch:
            return "Encryption key does not match this account's vault."
        }
    }
}

/// Per-record authenticated metadata bound into AES-256-GCM AAD.
public struct TaskAadMeta: Equatable, Sendable {
    public let owner: String
    public let taskId: String
    /// Raw unclamped `client_updated_at` wire string.
    public let clientUpdatedAt: String
    public let encVersion: Int
    public let keyVersion: Int

    public init(owner: String, taskId: String, clientUpdatedAt: String, encVersion: Int = 1, keyVersion: Int) {
        self.owner = owner
        self.taskId = taskId
        self.clientUpdatedAt = clientUpdatedAt
        self.encVersion = encVersion
        self.keyVersion = keyVersion
    }
}

public struct VaultAuthProof: Equatable, Sendable {
    public let proofBase64Url: String
    public let hashHex: String
}

/// Pure `GSD-E2EE-v1` cryptographic primitives over Apple CryptoKit + CommonCrypto.
public enum E2EECrypto {
    private static let crockford = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let checksumDomain = Data("gsd:rk-chk:v1|".utf8)

    private static let decodeMap: [Character: UInt8] = {
        var map: [Character: UInt8] = [:]
        for (i, ch) in crockford.enumerated() { map[ch] = UInt8(i) }
        map["I"] = 1
        map["L"] = 1
        map["O"] = 0
        return map
    }()

    // MARK: Random

    public static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, count, buf.baseAddress!)
        }
        guard status == errSecSuccess else { throw E2EEError.randomFailure }
        return bytes
    }

    // MARK: Strict unpadded Base64URL

    public static func encodeBase64Url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeBase64Url(_ encoded: String) throws -> Data {
        guard !encoded.isEmpty, encoded.count % 4 != 1 else {
            throw E2EEError.invalidEncoding("Malformed base64url length")
        }
        for scalar in encoded.unicodeScalars {
            let v = scalar.value
            let valid = (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45 || v == 95
            if !valid {
                throw E2EEError.invalidEncoding("Malformed base64url character")
            }
        }
        var standard = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = standard.count % 4
        if rem > 0 { standard += String(repeating: "=", count: 4 - rem) }
        guard let decoded = Data(base64Encoded: standard), encodeBase64Url(decoded) == encoded else {
            throw E2EEError.invalidEncoding("Non-canonical base64url encoding")
        }
        return decoded
    }

    // MARK: Length-prefixed encoding (encodeLP)

    public static func encodeLP(_ fields: [String]) -> Data {
        var out = Data()
        for field in fields {
            let bytes = Data(field.utf8)
            var lenBE = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        return out
    }

    // MARK: Bucketed padding

    public static func padPlaintext(_ plain: Data) throws -> Data {
        let len = plain.count
        guard len >= E2EEConstants.minPlaintextBytes, len <= E2EEConstants.maxPlaintextBytes else {
            throw E2EEError.invalidPadding("Plaintext length out of bounds")
        }
        let rawTotal = 4 + len
        let bucket = rawTotal <= E2EEConstants.smallBucketThreshold
            ? E2EEConstants.minBucketBytes
            : E2EEConstants.largeBucketBytes
        let paddedLen = ((rawTotal + bucket - 1) / bucket) * bucket
        var out = Data(count: paddedLen)
        var lenBE = UInt32(len).bigEndian
        withUnsafeBytes(of: &lenBE) { out.replaceSubrange(0..<4, with: $0) }
        out.replaceSubrange(4..<(4 + len), with: plain)
        return out
    }

    public static func unpadPlaintext(_ padded: Data) throws -> Data {
        guard padded.count >= E2EEConstants.minBucketBytes else {
            throw E2EEError.invalidPadding("Padded buffer shorter than minimum bucket")
        }
        let len = Int(
            (UInt32(padded[0]) << 24) |
            (UInt32(padded[1]) << 16) |
            (UInt32(padded[2]) << 8) |
            UInt32(padded[3])
        )
        guard len >= E2EEConstants.minPlaintextBytes,
              len <= E2EEConstants.maxPlaintextBytes,
              len <= padded.count - 4 else {
            throw E2EEError.invalidPadding("Invalid plaintext length prefix")
        }
        for i in (4 + len)..<padded.count where padded[i] != 0 {
            throw E2EEError.invalidPadding("Non-zero trailing padding byte")
        }
        return Data(padded[4..<(4 + len)])
    }

    // MARK: Recovery Key (56-char Crockford Base32 + 24-bit SHA-256 checksum)

    public static func generateRecoveryKey() throws -> (raw: Data, formatted: String) {
        let raw = try randomBytes(E2EEConstants.recoveryKeyBytes)
        return (raw, try formatRecoveryKey(raw))
    }

    public static func formatRecoveryKey(_ keyBytes: Data) throws -> String {
        guard keyBytes.count == E2EEConstants.recoveryKeyBytes else {
            throw E2EEError.invalidRecoveryKey("Recovery key must be 32 bytes")
        }
        var chkInput = Data()
        chkInput.append(checksumDomain)
        chkInput.append(keyBytes)
        let digest = Data(SHA256.hash(data: chkInput))
        var bytes35 = Data()
        bytes35.append(keyBytes)
        bytes35.append(digest.prefix(E2EEConstants.recoveryChecksumBytes))

        var raw56 = ""
        raw56.reserveCapacity(E2EEConstants.recoveryBase32Length)
        var bitBuf = 0
        var bits = 0
        for byte in bytes35 {
            bitBuf = (bitBuf << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                raw56.append(crockford[(bitBuf >> bits) & 0x1F])
            }
        }

        var groups = [E2EEConstants.recoveryPrefix]
        var idx = raw56.startIndex
        while idx < raw56.endIndex {
            let next = raw56.index(idx, offsetBy: 4, limitedBy: raw56.endIndex) ?? raw56.endIndex
            groups.append(String(raw56[idx..<next]))
            idx = next
        }
        return groups.joined(separator: "-")
    }

    public static func parseRecoveryKey(_ input: String) throws -> Data {
        let compact = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard compact.hasPrefix(E2EEConstants.recoveryPrefix) else {
            throw E2EEError.invalidRecoveryKey("Recovery key must start with GSD1")
        }
        let body = compact.dropFirst(E2EEConstants.recoveryPrefix.count)
        guard body.count == E2EEConstants.recoveryBase32Length else {
            throw E2EEError.invalidRecoveryKey("Recovery key length is invalid")
        }
        var decoded = Data(count: E2EEConstants.recoveryTotalBytes)
        var bitBuf = 0
        var bits = 0
        var outIndex = 0
        for ch in body {
            guard let val = decodeMap[ch] else {
                throw E2EEError.invalidRecoveryKey("Invalid character in recovery key")
            }
            bitBuf = (bitBuf << 5) | Int(val)
            bits += 5
            if bits >= 8 {
                bits -= 8
                decoded[outIndex] = UInt8((bitBuf >> bits) & 0xFF)
                outIndex += 1
            }
        }
        let keyBytes = Data(decoded.prefix(E2EEConstants.recoveryKeyBytes))
        let givenChk = Data(decoded.suffix(E2EEConstants.recoveryChecksumBytes))
        var chkInput = Data()
        chkInput.append(checksumDomain)
        chkInput.append(keyBytes)
        let expectedChk = Data(SHA256.hash(data: chkInput).prefix(E2EEConstants.recoveryChecksumBytes))
        guard constantTimeEqual(givenChk, expectedChk) else {
            throw E2EEError.invalidRecoveryKey("Recovery key checksum mismatch")
        }
        return keyBytes
    }

    // MARK: KDFs (PBKDF2-HMAC-SHA256 & HKDF-SHA256)

    public static func validateKdfParams(kdf: String, iterations: Int) throws {
        guard kdf == "pbkdf2-sha256" else {
            throw E2EEError.invalidKdf("Unsupported KDF: \(kdf)")
        }
        guard iterations >= E2EEConstants.pbkdf2MinIterations,
              iterations <= E2EEConstants.pbkdf2MaxIterations else {
            throw E2EEError.invalidKdf("PBKDF2 iteration count out of allowed bounds")
        }
    }

    public static func derivePassphraseKek(passphrase: String, salt: Data, iterations: Int) throws -> Data {
        try validateKdfParams(kdf: "pbkdf2-sha256", iterations: iterations)
        guard salt.count == E2EEConstants.saltBytes else {
            throw E2EEError.invalidKdf("KDF salt must be 32 bytes")
        }
        let nfcBytes = Data(passphrase.precomposedStringWithCanonicalMapping.utf8)
        var derived = Data(count: 32)
        let status: CCCryptorStatus = derived.withUnsafeMutableBytes { outBuf in
            salt.withUnsafeBytes { saltBuf in
                nfcBytes.withUnsafeBytes { passBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.bindMemory(to: Int8.self).baseAddress,
                        nfcBytes.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        outBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw E2EEError.invalidKdf("PBKDF2 key derivation failed")
        }
        return derived
    }

    /// Off-main-thread wrapper for 600,000-iteration PBKDF2 derivation so UI stays fluid.
    public static func derivePassphraseKekAsync(passphrase: String, salt: Data, iterations: Int) async throws -> Data {
        try await _Concurrency.Task.detached(priority: .userInitiated) {
            try derivePassphraseKek(passphrase: passphrase, salt: salt, iterations: iterations)
        }.value
    }

    public static func hkdfSha256(ikm: Data, salt: Data, info: Data) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    public static func deriveRecoveryKek(recoveryKey: Data, recoverySalt: Data, userId: String, vaultUuid: String) throws -> Data {
        guard recoveryKey.count == E2EEConstants.recoveryKeyBytes else {
            throw E2EEError.invalidKey("Recovery key must be 32 bytes")
        }
        guard recoverySalt.count == E2EEConstants.saltBytes else {
            throw E2EEError.invalidKdf("Recovery salt must be 32 bytes")
        }
        return hkdfSha256(ikm: recoveryKey, salt: recoverySalt, info: encodeLP(["gsd:recovery-kek:v1", userId, vaultUuid]))
    }

    // MARK: AAD Builders

    public static func buildPassphraseWrapAad(
        userId: String, vaultUuid: String, keyVersion: Int, passphraseVersion: Int,
        kdf: String, iterations: Int, kdfSalt: String
    ) -> Data {
        encodeLP([
            "gsd:dek-wrap:v1", userId, vaultUuid, "passphrase",
            String(keyVersion), String(passphraseVersion), kdf, String(iterations), kdfSalt
        ])
    }

    public static func buildRecoveryWrapAad(
        userId: String, vaultUuid: String, keyVersion: Int, recoveryVersion: Int, recoverySalt: String
    ) -> Data {
        encodeLP([
            "gsd:dek-wrap:v1", userId, vaultUuid, "recovery",
            String(keyVersion), String(recoveryVersion), "hkdf-sha256", recoverySalt
        ])
    }

    public static func buildTaskAad(_ meta: TaskAadMeta) -> Data {
        encodeLP([
            "gsd:task:v1", meta.owner, meta.taskId, meta.clientUpdatedAt,
            String(meta.encVersion), String(meta.keyVersion)
        ])
    }

    // MARK: DEK Wrapping & Unwrapping

    public static func wrapDek(dek: Data, kek: Data, aad: Data, iv: Data? = nil) throws -> String {
        guard dek.count == E2EEConstants.dekBytes, kek.count == E2EEConstants.dekBytes else {
            throw E2EEError.invalidKey("DEK and KEK must each be 32 bytes")
        }
        let ivBytes = try iv ?? randomBytes(E2EEConstants.ivBytes)
        guard ivBytes.count == E2EEConstants.ivBytes else {
            throw E2EEError.invalidKey("IV must be 12 bytes")
        }
        let nonce = try AES.GCM.Nonce(data: ivBytes)
        let sealed = try AES.GCM.seal(dek, using: SymmetricKey(data: kek), nonce: nonce, authenticating: aad)
        var raw = Data()
        raw.append(ivBytes)
        raw.append(sealed.ciphertext)
        raw.append(sealed.tag)
        return encodeBase64Url(raw)
    }

    public static func unwrapDek(wrapped: String, kek: Data, aad: Data) throws -> Data {
        guard kek.count == E2EEConstants.dekBytes else {
            throw E2EEError.invalidKey("KEK must be 32 bytes")
        }
        let raw = try decodeBase64Url(wrapped)
        guard raw.count == E2EEConstants.wrappedDekBytes else {
            throw E2EEError.invalidCiphertext("Wrapped DEK must be 60 raw bytes")
        }
        let iv = raw.prefix(E2EEConstants.ivBytes)
        let ct = raw.dropFirst(E2EEConstants.ivBytes).dropLast(E2EEConstants.tagBytes)
        let tag = raw.suffix(E2EEConstants.tagBytes)
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ct, tag: tag)
            return try AES.GCM.open(box, using: SymmetricKey(data: kek), authenticating: aad)
        } catch {
            throw E2EEError.decryptFailed("Incorrect passphrase or recovery key.")
        }
    }

    // MARK: Vault Auth Proof-of-Possession

    public static func deriveVaultAuthProof(
        dek: Data, vaultAuthSalt: Data, userId: String, vaultUuid: String, keyVersion: Int, vaultVersion: Int
    ) -> VaultAuthProof {
        let info = encodeLP([
            "gsd:vault-auth:v1", userId, vaultUuid, String(keyVersion), String(vaultVersion)
        ])
        let derived = hkdfSha256(ikm: dek, salt: vaultAuthSalt, info: info)
        let proofB64 = encodeBase64Url(derived)
        let digest = SHA256.hash(data: Data(proofB64.utf8))
        let hashHex = digest.map { String(format: "%02x", $0) }.joined()
        return VaultAuthProof(proofBase64Url: proofB64, hashHex: hashHex)
    }

    // MARK: Per-Task Encryption / Decryption

    public static func encryptTaskPayload(
        dek: Data, meta: TaskAadMeta, payloadJson: Data,
        recordSalt: Data? = nil, iv: Data? = nil
    ) throws -> String {
        guard dek.count == E2EEConstants.dekBytes else {
            throw E2EEError.invalidKey("DEK must be 32 bytes")
        }
        let salt = try recordSalt ?? randomBytes(E2EEConstants.recordSaltBytes)
        let ivBytes = try iv ?? randomBytes(E2EEConstants.ivBytes)
        guard salt.count == E2EEConstants.recordSaltBytes, ivBytes.count == E2EEConstants.ivBytes else {
            throw E2EEError.invalidKey("Invalid record salt or IV length")
        }
        let cekInfo = encodeLP(["gsd:task-cek:v1", meta.owner, String(meta.keyVersion), String(meta.encVersion)])
        let cek = hkdfSha256(ikm: dek, salt: salt, info: cekInfo)
        let padded = try padPlaintext(payloadJson)
        let sealed = try AES.GCM.seal(
            padded,
            using: SymmetricKey(data: cek),
            nonce: AES.GCM.Nonce(data: ivBytes),
            authenticating: buildTaskAad(meta)
        )
        var envelope = Data()
        envelope.append(UInt8(E2EEConstants.envelopeVersion))
        envelope.append(salt)
        envelope.append(ivBytes)
        envelope.append(sealed.ciphertext)
        envelope.append(sealed.tag)
        let encoded = encodeBase64Url(envelope)
        guard encoded.count <= E2EEConstants.maxCiphertextBase64Length else {
            throw E2EEError.invalidCiphertext("Encrypted payload exceeds 2 MB limit")
        }
        return encoded
    }

    public static func decryptTaskPayload(
        dek: Data, meta: TaskAadMeta, ciphertext: String
    ) throws -> Data {
        guard dek.count == E2EEConstants.dekBytes else {
            throw E2EEError.invalidKey("DEK must be 32 bytes")
        }
        guard ciphertext.count <= E2EEConstants.maxCiphertextBase64Length else {
            throw E2EEError.invalidCiphertext("Ciphertext exceeds 2 MB limit")
        }
        let raw = try decodeBase64Url(ciphertext)
        guard raw.count >= E2EEConstants.minCiphertextBytes, raw[0] == UInt8(E2EEConstants.envelopeVersion) else {
            throw E2EEError.invalidCiphertext("Unsupported or truncated ciphertext envelope")
        }
        let saltEnd = 1 + E2EEConstants.recordSaltBytes
        let ivEnd = saltEnd + E2EEConstants.ivBytes
        let recordSalt = Data(raw[1..<saltEnd])
        let ivBytes = Data(raw[saltEnd..<ivEnd])
        let ct = Data(raw[ivEnd..<(raw.count - E2EEConstants.tagBytes)])
        let tag = Data(raw[(raw.count - E2EEConstants.tagBytes)...])

        let cekInfo = encodeLP(["gsd:task-cek:v1", meta.owner, String(meta.keyVersion), String(meta.encVersion)])
        let cek = hkdfSha256(ikm: dek, salt: recordSalt, info: cekInfo)
        let padded: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: ivBytes), ciphertext: ct, tag: tag)
            padded = try AES.GCM.open(box, using: SymmetricKey(data: cek), authenticating: buildTaskAad(meta))
        } catch {
            throw E2EEError.decryptFailed("Task ciphertext authentication failed")
        }
        let plain = try unpadPlaintext(padded)
        guard String(data: plain, encoding: .utf8) != nil else {
            throw E2EEError.invalidPayload("Decrypted task payload is not valid UTF-8")
        }
        return plain
    }

    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
