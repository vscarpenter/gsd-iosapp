import Foundation
import os
import GSDWire
import GSDModel
import GSDStore

/// The result of a sync attempt (§7.7 recording is 5d; 5c returns this for triggers/logging).
public struct SyncResult: Equatable, Sendable {
    public var pulled = 0
    public var pushed = 0
    public var deleted = 0
    public var failed = 0
    public var skipped = false       // a concurrent sync was in-flight (dropped)
    public var notSignedIn = false
    /// The server ended the session and nobody has signed in since: this run's token was refused,
    /// or an earlier refusal left this run no token. The user has to sign in again.
    public var sessionRejected = false
    /// The token belongs to an account the app hasn't accepted for this device's tasks, so the run
    /// moved no task either way (docs/2026-12-19-account-choice-hold.md). A sync or a push also sets
    /// `notSignedIn`, so a caller that knows nothing of this flag reads the run as one with no
    /// session. An erase sets `error` instead: "not signed in" there means nothing to erase.
    public var awaitingAccountChoice = false
    /// Non-nil when sync paused cleanly because E2EE requires unlock, migration, rotation, or user review.
    public var e2eePaused: E2EEStatus?
    public var error: String?
}

/// `.background` is the BGAppRefreshTask window (§9.4): a full sync so a share-captured task
/// reaches the server before the app is next opened. Like `.periodic`, it never revives `.failed`
/// items — a background loop must not hammer a persistently-rejecting server.
public enum SyncTrigger: Sendable { case launch, signIn, manual, foreground, periodic, networkRegained, mutation, background }

/// The account a run started for signed out, or another signed in, before a write (B-14, web #538,
/// Android `StaleSyncSession`). The run stops where it is: nothing pulled lands, nothing is deleted,
/// no retry is spent, and the cursor stays where the sign-out left it.
struct StaleSyncSession: Error {}

/// The server confirmed a session, but for a different account than the token's owner claim.
struct SyncIdentityMismatch: Error {}

/// What the internal test initializer passes for `tombstones`: no task is archived or trashed.
private struct NoTombstones: TombstoneRepository {
    func tombstoneDate(id: String) async throws -> Date? { nil }
    func isArchived(id: String) async throws -> Bool { false }
    func resurrect(_ task: Task) async throws {}
    func resurrectFromTrash(_ task: Task, queueing item: SyncQueueItem) async throws -> Bool { false }
    func abandonToTrash(id: String, at deletedAt: Date) async throws -> Bool { false }
    func buriedTask(id: String) async throws -> Task? { nil }
}

