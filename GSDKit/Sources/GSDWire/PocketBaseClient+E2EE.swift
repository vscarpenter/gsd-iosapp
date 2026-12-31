import Foundation

extension PocketBaseClient {
    private static let batchTimeoutSeconds: TimeInterval = 90

    // MARK: Vault & Lifecycle Routes

    /// Fetch E2EE vault state. A 404 (older server without Phase 0 hooks) degrades cleanly to plaintext.
    public func fetchVaultStatus(token: String) async throws -> VaultStatusResponse {
        let req = authedRequest(path: "/api/gsd/e2ee/vault", method: "GET", token: token)
        do {
            return try await send(req, as: VaultStatusResponse.self)
        } catch PocketBaseError.http(404, _), PocketBaseError.pocketBase(404, _) {
            return VaultStatusResponse(hasVault: false, enrollEnabled: false, accountMode: "legacy_opt_in", vault: nil)
        }
    }

    package func createVault(_ body: VaultCreateRequest, token: String) async throws -> VaultRecord {
        let req = authedRequest(path: "/api/gsd/e2ee/vault", method: "POST", token: token, body: try JSONEncoder().encode(body))
        return try await send(req, as: VaultMutationResponse.self).vault
    }

    package func patchVault(_ body: VaultPatchRequest, token: String) async throws -> VaultRecord {
        let req = authedRequest(path: "/api/gsd/e2ee/vault", method: "PATCH", token: token, body: try JSONEncoder().encode(body))
        return try await send(req, as: VaultMutationResponse.self).vault
    }

    package func resetVault(_ body: VaultResetRequest, token: String) async throws -> VaultRecord {
        var req = authedRequest(path: "/api/gsd/e2ee/vault/reset", method: "POST", token: token, body: try JSONEncoder().encode(body))
        req.timeoutInterval = Self.batchTimeoutSeconds
        return try await send(req, as: VaultMutationResponse.self).vault
    }

    // MARK: Migration Routes

    package func fetchMigrationSource(page: Int, perPage: Int = 50, token: String) async throws -> MigrationSourceResponse {
        let path = "/api/gsd/e2ee/migration-source?page=\(page)&perPage=\(perPage)"
        var req = authedRequest(path: path, method: "GET", token: token)
        req.timeoutInterval = Self.batchTimeoutSeconds
        return try await send(req, as: MigrationSourceResponse.self)
    }

    package func uploadMigrationBatch(_ body: MigrateBatchRequest, token: String) async throws {
        var req = authedRequest(path: "/api/gsd/e2ee/migrate-batch", method: "POST", token: token, body: try JSONEncoder().encode(body))
        req.timeoutInterval = Self.batchTimeoutSeconds
        try await sendNoContent(req)
    }

    package func finalizeMigration(token: String) async throws -> FinalizeMigrationResponse {
        var req = authedRequest(path: "/api/gsd/e2ee/finalize-migration", method: "POST", token: token)
        req.timeoutInterval = Self.batchTimeoutSeconds
        return try await send(req, as: FinalizeMigrationResponse.self)
    }

    package func abortMigration(token: String) async throws {
        var req = authedRequest(path: "/api/gsd/e2ee/abort-migration", method: "POST", token: token)
        req.timeoutInterval = Self.batchTimeoutSeconds
        try await sendNoContent(req)
    }

    // MARK: DEK Rotation Routes

    package func startRotation(_ body: RotationStartRequest, token: String) async throws -> RotationStartResponse {
        let req = authedRequest(path: "/api/gsd/e2ee/rotation/start", method: "POST", token: token, body: try JSONEncoder().encode(body))
        return try await send(req, as: RotationStartResponse.self)
    }

    package func fetchRotationSource(perPage: Int = 50, token: String) async throws -> RotationSourceResponse {
        let path = "/api/gsd/e2ee/rotation/source?perPage=\(perPage)"
        var req = authedRequest(path: path, method: "GET", token: token)
        req.timeoutInterval = Self.batchTimeoutSeconds
        return try await send(req, as: RotationSourceResponse.self)
    }

    package func uploadRotationBatch(_ body: RotationBatchRequest, token: String) async throws {
        var req = authedRequest(path: "/api/gsd/e2ee/rotation/batch", method: "POST", token: token, body: try JSONEncoder().encode(body))
        req.timeoutInterval = Self.batchTimeoutSeconds
        try await sendNoContent(req)
    }

    package func finalizeRotation(_ body: RotationFinalizeRequest, token: String) async throws -> VaultRecord {
        var req = authedRequest(path: "/api/gsd/e2ee/rotation/finalize", method: "POST", token: token, body: try JSONEncoder().encode(body))
        req.timeoutInterval = Self.batchTimeoutSeconds
        return try await send(req, as: VaultMutationResponse.self).vault
    }

    package func abortRotation(_ body: RotationAbortRequest, token: String) async throws -> VaultRecord {
        var req = authedRequest(path: "/api/gsd/e2ee/rotation/abort", method: "POST", token: token, body: try JSONEncoder().encode(body))
        req.timeoutInterval = Self.batchTimeoutSeconds
        return try await send(req, as: VaultMutationResponse.self).vault
    }

    package func revokeOtherSessions(token: String) async throws -> SessionRevokeOthersResponse {
        let req = authedRequest(path: "/api/gsd/sessions/revoke-others", method: "POST", token: token)
        return try await send(req, as: SessionRevokeOthersResponse.self)
    }