/// Bidirectional active-task sync (§7.4–7.5). Writes pulled tasks DIRECTLY via the repository
/// (preserving the wire `client_updated_at`; never re-stamping; never enqueuing). `actor` for state
/// safety; single-flight is an explicit `isSyncing` drop. The `sync()` orchestration is added in Group C.
public actor SyncEngine {
    private static let log = Logger(subsystem: "dev.vinny.gsd", category: "sync")
    private let client: PocketBaseClient
    private let tasks: any TaskRepository
    private let queue: any SyncQueueRepository
    private let tombstones: any TombstoneRepository
    private let cursor: SyncCursor
    private let deviceId: String
    private let tokenProvider: @Sendable () async throws -> String?
    private let rawToken: @Sendable () -> String?
    private let fenced: Bool
    private let now: @Sendable () -> Date
    private let throttleMs: Int
    private let history: any SyncHistoryRepository
    private let reminders: any ReminderScheduling
    private let forgetRefusedToken: @Sendable (String) -> Void
    /// Whether the app has accepted this account for the tasks on this device. Sign-in saves the
    /// token before the app decides, and before the user answers when another account's tasks are
    /// here. Until then no entry point uploads, deletes, or stores a task as that account. The
    /// token may still be refreshed first (docs/2026-12-19-account-choice-hold.md).
    private let accountAccepted: @Sendable (String) -> Bool
    /// This device's Default reminder, for a task whose offset is still null at push time (D-10).
    private let defaultReminder: @Sendable () -> Int
    private let e2eeKeyStore: (any E2EEKeyStore)?
    private let e2eePinStore: E2EEPinStore?
    private var lastE2EEStatus: E2EEStatus?
    private var wasE2EEPaused = false
    private var isSyncing = false
    private var isErasing = false      // §3.4: suppresses pull during a destructive erase/replace drain (Group D)

    /// `rawToken` reads the STORED token without validation/refresh. `health()` uses it so an
    /// expired-but-present session can still be reported as "session expired" (the validating
    /// `tokenProvider` throws in that state and carries no expiry), and the session fence uses it
    /// because it never touches the network. `tombstones` is the archive and trash, so pull and
    /// realtime don't bring back a task archived or trashed here (parity S9). `reminders` lets
    /// reconcile cancel as it removes a task. `rawToken` is required here so the fence can't be left out.
    public init(client: PocketBaseClient, tasks: any TaskRepository, queue: any SyncQueueRepository,
                tombstones: any TombstoneRepository,
                cursor: SyncCursor, deviceId: String,
                tokenProvider: @escaping @Sendable () async throws -> String?,
                rawToken: @escaping @Sendable () -> String?,
                forgetRefusedToken: @escaping @Sendable (String) -> Void = { _ in },
                now: @escaping @Sendable () -> Date = { Date() },
                throttleMs: Int = 100,
                history: any SyncHistoryRepository = NoopSyncHistoryRepository(),
                reminders: any ReminderScheduling = NoopReminderScheduler(),
                defaultReminder: @escaping @Sendable () -> Int = SyncEngine.deviceDefaultReminder,
                e2eeKeyStore: (any E2EEKeyStore)? = nil,
                e2eePinStore: E2EEPinStore? = nil,
                accountAccepted: @escaping @Sendable (String) -> Bool) {
        self.init(client: client, tasks: tasks, queue: queue, tombstones: tombstones, cursor: cursor,
                  deviceId: deviceId, tokenProvider: tokenProvider, rawToken: rawToken,
                  forgetRefusedToken: forgetRefusedToken, fenced: true,
                  now: now, throttleMs: throttleMs, history: history, reminders: reminders,
                  defaultReminder: defaultReminder, e2eeKeyStore: e2eeKeyStore, e2eePinStore: e2eePinStore,
                  accountAccepted: accountAccepted)
    }

    /// Test seam for the many engine tests that never archive or trash a task or end a session.
    /// Internal, so the App can't reach it and must pass real tombstones and a real token read.
    init(client: PocketBaseClient, tasks: any TaskRepository, queue: any SyncQueueRepository,
         cursor: SyncCursor, deviceId: String,
         tokenProvider: @escaping @Sendable () async throws -> String?,
         rawToken: @escaping @Sendable () -> String? = { nil },
         now: @escaping @Sendable () -> Date = { Date() },
         throttleMs: Int = 100,
         history: any SyncHistoryRepository = NoopSyncHistoryRepository(),
         defaultReminder: @escaping @Sendable () -> Int = SyncEngine.deviceDefaultReminder,
         e2eeKeyStore: (any E2EEKeyStore)? = nil,
         e2eePinStore: E2EEPinStore? = nil,
         accountAccepted: @escaping @Sendable (String) -> Bool = { _ in true }) {
        self.init(client: client, tasks: tasks, queue: queue, tombstones: NoTombstones(), cursor: cursor,
                  deviceId: deviceId, tokenProvider: tokenProvider, rawToken: rawToken,
                  forgetRefusedToken: { _ in }, fenced: false,
                  now: now, throttleMs: throttleMs, history: history, reminders: NoopReminderScheduler(),
                  defaultReminder: defaultReminder, e2eeKeyStore: e2eeKeyStore, e2eePinStore: e2eePinStore,
                  accountAccepted: accountAccepted)
    }

    private init(client: PocketBaseClient, tasks: any TaskRepository, queue: any SyncQueueRepository,
                 tombstones: any TombstoneRepository, cursor: SyncCursor, deviceId: String,
                 tokenProvider: @escaping @Sendable () async throws -> String?,
                 rawToken: @escaping @Sendable () -> String?,
                 forgetRefusedToken: @escaping @Sendable (String) -> Void, fenced: Bool,
                 now: @escaping @Sendable () -> Date, throttleMs: Int,
                 history: any SyncHistoryRepository, reminders: any ReminderScheduling,
                 defaultReminder: @escaping @Sendable () -> Int,
                 e2eeKeyStore: (any E2EEKeyStore)?,
                 e2eePinStore: E2EEPinStore?,
                 accountAccepted: @escaping @Sendable (String) -> Bool) {
        self.client = client; self.tasks = tasks; self.queue = queue; self.tombstones = tombstones
        self.accountAccepted = accountAccepted
        self.cursor = cursor
        self.deviceId = deviceId; self.tokenProvider = tokenProvider; self.rawToken = rawToken
        self.forgetRefusedToken = forgetRefusedToken
        self.fenced = fenced
        self.now = now; self.throttleMs = throttleMs; self.history = history; self.reminders = reminders
        self.defaultReminder = defaultReminder
        self.e2eeKeyStore = e2eeKeyStore
        self.e2eePinStore = e2eePinStore
    }

    /// The App-Group Default reminder, read when a push needs it.
    public static let deviceDefaultReminder: @Sendable () -> Int = {
        TaskStore.readNotificationSettings(from: AppGroupDefaults.shared).defaultReminder
    }

    // MARK: Account choice (docs/2026-12-19-account-choice-hold.md)

    /// A sync or a push for an account the app hasn't accepted. It reads as "no session" to a
    /// caller that doesn't know the flag, so nothing counts it as a clean sync. The run touched no
    /// mark, cursor, queue row, or history, so the accepted run starts from the same state.
    private static var heldForAccountChoice: SyncResult {
        var result = SyncResult()
        result.notSignedIn = true
        result.awaitingAccountChoice = true
        return result
    }

    // MARK: Session fence (B-14)

    private func sessionOwner() -> String? { rawToken().flatMap { JWT.userId($0) } }

    /// Call just before each write, with no suspension between. The session lives in the token store,
    /// not the database, so a sign-out can still land during the write itself, and that one write
    /// goes through. A nil `owner` is a test calling a phase directly, with no run to fence.
    private func fence(_ owner: String?) throws {
        guard let owner, sessionChanged(from: owner) else { return }
        throw StaleSyncSession()
    }

    private func sessionChanged(from owner: String) -> Bool { fenced && sessionOwner() != owner }

    private enum SyncMode {
        case plaintext
        case encrypted(dek: Data, vault: VaultRecord)
        case paused(E2EEStatus)
    }

    public func currentE2EEStatus() -> E2EEStatus? { lastE2EEStatus }

    public func setObservedE2EEStatus(_ status: E2EEStatus?) {
        lastE2EEStatus = status
        if let status, status.isSyncPaused { wasE2EEPaused = true }
    }

    private func resolveSyncMode(token: String, owner: String) async throws -> SyncMode {
        guard let keyStore = e2eeKeyStore, let pinStore = e2eePinStore else { return .plaintext }
        let statusResp = try await client.fetchVaultStatus(token: token)
        let pin = pinStore.load(for: owner)
        let storedKey = keyStore.load(for: owner)
        let evaluated = E2EEStateEvaluator.evaluate(ownerId: owner, status: statusResp, pin: pin, storedKey: storedKey)
        lastE2EEStatus = evaluated
        switch evaluated {
        case .plaintext:
            return .plaintext
        case .active(let vault):
            guard let storedKey, let dek = try? storedKey.dekBytes() else {
                let locked = E2EEStatus.locked(vault: vault)
                lastE2EEStatus = locked
                wasE2EEPaused = true
                return .paused(locked)
            }
            if pin == nil || pin?.vaultVersion != vault.vaultVersion || pin?.keyVersion != vault.keyVersion {
                pinStore.save(E2EEPin(ownerId: owner, vaultUuid: vault.vaultUuid,
                                      vaultVersion: vault.vaultVersion, keyVersion: vault.keyVersion))
            }
            return .encrypted(dek: dek, vault: vault)
        default:
            wasE2EEPaused = true
            return .paused(evaluated)
        }
    }

    private static let epoch = "1970-01-01 00:00:00.000Z"

    /// Pull remote → local (upsert-only; no deletes). LWW vs local; device-local preserved via the
    /// mapper merge. `backfillingFrom` is the stored contract when this is the one full pull after a
    /// contract bump (`SyncCursor.contractVersion`): the local copy may lack a field an older build
    /// never read, so a same-version record merges, and a local row that wins takes the fields it
    /// never read (`fillUnread`). Returns the applied count + the max `updated` seen.
    func pull(token: String, since: String, backfillingFrom storedVersion: Int? = nil, owner: String? = nil,
              encryptedDek: Data? = nil) async throws -> (applied: Int, conflicts: Int, maxApplied: Date?) {
        if isErasing { return (0, 0, nil) }       // §3.4 pull-suppression gate (set during a destructive drain)
        let records: [PocketBaseTaskRecord]
        if let dek = encryptedDek {
            let encrypted = try await client.listEncryptedTasks(updatedSince: since, token: token)
            // Fail closed: any decryption error aborts BEFORE advancing the pull cursor.
            records = try encrypted.map { try E2EEWireMapper.decrypt($0, dek: dek) }
        } else {
            records = try await client.listTasks(updatedSince: since, token: token)
        }
        var applied = 0
        var conflicts = 0
        var maxApplied: Date?
        for record in records {
            guard let stamp = stamp(of: record) else { continue }
            var landing = PulledLanding.rowChanged
            while landing == .rowChanged {
                landing = try await land(record, stamp: stamp, storedVersion: storedVersion, owner: owner)
            }
            if landing == .heldOff { continue }
            // Cursor advances on SERVER stamps (Fix B); LWW in `land` stays on client stamps.
            // Records with an unparseable `updated` apply but don't advance the cursor.
            if let serverUpdated = WireDate.parse(record.updated) {
                maxApplied = max(maxApplied ?? .distantPast, serverUpdated)
            }
            if landing == .applied || landing == .wonConflict { applied += 1 }
            if landing == .wonConflict { conflicts += 1 }
        }
        return (applied, conflicts, maxApplied)
    }

    private func stamp(of record: PocketBaseTaskRecord) -> RemoteStamp? {
        RemoteStamp(clientUpdatedAt: WireDate.parse(record.clientUpdatedAt), serverUpdated: WireDate.parse(record.updated), now: now())
    }
    private func stamp(of entry: RemoteIndexEntry?) -> RemoteStamp? {
        RemoteStamp(clientUpdatedAt: entry?.clientUpdatedAt, serverUpdated: entry?.serverUpdated, now: now())
    }

    private enum PulledLanding { case heldOff, kept, applied, wonConflict, rowChanged }

    /// Judges one pulled record against the row and saves it if it wins. `.rowChanged` means an edit
    /// landed after the row was read. Nothing was saved, and the caller judges the record again.
    private func land(_ record: PocketBaseTaskRecord, stamp: RemoteStamp, storedVersion: Int?, owner: String?) async throws -> PulledLanding {
        let local = try await tasks.fetch(id: record.taskId)
        if try await hasQueuedWriteHoldingOff(record, stamp: stamp) {
            return try await fillUnread(local, from: record, storedVersion: storedVersion, owner: owner) ? .heldOff : .rowChanged
        }
        if local == nil {
            switch try await applyOverTombstone(record, stamp: stamp, owner: owner) {
            case .noTombstone: break
            case .suppressed: return .kept
            case .resurrected: return .applied
            }
        }
        // Upsert when there's no local copy, or the remote is strictly newer (LWW). A same-version
        // remote is the version this device already holds; it is merged only while backfilling.
        let decision = LWW.resolve(localUpdatedAt: local?.updatedAt, remoteClientUpdatedAt: stamp.at)
        if decision == .keepLocal {
            return try await fillUnread(local, from: record, storedVersion: storedVersion, owner: owner) ? .kept : .rowChanged
        }
        guard decision == .takeRemote || storedVersion != nil else { return .kept }
        var incoming = TaskWireMapper.toDomain(record, mergingInto: local)
        incoming.updatedAt = stamp.at
        try fence(owner)
        guard try await tasks.upsertIfUnchanged(incoming, since: local?.updatedAt) else { return .rowChanged }
        return local != nil && decision == .takeRemote ? .wonConflict : .applied   // a real conflict resolved in remote's favor
    }

    /// Backfill only. A local row that wins this pull, because it's newer or because a queued write
    /// holds off a far-future remote, is what the next push sends. So it first takes the synced fields
    /// its build never read (`SyncBackfill`, C4-4), keeping its stamp. Nothing is queued or counted.
    /// Returns false, with nothing saved, when the row changed after `local` was read.
    private func fillUnread(_ local: Task?, from record: PocketBaseTaskRecord, storedVersion: Int?, owner: String?) async throws -> Bool {
        guard let storedVersion, let local else { return true }
        let remote = TaskWireMapper.toDomain(record, mergingInto: nil)
        guard let filled = SyncBackfill.fillingUnreadFields(of: local, from: remote, storedVersion: storedVersion) else { return true }
        try fence(owner)
        return try await tasks.upsertIfUnchanged(filled, since: local.updatedAt)
    }

    /// A far-future stamp must not overwrite a row whose edit is still queued (S-AND-02). The web's
    /// ordinary sync pushes before it pulls, but a push that fails leaves the edit queued, so the web
    /// now holds off in every pull too (WEB-HOLDOFF). This engine always pulls first, so it leaves the
    /// row for the push, and a failed row counts too: a later retry pushes it. A stamp inside the
    /// window follows the normal rules.
    private func hasQueuedWriteHoldingOff(_ record: PocketBaseTaskRecord, stamp: RemoteStamp) async throws -> Bool {
        guard !stamp.isTrusted else { return false }
        return try await queue.all().contains { isQueuedWrite($0, for: record) }
    }

    private func isQueuedWrite(_ item: SyncQueueItem, for record: PocketBaseTaskRecord) -> Bool {
        item.taskId == record.taskId && item.operation != .delete
    }

    /// First-sign-in data-wipe guard (§7.4/§7.5): enqueue every existing local active task as a push
    /// BEFORE any pull/reconcile, so pre-sign-in tasks are both uploaded and protected (they're then
    /// "in the queue" → deletion-reconcile skips them). Called by `sync()` only when the cursor is unset.
    func seedExistingTasks(owner: String? = nil) async throws {
        for task in try await tasks.fetchAll() {
            try fence(owner)
            // The task may be archived or trashed after the snapshot above. The queue checks that it still
            // exists in the same write, so a seeded update never lands behind that delete and POSTs it back.
            _ = try await queue.enqueueIfLive(SyncQueueItem(
                id: UUID().uuidString, taskId: task.id, operation: .update,
                timestamp: Int(now().timeIntervalSince1970 * 1000), payload: task))
        }
    }

    private static let backoffSeconds: [TimeInterval] = [5, 10, 30, 60, 300]
    private func isDue(_ item: SyncQueueItem, nowMs: Int) -> Bool {
        guard let last = item.lastAttemptAt else { return true }        // never attempted → due
        let wait = Self.backoffSeconds[min(max(item.retryCount - 1, 0), Self.backoffSeconds.count - 1)]
        return nowMs >= last + Int(wait * 1000)
    }

    /// Drain the pending queue → remote (§7.5). Payload-LWW-guard (skip+drop a stale upsert iff remote
    /// `client_updated_at` > the payload's `updatedAt`); stale-delete guard (`isStaleDelete`).
    /// A task missing from the listing proves nothing until the account is confirmed, so the push asks
    /// auth-refresh once, before it first acts on an absence. A create POSTs to the collection; an
    /// update or delete of a listed record goes through the guarded route with the listed version as
    /// `expected_version`. A 412 means another device wrote after the listing: the row stays queued,
    /// uncharged, and the push moves to the next row. A 401 or 403 ends the push, also uncharged.
    /// ~throttle; 429 aborts the loop; across-sync retry (5/10/30/60/300 s) → `failed` after 5 (kept).
    func push(token: String, owner: String, encrypted: (dek: Data, vault: VaultRecord)? = nil) async throws -> (pushed: Int, failed: Int) {
        var index = encrypted != nil
            ? try await client.encryptedRemoteIndex(token: token)
            : try await client.remoteIndex(token: token)
        try await raiseEditsPastFastClocks(index, owner: owner)
        let nowMs = Int(now().timeIntervalSince1970 * 1000)
        var pushed = 0, failed = 0
        var identityConfirmed = false
        var writtenThisPush: [String: String] = [:]   // taskId -> the version this push stored (F2)
        for item in try await queue.pending() where isDue(item, nowMs: nowMs) {
            try fence(owner)   // outside the item's `do`: a session that ended must not spend this item's retries
            let remote = index[item.taskId]
            if let remote, remote.clientUpdatedAt == nil, item.operation != .delete {
                try await recordFailedAttempt(item, reason: "Remote task version is missing or malformed", nowMs: nowMs)
                failed += 1; continue
            }
            if item.operation != .delete, let payload = item.payload, let stamp = stamp(of: remote),
               LWW.isRemoteNewer(stamp, than: payload.updatedAt) {
                try await queue.remove(id: item.id); continue
            }
            if item.operation == .delete,
               isStaleDelete(item, remote: stamp(of: remote),
                             ignoringArchivedVersion: isOwnWrite(item, remote, writtenThisPush)) {
                try await queue.remove(id: item.id); continue
            }
            if remote == nil, !identityConfirmed {
                try await confirmIdentity(token: token, owner: owner)
                identityConfirmed = true
                try fence(owner)
            }
            let listed = remote.flatMap { entry in entry.version.map { (recordId: entry.recordId, version: $0) } }
            do {
                switch item.operation {
                case .delete:
                    if let remote {
                        if encrypted != nil {
                            try await client.deleteEncryptedTaskGuarded(recordId: remote.recordId, expectedVersion: remote.version ?? "", token: token)
                        } else {
                            try await client.deleteTaskGuarded(recordId: remote.recordId, expectedVersion: remote.version ?? "", token: token)
                        }
                    }
                    index.removeValue(forKey: item.taskId)
                case .create, .update:
                    guard var payload = item.payload else { break }
                    try await resolveNotifyBefore(of: &payload, owner: owner)
                    let current = try await tasks.fetch(id: item.taskId)
                    let wire = TaskWireMapper.toWire(payload, current: current, owner: owner, deviceId: deviceId,
                                                     recordId: remote?.recordId ?? "",
                                                     defaultReminder: defaultReminder())
                    if let listed {
                        var guarded = wire
                        // CRITICAL: compute +1ms CAS bump BEFORE encrypting so AAD client_updated_at matches wire!
                        guarded.clientUpdatedAt = LWW.guardedVersion(outgoing: wire.clientUpdatedAt, expected: listed.version)
                        if let enc = encrypted {
                            let encBody = try E2EEWireMapper.encrypt(guarded, dek: enc.dek, keyVersion: enc.vault.keyVersion)
                            try await client.updateEncryptedTaskGuarded(recordId: listed.recordId, expectedVersion: listed.version,
                                                                        body: encBody, token: token)
                        } else {
                            try await client.updateTaskGuarded(recordId: listed.recordId, expectedVersion: listed.version,
                                                               record: guarded, token: token)
                        }
                        index[item.taskId] = RemoteIndexEntry(recordId: listed.recordId, version: guarded.clientUpdatedAt, deviceId: deviceId)
                        writtenThisPush[item.taskId] = guarded.clientUpdatedAt
                        if guarded.clientUpdatedAt != WireDate.format(payload.updatedAt),
                           let sent = WireDate.parse(guarded.clientUpdatedAt) {
                            try fence(owner)
                            _ = try await tasks.restampIfUnchanged(id: payload.id, from: payload.updatedAt, to: sent)
                        }
                    } else {
                        let newRecordId: String
                        if let enc = encrypted {
                            let encBody = try E2EEWireMapper.encrypt(wire, dek: enc.dek, keyVersion: enc.vault.keyVersion)
                            newRecordId = try await client.createEncryptedTask(encBody, token: token)
                        } else {
                            newRecordId = try await client.createTask(wire, token: token)
                        }
                        index[item.taskId] = RemoteIndexEntry(recordId: newRecordId, version: wire.clientUpdatedAt, deviceId: deviceId)
                        writtenThisPush[item.taskId] = wire.clientUpdatedAt
                    }
                }
                try await queue.remove(id: item.id); pushed += 1
                if throttleMs > 0 { try? await _Concurrency.Task.sleep(for: .milliseconds(throttleMs)) }
            } catch let e as PocketBaseError {
                if case .http(429, _) = e { break }                    // 429 → abort
                if case .pocketBase(429, _) = e { break }
                if encrypted != nil, Self.status(of: e) == 409 { break } // vault rotating or key_version changed → pause cleanly without spending retries
                if case .http(412, _) = e { continue }
                if case .pocketBase(412, _) = e { continue }
                if Self.endsTheRun(e) { throw e }                      // 401/403: the session is the problem, not this row
                try await recordFailedAttempt(item, reason: "\(e)", nowMs: nowMs); failed += 1
            }
        }
        return (pushed, failed)
    }

    /// A server copy stamped too far ahead never beats a queued edit, so this push writes over it. Devices
    /// that took that copy hold it at the time the server saved it (`RemoteStamp`), so the edit goes up
    /// stamped after that, or they would keep the copy it replaced. Without a usable `updated` there is no
    /// shared time to pass, and the edit goes up as it is.
    private func raiseEditsPastFastClocks(_ index: [String: RemoteIndexEntry], owner: String) async throws {
        for taskId in Set(try await queue.pending().filter { $0.operation != .delete }.map(\.taskId)) {
            guard let entry = index[taskId], let savedAt = entry.serverUpdated, stamp(of: entry)?.isTrusted == false else { continue }
            try fence(owner)
            try await queue.raiseEdits(of: taskId, past: savedAt)
        }
    }

    /// Asks the server who the token belongs to. Throws `SyncIdentityMismatch` for another account and
    /// passes a 401 or 403 through, so the caller never reads a guest's empty listing as an absence.
    /// The fresh token it returns is not kept. Android `confirmIdentity`.
    private func confirmIdentity(token: String, owner: String) async throws {
        guard try await client.authRefresh(token: token).record.id == owner else { throw SyncIdentityMismatch() }
    }

    /// D-10 rule 2: a queued payload from before the upgrade can carry a null offset. Push
    /// `payload ?? current row ?? this device's default`. When the row is null too, store the number
    /// on it with no stamp bump and nothing queued, so this device and the server agree.
    private func resolveNotifyBefore(of payload: inout Task, owner: String) async throws {
        guard payload.notifyBefore == nil else { return }
        let current = try await tasks.fetch(id: payload.id)
        let resolved = current?.notifyBefore ?? defaultReminder()
        payload.notifyBefore = resolved
        if current != nil, current?.notifyBefore == nil {
            try fence(owner)
            try await tasks.setNotifyBeforeIfNull(id: payload.id, value: resolved)   // one column, never the whole row
        }
    }

    /// F2 or F3: the listed record is a version this push wrote, or this device's own +1 ms bump. Only a
    /// delete with a listed record can be an own write; anything else is never exempt.
    private func isOwnWrite(_ item: SyncQueueItem, _ remote: RemoteIndexEntry?, _ written: [String: String]) -> Bool {
        guard item.operation == .delete, let remote, let version = remote.version else { return false }
        return written[item.taskId] == version || isOwnBump(item, remote)
    }

    /// F3: the listed record carries this device's id and exactly the +1 ms bump of the delete's archived
    /// version, which only this device's own guarded write produces. The expected string comes from the
    /// same function the push bumps with, and is compared byte for byte. Another device's edit at that
    /// stamp carries its own id, so it stays stale.
    private func isOwnBump(_ item: SyncQueueItem, _ remote: RemoteIndexEntry?) -> Bool {
        guard let payload = item.payload, let remote, remote.deviceId == deviceId, let version = remote.version else { return false }
        let archived = WireDate.format(payload.updatedAt)
        return version == LWW.guardedVersion(outgoing: archived, expected: archived)
    }

    /// A delete is stale when the remote changed after it was queued (B-42). An archive's delete also
    /// carries the task as archived, and is stale when the remote is newer than that version (B-47):
    /// archiving a stale copy must not delete the newer task. Web `isStaleDelete`, Android
    /// `remoteEditedAfterQueued` and `remoteEditedAfterArchive`. A remote with no usable version is never
    /// stale, because there is no stamp to judge (R15). The delete is sent, and F2 and F3 don't apply.
    private func isStaleDelete(_ item: SyncQueueItem, remote: RemoteStamp?, ignoringArchivedVersion: Bool = false) -> Bool {
        guard let remote else { return false }
        let queuedAt = Date(timeIntervalSince1970: Double(item.timestamp) / 1000)
        if LWW.isRemoteNewer(remote, than: queuedAt) { return true }
        guard !ignoringArchivedVersion, let archived = item.payload else { return false }
        return LWW.isRemoteNewer(remote, than: archived.updatedAt)
    }

    /// Spend one retry on `item`: kept `.pending` for the next due sync, `.failed` after 5 (kept).
    private func recordFailedAttempt(_ item: SyncQueueItem, reason: String, nowMs: Int) async throws {
        var f = item; f.retryCount += 1; f.lastAttemptAt = nowMs; f.lastError = String(reason.prefix(200))
        if f.retryCount >= 5 { f.status = .failed; f.failedAt = nowMs }
        try await queue.update(f)
    }

    /// §7.4 step 5 (destructive — runs LAST, over a FRESH post-push remote index). Three verdicts
    /// for a local ACTIVE task the server no longer lists (B-07; web `classifyRemoteDeletion`,
    /// Android `reconcileDeletions`): a pending row PROTECTS it, because a push will still try;
    /// only failed rows ABANDON it to Trash, because its content never reached the server; no
    /// rows APPLY the remote delete locally. `fetchAll()` is the active table only. The queue is
    /// read AFTER `fetchAll`: TaskStore saves a task and its queue row in one write, so any task in the
    /// snapshot already has its protection visible to this later read (Fix E). The index fails closed
    /// (parity S10): an incomplete or unidentifiable listing throws before anything is deleted,
    /// instead of reading a record it couldn't decode as deleted on the server.
    func reconcileDeletions(token: String, owner: String, encrypted: Bool = false) async throws -> Int {
        let remoteIds = encrypted
            ? Set(try await client.encryptedRemoteIndex(token: token).keys)
            : Set(try await client.remoteIndex(token: token).keys)
        let snapshot = try await tasks.fetchAll()
        let rows = try await queue.all()
        let queuedIds = Set(rows.map(\.taskId))
        let pendingIds = Set(rows.filter { $0.status == .pending }.map(\.taskId))
        let unprotected = snapshot.filter { !remoteIds.contains($0.id) && !pendingIds.contains($0.id) }
        if unprotected.isEmpty { return 0 }
        // The list rule filters rows, so a token the server rejects lists as 200 with zero items, just
        // like an empty account. Only auth-refresh tells them apart. Any failure throws before a delete.
        // The fresh token it returns is not kept. Android `confirmIdentity`.
        try await confirmIdentity(token: token, owner: owner)
        var deleted = 0
        for task in unprotected {
            try fence(owner)
            if queuedIds.contains(task.id) {
                guard try await tombstones.abandonToTrash(id: task.id, at: now()) else { continue }
            } else {
                try await tasks.delete(id: task.id)
            }
            // Cancel here, not in the app's debounced resync: a background refresh can end before
            // that runs, and the OS fires a pending reminder while the app is suspended.
            await reminders.cancel(taskID: task.id)
            deleted += 1
        }
        return deleted
    }

    /// Reset every `.failed` queue item to `.pending` (fresh retry budget) so the next push drains
    /// it. Without this, `.failed` is a terminal state and the affected edits never leave the device.
    func requeueFailed(owner: String? = nil) async throws {
        for item in try await queue.all() where item.status == .failed {
            try fence(owner)
            var revived = item
            revived.status = .pending; revived.retryCount = 0
            revived.lastAttemptAt = nil; revived.failedAt = nil
            try await queue.update(revived)
        }
    }

    /// Clear the pull cursor (sign-out) so the next sign-in re-seeds + full-pulls. Local tasks are
    /// NOT wiped (offline-first). A sign-out the user chose also spends an ended session's notice.
    public func resetCursor() { cursor.clear(); cursor.clearSessionEnded() }

    /// Single-flight bidirectional sync (§7.4–7.7). A concurrent trigger is DROPPED (`skipped`),
    /// not queued. Sequence: token → seed-if-first → pull → push → deletion-reconcile → advance cursor.
    public func sync(trigger: SyncTrigger) async -> SyncResult {
        guard !isSyncing else { return SyncResult(skipped: true) }
        isSyncing = true
        defer { isSyncing = false }

        var result = SyncResult()
        let token: String
        do {
            guard let t = try await tokenProvider() else {
                result.notSignedIn = true
                noteEndedSession(into: &result)   // another caller's token read may have met the refusal
                return result
            }
            token = t
        } catch {
            // A throwing provider is NOT "signed out" — a session exists but couldn't be validated
            // (expired + refresh unavailable). Surface it; a silent no-op hides a dead session.
            result.error = String("\(error)".prefix(200))
            noteEndedSession(into: &result)
            return result
        }

        guard let owner = JWT.userId(token) else {
            result.error = "Could not derive owner from auth token"   // malformed token → fail fast (don't push owner:"")
            return result
        }
        guard accountAccepted(owner) else { return Self.heldForAccountChoice }
        let start = now()
        do {
            cursor.clearSessionEnded()                                              // a session exists, so an ended one's notice is spent
            cursor.adopt(owner: owner)                                              // another account's cursor is forgotten first
            let mode = try await resolveSyncMode(token: token, owner: owner)
            if case .paused(let status) = mode {
                result.e2eePaused = status
                return result
            }
            let encTuple: (dek: Data, vault: VaultRecord)? = if case .encrypted(let dek, let vault) = mode { (dek, vault) } else { nil }
            try await dropSignedOutDeletesIfOwed()                                  // resurrect on sight: before anything else
            let hasCursor = encTuple != nil ? (cursor.loadEncrypted() != nil) : (cursor.load() != nil)
            if !hasCursor { try await seedExistingTasks(owner: owner) }             // first-sync seed BEFORE pull/reconcile
            let reviveAfterUnlock = encTuple != nil && wasE2EEPaused
            if reviveAfterUnlock { wasE2EEPaused = false }
            switch trigger {
            case .manual, .networkRegained, .launch, .foreground: try await requeueFailed(owner: owner)
            case .signIn, .periodic, .mutation, .background:
                if reviveAfterUnlock { try await requeueFailed(owner: owner) }
            }
            let backfill = cursor.needsBackfill()
            let loadedCursor = encTuple != nil ? cursor.loadEncrypted() : cursor.load()
            let since = backfill ? Self.epoch : (loadedCursor ?? Self.epoch)
            let (pulled, conflicts, maxApplied) = try await pull(token: token, since: since,
                                                                 backfillingFrom: backfill ? cursor.storedVersion() : nil,
                                                                 owner: owner,
                                                                 encryptedDek: encTuple?.dek)
            try fence(owner)
            result.pulled = pulled
            do {
                result.pulled += try await resurrectOnSight(token: token, owner: owner, encryptedDek: encTuple?.dek)
            } catch where !Self.endsTheRun(error) {
                Self.log.error("Resurrect on sight failed, ids kept for the next run: \(String(describing: type(of: error)), privacy: .public) \(String(describing: error))")
            }
            let (pushed, failed) = try await push(token: token, owner: owner, encrypted: encTuple)
            result.pushed = pushed; result.failed = failed
            result.deleted = try await reconcileDeletions(token: token, owner: owner, encrypted: encTuple != nil)
            try fence(owner)                                               // sign-out cleared the cursor; keep it clear
            if encTuple != nil {
                cursor.advanceEncrypted(maxApplied: maxApplied)
            } else {
                cursor.advance(maxApplied: maxApplied)
            }
            if backfill { cursor.markBackfilled() }
            await record(trigger: trigger, result: result, conflicts: conflicts, start: start)
        } catch is StaleSyncSession {
            result.notSignedIn = true   // the session ended, so there's no sync outcome to report or record
        } catch {
            endSessionIfRefused(error, token: token, into: &result)
            if !result.sessionRejected, sessionChanged(from: owner) {
                result.notSignedIn = true   // refused because the user signed out: the same as StaleSyncSession
                return result
            }
            result.error = String("\(error)".prefix(200))
            await record(trigger: trigger, result: result, conflicts: 0, start: start)
        }
        return result
    }

    /// Push-only fast path for the debounced post-mutation trigger (§7.6): drains the queue with the
    /// same LWW-guard / throttle / 429-abort / across-sync-retry as `sync()`, but does NOT pull or
    /// reconcile. Shares the single-flight flag (a concurrent full `sync()` drops it). Records history.
    /// While a backfill is due it runs the full `sync()` instead: a push before that pull would send
    /// rows it hasn't repaired yet (C4-2).
    public func pushNow(trigger: SyncTrigger = .mutation) async -> SyncResult {
        if cursor.needsBackfill() { return await sync(trigger: trigger) }
        return await drain(suppressPull: false, trigger: trigger)
    }

    /// Shared single-flight queue-drain (token → owner → push → record). `suppressPull` holds the
    /// §3.4 gate for the duration so a concurrent `sync()`'s pull can't interleave (import-replace).
    private func drain(suppressPull: Bool, trigger: SyncTrigger) async -> SyncResult {
        guard !isSyncing else { return SyncResult(skipped: true) }
        isSyncing = true; isErasing = suppressPull
        defer { isSyncing = false; isErasing = false }
        var result = SyncResult()
        let token: String
        do {
            guard let t = try await tokenProvider() else {
                result.notSignedIn = true
                noteEndedSession(into: &result)   // as in sync()
                return result
            }
            token = t
        } catch {
            result.error = String("\(error)".prefix(200))   // dead session ≠ signed out (see sync())
            noteEndedSession(into: &result)
            return result
        }
        guard let owner = JWT.userId(token) else {
            result.error = "Could not derive owner from auth token"; return result
        }
        guard accountAccepted(owner) else { return Self.heldForAccountChoice }
        let start = now()
        do {
            cursor.clearSessionEnded()               // as in sync()
            cursor.adopt(owner: owner)               // as in sync(): the drop below decides by the cursor
            let mode = try await resolveSyncMode(token: token, owner: owner)
            if case .paused(let status) = mode {
                result.e2eePaused = status
                return result
            }
            let encTuple: (dek: Data, vault: VaultRecord)? = if case .encrypted(let dek, let vault) = mode { (dek, vault) } else { nil }
            try await dropSignedOutDeletesIfOwed()   // a push-only drain may be the first run after sign-in
            let (pushed, failed) = try await push(token: token, owner: owner, encrypted: encTuple)
            result.pushed = pushed; result.failed = failed
            await record(trigger: trigger, result: result, conflicts: 0, start: start)
        } catch is StaleSyncSession {
            result.notSignedIn = true   // see sync()
        } catch {
            endSessionIfRefused(error, token: token, into: &result)
            if !result.sessionRejected, sessionChanged(from: owner) {
                result.notSignedIn = true   // refused because the user signed out: the same as StaleSyncSession
                return result
            }
            result.error = String("\(error)".prefix(200))
            await record(trigger: trigger, result: result, conflicts: 0, start: start)
        }
        return result
    }

    // MARK: Destructive ops (§3.4)

    /// Erase-all remote wipe: with pull suppressed, AUTHORITATIVELY delete every remote record from a
    /// fresh index, then clear the local queue so no stale pending op can resurrect a task after the
    /// App wipes local. Direct deletes (not via the queue) avoid a create-then-delete orphan race and
    /// give an honest success/failure the caller checks BEFORE clearing local. Signed-out → no-op.
    /// A refused token lists as an empty account, so the token is confirmed before the listing is
    /// trusted (docs/2026-12-19-guest-listing.md).
    public func eraseAllRemote() async -> SyncResult {
        guard !isSyncing else { return SyncResult(skipped: true) }
        isSyncing = true; isErasing = true
        defer { isSyncing = false; isErasing = false }
        var result = SyncResult()
        let token: String
        do {
            guard let t = try await tokenProvider() else { result.notSignedIn = true; return result }
            token = t
        } catch {
            // CRITICAL distinction: nil = genuinely signed out (caller may erase local-only);
            // a throw = a session EXISTS but can't be validated — report an error so the caller
            // refuses the local wipe (otherwise "erase everywhere" would wipe local, report
            // success, and leave every task alive on the server).
            result.error = String("\(error)".prefix(200))
            return result
        }
        guard let owner = JWT.userId(token) else {
            result.error = "Could not derive owner from auth token"; return result
        }
        // Held as an error, never as "not signed in": the App wipes the device on that answer, and
        // account deletion reads it as an account with nothing to erase.
        guard accountAccepted(owner) else {
            result.awaitingAccountChoice = true
            result.error = "This account isn't accepted for this device's tasks yet"
            return result
        }
        let start = now()
        do {
            let mode = try await resolveSyncMode(token: token, owner: owner)
            switch mode {
            case .paused(let status):
                result.e2eePaused = status
                result.error = status.pausedMessage ?? "Unlock your encryption vault before erasing synced data."
                await record(trigger: .manual, result: result, conflicts: 0, start: start)
                return result
            case .encrypted:
                try await confirmIdentity(token: token, owner: owner)
                try await client.eraseAllEncryptedTasks(token: token)
                for item in try await queue.all() { try await queue.remove(id: item.id) }
                await record(trigger: .manual, result: result, conflicts: 0, start: start)
                return result
            case .plaintext:
                break
            }
            let index = try await client.remoteIndex(token: token)
            // A refused token lists as an empty account, and the App wipes the device on a clean
            // result. Only auth-refresh tells the two apart, so it's asked before the listing is
            // trusted and before the first delete.
            try await confirmIdentity(token: token, owner: owner)
            for (_, ref) in index {
                try await client.deleteTask(recordId: ref.recordId, token: token)
                result.pushed += 1
                if throttleMs > 0 { try? await _Concurrency.Task.sleep(for: .milliseconds(throttleMs)) }
            }
            // Full wipe → no pending op should survive (they'd recreate/clobber). Clear the queue only
            // after every remote delete succeeded; a partial failure throws first → queue intact → retry.
            for item in try await queue.all() { try await queue.remove(id: item.id) }
            await record(trigger: .manual, result: result, conflicts: 0, start: start)
        } catch {
            result.error = String("\(error)".prefix(200))
            await record(trigger: .manual, result: result, conflicts: 0, start: start)
        }
        return result
    }

    /// Drain pending deletes (from a destructive import-replace) with pull suppressed. The deletes
    /// were already enqueued by `TaskStore.importTasks(replace)`; this just pushes them safely.
    public func flushDeletes() async -> SyncResult {
        await drain(suppressPull: true, trigger: .manual)
    }

    /// Test seam (§3.4): set the pull-suppression gate directly so the suppression is unit-testable.
    func setErasing(_ value: Bool) { isErasing = value }

    // MARK: Realtime (§7.6)

    /// Apply one realtime (SSE) message. Same rules as pull: write via the repo directly (no enqueue,
    /// no re-stamp), LWW vs local, device-local preserved by the mapper merge. Enforces the owner check;
    /// echo-filters our own `device_id` on create/update (a DELETE event carries the last *writer's*
    /// device_id, not the deleter's, so it must NOT be echo-filtered). A create/update is skipped when a
    /// local `.delete` is pending (don't resurrect a just-deleted task); a delete is skipped when ANY op
    /// is pending for that task (queue-aware, like reconcile). Malformed/task_id-less payloads are
    /// skipped (the cadence safety-net reconciles).
    public func applyRealtime(rawData: String, encrypted: Bool = false) async {
        guard let data = rawData.data(using: .utf8) else { return }
        let action: RealtimeEvent.Action
        let record: PocketBaseTaskRecord

        if encrypted {
            guard let encEvent = try? JSONDecoder().decode(EncryptedRealtimeEvent.self, from: data),
                  let encRecord = encEvent.record else { return }
            action = encEvent.action
            if action == .delete {
                record = PocketBaseTaskRecord(
                    id: encRecord.id, taskId: encRecord.taskId, owner: encRecord.owner,
                    title: "", description: "", urgent: false, important: false, quadrant: "",
                    dueDate: "", completed: false, completedAt: "", recurrence: "none",
                    tags: [], subtasks: [], dependencies: [], notificationEnabled: true,
                    notificationSent: false, notifyBefore: 0, lastNotificationAt: "",
                    estimatedMinutes: nil, timeSpent: 0, timeEntries: [], snoozedUntil: "",
                    clientUpdatedAt: encRecord.clientUpdatedAt, clientCreatedAt: encRecord.created,
                    deviceId: encRecord.deviceId, updated: encRecord.updated
                )
            } else {
                guard let owner = sessionOwner() ?? (encRecord.owner.isEmpty ? nil : encRecord.owner),
                      let storedKey = e2eeKeyStore?.load(for: owner),
                      let dek = try? storedKey.dekBytes(),
                      let decrypted = try? E2EEWireMapper.decrypt(encRecord, dek: dek) else { return }
                record = decrypted
            }
        } else {
            // While an account has E2EE active or paused, ignore legacy plaintext `tasks` realtime events.
            if let status = lastE2EEStatus, status.isEncryptedActive || status.isSyncPaused { return }
            guard let event = try? JSONDecoder().decode(RealtimeEvent.self, from: data),
                  let plain = event.record else { return }
            action = event.action
            record = plain
        }

        let sessionAtStart = sessionOwner()
        if fenced && sessionAtStart == nil { return }
        if let sessionAtStart, !accountAccepted(sessionAtStart) { return }
        if !record.owner.isEmpty {
            guard let token = try? await tokenProvider(),
                  let owner = JWT.userId(token),
                  record.owner == owner
            else { return }       // fail closed when the event has an owner we cannot validate
        }
        switch action {
        case .create, .update:
            if !record.deviceId.isEmpty && record.deviceId == deviceId { return }   // echo-filter own writes
            guard let stamp = stamp(of: record) else { return }
            while (try? await landEvent(record, stamp: stamp, owner: sessionAtStart)) == .rowChanged {}
        case .delete:
            let pending = (try? await queue.all()) ?? []
            if pending.contains(where: { $0.taskId == record.taskId }) { return }   // queue-aware
            guard (try? await tasks.fetch(id: record.taskId)) != nil else { return }
            guard (try? fence(sessionAtStart)) != nil else { return }
            try? await tasks.delete(id: record.taskId)
        }
    }

    private enum EventLanding { case done, rowChanged }

    /// Judges one create or update event against the queue and the row, and saves it if it wins.
    private func landEvent(_ record: PocketBaseTaskRecord, stamp: RemoteStamp, owner: String?) async throws -> EventLanding {
        let pending = (try? await queue.all()) ?? []
        // Don't resurrect a task the user just deleted locally (its .delete is queued, not yet pushed).
        if pending.contains(where: { $0.taskId == record.taskId && $0.operation == .delete }) { return .done }
        if !stamp.isTrusted, pending.contains(where: { isQueuedWrite($0, for: record) }) { return .done }
        // A failed read of the row, the archive, or the trash throws and skips the event (fail closed).
        let local = try await tasks.fetch(id: record.taskId)
        if local == nil, try await applyOverTombstone(record, stamp: stamp, owner: owner) != .noTombstone { return .done }
        guard LWW.resolve(localUpdatedAt: local?.updatedAt, remoteClientUpdatedAt: stamp.at) == .takeRemote else { return .done }
        var incoming = TaskWireMapper.toDomain(record, mergingInto: local)
        incoming.updatedAt = stamp.at
        try fence(owner)
        return try await tasks.upsertIfUnchanged(incoming, since: local?.updatedAt) ? .done : .rowChanged
    }

    // MARK: Tombstones (parity S9)

    private enum TombstoneLanding { case noTombstone, suppressed, resurrected }

    /// A remote copy of a task with no live row here. If the task was archived or trashed on this
    /// device, the archive or delete stands unless the remote edit is strictly newer (web
    /// `isRemoteNewerThanArchive`, Android `resolveTombstone`), and a far-future stamp never is.
    /// A queued delete that push will still send wins even then: bringing the row back would let
    /// that delete, then reconcile, remove the task and its copy here for good. A stale one doesn't.
    /// Push drops it, so suppressing this record would strand the task here once the cursor moves on.
    private func applyOverTombstone(_ record: PocketBaseTaskRecord, stamp: RemoteStamp, owner: String?) async throws -> TombstoneLanding {
        guard let buriedAt = try await tombstones.tombstoneDate(id: record.taskId) else { return .noTombstone }
        guard LWW.isRemoteNewer(stamp, than: buriedAt) else { return .suppressed }
        let queued = try await queue.all()
        let deleteWillLand = queued.contains {
            $0.taskId == record.taskId && $0.operation == .delete && !isStaleDelete($0, remote: stamp)
        }
        if deleteWillLand { return .suppressed }
        // Merge into the buried row, as every other way a task comes back does, so this device's own
        // fields survive: rich time entries, `parentTaskId`, and reminder state (S-IOS-02).
        let incoming = TaskWireMapper.toDomain(record, mergingInto: try await tombstones.buriedTask(id: record.taskId))
        try fence(owner)
        try await tombstones.resurrect(incoming)
        return .resurrected
    }

    // MARK: Resurrect on sight (spec-resurrect-on-sight.md)

    /// Called as the user starts signing in, before the token exists. The next engine run, a sync or a
    /// push-only drain, then drops the deletes queued while signed out before anything else. Marking
    /// it here rather than at the sign-in moment closes every window between the token landing and the
    /// drop: a debounced push, a foreground sync as OAuth returns, or a background refresh.
    /// `previousOwner` is the account the app last signed in as. A cursor an older build left with
    /// no owner takes it here, for the same reason: before any run can read that cursor.
    public func beginSignIn(previousOwner: String? = nil) {
        if let previousOwner { cursor.claimIfUnstamped(for: previousOwner) }
        cursor.markSignInDropOwed()
    }

    /// The first run after `beginSignIn`, inside the single-flight, before the seed, pull, or push.
    /// The mark clears only once the drop succeeds, so a failed queue read tries again next run.
    private func dropSignedOutDeletesIfOwed() async throws {
        guard cursor.signInDropOwed() else { return }
        try await dropSignedOutDeletes()
        cursor.clearSignInDropOwed()
    }

    /// The sign-in moment (section 5): a delete still queued when a session starts never reaches the
    /// server. A Trash or Replace delete carries no payload, and its task is remembered so it comes
    /// back when the account lists it. An archive's delete carries the task and is dropped without
    /// being remembered, so the archive stands (rule 6). Runs only with a nil cursor, meaning a
    /// sign-out, a device that never synced, or a cursor `adopt` forgot because another account
    /// signed in. A rejected token keeps the cursor, so the same account's re-sign-in after one
    /// drops nothing and its deletes still push (section 7). It runs once per sign-in,
    /// never per sync, so a failed first sync can't swallow a delete made while signed in.
    func dropSignedOutDeletes() async throws {
        guard cursor.load() == nil else { return }
        let deletes = try await queue.all().filter { $0.operation == .delete }
        cursor.rememberDeletes(deletes.filter { $0.payload == nil }.map(\.taskId))
        for item in deletes { try await queue.remove(id: item.id) }
    }

    /// After the pull, before the push (rules 3 to 5): one complete listing with the owner
    /// confirmed, then each remembered task it lists comes back here. Every remembered id is then
    /// forgotten except one still waiting on this device (`waitsForThisDevice`).
    /// A throw forgets nothing, so a dead session or an incomplete listing tries again next run.
    func resurrectOnSight(token: String, owner: String, encryptedDek: Data? = nil) async throws -> Int {
        let remembered = cursor.rememberedDeletes()
        guard !remembered.isEmpty else { return 0 }
        let listing: [PocketBaseTaskRecord]
        if let dek = encryptedDek {
            let encrypted = try await client.listEveryEncryptedTask(token: token)
            // Fail closed: if any row cannot be decrypted, throw BEFORE forgetting remembered ids!
            listing = try encrypted.map { try E2EEWireMapper.decrypt($0, dek: dek) }
        } else {
            listing = try await client.listEveryTask(token: token)
        }
        // A rejected token lists as an empty account; only auth-refresh tells them apart.
        try await confirmIdentity(token: token, owner: owner)
        var waiting = Set<String>()
        var brought = 0
        for record in listing where remembered.contains(record.taskId) {
            guard let stamp = stamp(of: record) else { continue }
            if try await waitsForThisDevice(record, stamp: stamp) {
                waiting.insert(record.taskId)
                continue
            }
            if try await bringBack(record, stamp: stamp, owner: owner) { brought += 1 }
        }
        try fence(owner)
        // Forget from the snapshot taken above, not the stored list: a sign-in during the awaits
        // may have remembered another id, and this run never looked for it.
        cursor.forgetRememberedDeletes(remembered.subtracting(waiting))
        return brought
    }

    // MARK: Rejected session (docs/2026-12-19-rejected-session.md)

    private static func status(of error: Error) -> Int? {
        switch error {
        case PocketBaseError.http(let status, _), PocketBaseError.pocketBase(let status, _): status
        default: nil
        }
    }

    /// A 401 is the server refusing this run's token, so the session is over. Only that token is
    /// forgotten: the cursor, the queue, and the tasks wait for the next sign-in. A 403 isn't read
    /// this way. It more likely comes from something in front of the server (web `isSessionRefusal`).
    ///
    /// `AuthService` writes the mark as it forgets the token, and only then. A sign-in that landed
    /// while the request was out stored a newer token, and a sign-out emptied the store. Neither
    /// is a session the server ended, so neither is marked.
    private func endSessionIfRefused(_ error: Error, token: String, into result: inout SyncResult) {
        guard Self.status(of: error) == 401 else { return }
        // Wipe unlocked DEK on 401 session refusal while preserving the TOFU pin.
        e2eeKeyStore?.clear()
        forgetRefusedToken(token)
        noteEndedSession(into: &result)
    }

    /// Tell the caller when the server has ended the session and nobody has signed in since. Any
    /// token read can be the one that meets the refusal: this run's, the realtime connection's, or
    /// a health read's. So a run that finds no token reports it as well.
    private func noteEndedSession(into result: inout SyncResult) {
        if rawToken() == nil, cursor.sessionEnded() { result.sessionRejected = true }
    }

    /// A step error that must still stop the run before the push: an ended session, a token confirmed
    /// for another account, or one the server rejects (401 or 403, read as `AccountDeleter` reads
    /// them). A rejected token lists as an empty account, so the step's auth-refresh is the first to
    /// see it, and the push's own identity check would see it again.
    private static func endsTheRun(_ error: Error) -> Bool {
        switch error {
        case is StaleSyncSession, is SyncIdentityMismatch: true
        case PocketBaseError.http(let status, _), PocketBaseError.pocketBase(let status, _): status == 401 || status == 403
        default: false
        }
    }

    /// This device still has its own word on the task, so its id waits for a later run: a far-future
    /// server copy held off for a queued write, which the push heals first, or a delete queued since
    /// the id was remembered, which is the user's latest act and will still push (rule 3). A failed
    /// delete counts, because `requeueFailed` re-arms it. So does a stale one, which the push drops:
    /// its server copy is newer than the Trash row, so the pull brings that task back instead.
    private func waitsForThisDevice(_ record: PocketBaseTaskRecord, stamp: RemoteStamp) async throws -> Bool {
        if try await hasQueuedWriteHoldingOff(record, stamp: stamp) { return true }
        return try await queue.all().contains { $0.taskId == record.taskId && $0.operation == .delete }
    }

    /// One remembered task the account lists. A Trash row newer than the server's copy holds an edit
    /// made while signed out, and Trash took that edit off the queue. So the Trash row comes back and its
    /// update goes up, as on Android (R25). One write does both, so the task is never live without that
    /// update (Fix E), and it brings nothing back if the user removed the task after the read here.
    /// Any other Trash row goes, and the server copy becomes active.
    /// An active copy here, restored while signed out or brought back by the pull, takes the server's
    /// only when it is strictly newer. An archive row stays archived (section 8, reading 2): the archive
    /// was the user's last act here.
    private func bringBack(_ record: PocketBaseTaskRecord, stamp: RemoteStamp, owner: String) async throws -> Bool {
        let local = try await tasks.fetch(id: record.taskId)
        if local == nil, try await tombstones.isArchived(id: record.taskId) { return false }
        if let local, LWW.resolve(localUpdatedAt: local.updatedAt, remoteClientUpdatedAt: stamp.at) != .takeRemote {
            return false
        }
        let buried = local == nil ? try await tombstones.buriedTask(id: record.taskId) : nil
        // Only a strictly newer Trash row wins. A tie resolves to `.noOp` and takes the merge below, the
        // same way a tie leaves an active row alone.
        if let buried, LWW.resolve(localUpdatedAt: buried.updatedAt, remoteClientUpdatedAt: stamp.at) == .keepLocal {
            let item = SyncQueueItem(id: UUID().uuidString, taskId: buried.id, operation: .update,
                                     timestamp: Int(now().timeIntervalSince1970 * 1000), payload: buried)
            try fence(owner)
            return try await tombstones.resurrectFromTrash(buried, queueing: item)
        }
        // A buried row merges the server copy the way an active row does, as web does, so its rich
        // time entries and this device's reminder state survive instead of a rebuild from the wire.
        var incoming = TaskWireMapper.toDomain(record, mergingInto: local ?? buried)
        incoming.updatedAt = stamp.at
        try fence(owner)
        if buried != nil {
            try await tombstones.resurrect(incoming)
        } else if try await !tasks.upsertIfUnchanged(incoming, since: local?.updatedAt) {
            return try await bringBack(record, stamp: stamp, owner: owner)   // an edit landed since the read
        }
        return true
    }

    // MARK: History (§7.7)

    /// Map a trigger to history's user/auto axis. Only explicit Sync-Now / pull-to-refresh is "user".
    private func triggeredBy(_ trigger: SyncTrigger) -> SyncHistoryEntry.TriggeredBy {
        trigger == .manual ? .user : .auto
    }

    /// Build + persist one history entry for a completed attempt. Status precedence: error > partial
    /// (some pushes failed) > success. `conflictsResolved` is recorded as an informational count of
    /// remote updates LWW applied over an existing local copy — a routine multi-device pull, NOT an
    /// error condition, so it does not downgrade an otherwise-clean sync away from `.success`.
    private func record(trigger: SyncTrigger, result: SyncResult, conflicts: Int, start: Date) async {
        let end = now()
        let status: SyncHistoryEntry.Status =
            result.error != nil ? .error :
            result.failed > 0   ? .partial : .success
        let entry = SyncHistoryEntry(
            id: UUID().uuidString,
            timestamp: Int(end.timeIntervalSince1970 * 1000),
            status: status, pushedCount: result.pushed, pulledCount: result.pulled,
            conflictsResolved: conflicts, failedCount: result.failed > 0 ? result.failed : nil,
            errorMessage: result.error, duration: Int(end.timeIntervalSince(start) * 1000),
            deviceId: deviceId, triggeredBy: triggeredBy(trigger))
        try? await history.insert(entry)
        try? await history.prune(keeping: 500)
    }

    /// Read passthroughs for the Sync History screen (keeps GSDSync the single sync API surface).
    public func recentHistory(limit: Int = 50) async -> [SyncHistoryEntry] {
        (try? await history.recent(limit: limit)) ?? []
    }
    public func historyStats() async -> SyncHistoryStats {
        (try? await history.stats()) ?? SyncHistoryStats()
    }

    // MARK: Status (§7.7)

    /// Pending push count for the status chip.
    public func pendingCount() async -> Int { (try? await queue.pending().count) ?? 0 }

    /// Every change the server doesn't have yet, for the sign-out warning. Unlike `pendingCount`, it
    /// includes the ones that failed. If a change can't be read, it counts the tasks with changes
    /// instead, because a zero would skip the warning.
    public func unsyncedCount() async -> Int {
        if let changes = try? await queue.all() { return changes.count }
        return (try? await queue.allTaskIds().count) ?? 0
    }

    /// Compute current health (§7.7) from the queue + token + reachability (the App supplies `online`).
    /// Falls back to `rawToken` when validation throws — an expired-but-present session must still
    /// surface its expiry (that's exactly the state "session expired — sign in again" describes).
    public func health(online: Bool) async -> SyncHealth {
        let items = (try? await queue.all()) ?? []
        let oldestPendingMs = items.filter { $0.status == .pending }.map(\.timestamp).min()
        let failedCount = items.filter { $0.status == .failed }.count
        let token = ((try? await tokenProvider()).flatMap { $0 }) ?? rawToken()
        let expiry = token.flatMap { JWT.expiry($0) }
        return SyncHealth.evaluate(oldestPendingMs: oldestPendingMs, failedCount: failedCount,
                                   tokenExpiry: expiry, online: online, now: now(),
                                   sessionEnded: token == nil && cursor.sessionEnded(),
                                   e2eePausedMessage: lastE2EEStatus?.pausedMessage)
    }

    /// The server ended the last session and nobody has signed in since. The App asks at launch,
    /// when no token is left to start a sync that would say so.
    public func sessionEnded() -> Bool {
        rawToken() == nil && cursor.sessionEnded()
    }
}