    // MARK: Encrypted Task Collection & Guarded Writes

    package func listEncryptedTasks(updatedSince since: String, token: String, perPage: Int = 200) async throws -> [EncryptedTaskRecord] {
        let listing = try await listAllFromCollection(
            EncryptedTaskRecord.self,
            collection: "encrypted_tasks",
            updatedSince: since,
            token: token,
            perPage: perPage
        )
        if listing.undecodable > 0 {
            throw RemoteListingIncomplete(reason: "\(listing.undecodable) encrypted records could not be decoded")
        }
        return listing.items
    }

    package func listEveryEncryptedTask(token: String) async throws -> [EncryptedTaskRecord] {
        try await listEncryptedTasks(updatedSince: "1970-01-01 00:00:00.000Z", token: token)
    }

    package func encryptedRemoteIndex(token: String) async throws -> [String: RemoteIndexEntry] {
        let listing = try await listAllFromCollection(
            RemoteTaskIdentity.self,
            collection: "encrypted_tasks",
            updatedSince: "1970-01-01 00:00:00.000Z",
            token: token
        )
        if listing.undecodable > 0 {
            throw RemoteListingIncomplete(reason: "\(listing.undecodable) encrypted records could not be identified")
        }
        var index: [String: RemoteIndexEntry] = [:]
        for r in listing.items {
            index[r.taskId] = RemoteIndexEntry(recordId: r.recordId, version: r.clientUpdatedAt, deviceId: r.deviceId, updated: r.updated)
        }
        return index
    }

    package func createEncryptedTask(_ body: EncryptedTaskWriteBody, token: String) async throws -> String {
        let req = authedRequest(
            path: "/api/collections/encrypted_tasks/records",
            method: "POST",
            token: token,
            body: try JSONEncoder().encode(body)
        )
        return try await send(req, as: EncryptedTaskRecord.self).id
    }

    package func updateEncryptedTaskGuarded(
        recordId: String, expectedVersion: String, body: EncryptedTaskWriteBody, token: String
    ) async throws {
        struct Payload: Encodable {
            let expectedVersion: String
            let data: EncryptedTaskWriteBody
            enum CodingKeys: String, CodingKey {
                case expectedVersion = "expected_version"
                case data
            }
        }
        let encoded = try JSONEncoder().encode(Payload(expectedVersion: expectedVersion, data: body))
        try await sendNoContent(authedRequest(path: Self.guardedEncryptedTaskPath(recordId), method: "PATCH", token: token, body: encoded))
    }

    package func deleteEncryptedTaskGuarded(recordId: String, expectedVersion: String, token: String) async throws {
        let body = try JSONEncoder().encode(["expected_version": expectedVersion])
        try await sendNoContent(authedRequest(path: Self.guardedEncryptedTaskPath(recordId), method: "DELETE", token: token, body: body))
    }

    package func eraseAllEncryptedTasks(token: String) async throws {
        var req = authedRequest(path: "/api/gsd/encrypted-tasks", method: "DELETE", token: token)
        req.timeoutInterval = Self.batchTimeoutSeconds
        try await sendNoContent(req)
    }

    private static func guardedEncryptedTaskPath(_ recordId: String) -> String {
        "/api/gsd/encrypted-tasks/" + (recordId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? recordId)
    }

    private func listAllFromCollection<T: Decodable & Sendable & RemoteTaskKeyed>(
        _ type: T.Type,
        collection: String,
        updatedSince since: String,
        token: String,
        perPage: Int = 200
    ) async throws -> RemoteListing<T> {
        var listing = RemoteListing<T>()
        var seen = Set<String>()
        var listed = 0
        var total: Int?
        var page = 1
        while true {
            let filter = "updated >= \"\(since)\""
            let encoded = filter.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? filter
            let path = "/api/collections/\(collection)/records?page=\(page)&perPage=\(perPage)&sort=updated,id&filter=\(encoded)"
            let pg = try await send(authedRequest(path: path, method: "GET", token: token), as: ListPage<Failable<T>>.self)
            if pg.page != page {
                throw RemoteListingIncomplete(reason: "expected page \(page), got page \(pg.page)")
            }
            if pg.totalItems > Self.maxRemoteTasks || listed + pg.items.count > Self.maxRemoteTasks {
                throw RemoteListingIncomplete(reason: "more than \(Self.maxRemoteTasks) records")
            }
            if let total, pg.totalItems != total {
                throw RemoteListingIncomplete(reason: "the total changed from \(total) to \(pg.totalItems) mid-listing")
            }
            if pg.items.isEmpty && page < pg.totalPages {
                throw RemoteListingIncomplete(reason: "page \(page) was empty before the last page")
            }
            total = pg.totalItems
            listed += pg.items.count
            let decoded = pg.items.compactMap(\.value)
            for record in decoded where !seen.insert(record.taskId).inserted {
                throw RemoteListingIncomplete(reason: "task \(record.taskId) was listed twice")
            }
            listing.items += decoded
            listing.undecodable += pg.items.count - decoded.count
            if page >= pg.totalPages { break }
            page += 1
        }
        guard listed == total else {
            throw RemoteListingIncomplete(reason: "listed \(listed) of \(total ?? 0) records")
        }
        return listing
    }
}
