import Foundation
import GRDB
import GSDModel

/// Async persistence for the push queue (§7.5). Holds NO business rules. Built in 5a; WIRED to
/// `TaskStore` mutations in 5c. `pending()` returns only `.pending` items (the push loop drains
/// these); `.failed` items stay in the table for manual retry and are surfaced separately later.
public protocol SyncQueueRepository: Sendable {
    func enqueue(_ item: SyncQueueItem) async throws
    func pending() async throws -> [SyncQueueItem]     // status == .pending, ordered by timestamp asc
    /// Rewrites an existing row. A row that has been removed stays removed: a push that read its queue
    /// before an archive or Trash cleared a task's writes must not put one back by recording a failure.
    func update(_ item: SyncQueueItem) async throws
    func remove(id: String) async throws
    /// Queues a task's delete and removes that task's create and update rows in one write, so a failure
    /// leaves neither half behind. Every conformer implements it; none may fall back to two writes.
    func enqueueClearingWrites(_ item: SyncQueueItem) async throws
    /// Saves `item` only if its task still exists, checked in the same write. Returns whether it saved.
    /// The first-sync seed uses it so a task archived or trashed after the seed read its list gets no
    /// update queued behind that delete. Every conformer implements the check and the insert as one step.
    func enqueueIfLive(_ item: SyncQueueItem) async throws -> Bool
    /// Stamps a task's queued creates and updates after `stamp`, a millisecond apart and oldest first, and
    /// gives its row the new stamp of the edit it shows. An edit already stamped later keeps its stamp. When
    /// the row is newer than the last edit, that edit already lost to it, so it carries the row's copy from
    /// here on, or the new stamp would bring the loser back. All of it is one write: if only the first edit
    /// moved, the second would look older once the first was sent.
    func raiseEdits(of taskId: String, past stamp: Date) async throws
    func allTaskIds() async throws -> Set<String>      // pending + failed
    func all() async throws -> [SyncQueueItem]          // every item (pending + failed), timestamp asc — health checks (5d)
}

public final class GRDBSyncQueueRepository: SyncQueueRepository {
    private let dbWriter: any DatabaseWriter

    public init(_ database: AppDatabase) {
        self.dbWriter = database.writer
    }

    public func enqueue(_ item: SyncQueueItem) async throws {
        let record = try SyncQueueRecord(item)
        try await dbWriter.write { db in try record.save(db) }
    }

    public func pending() async throws -> [SyncQueueItem] {
        try await dbWriter.read { db in
            try SyncQueueRecord
                .filter(Column("status") == SyncQueueItem.Status.pending.rawValue)
                .order(Column("timestamp"))
                .fetchAll(db)
                .map { try $0.toDomain() }
        }
    }

    public func update(_ item: SyncQueueItem) async throws {
        let record = try SyncQueueRecord(item)
        try await dbWriter.write { db in
            do { try record.update(db) } catch PersistenceError.recordNotFound { }   // removed since the caller read it
        }
    }

    public func enqueueClearingWrites(_ item: SyncQueueItem) async throws {
        let record = try SyncQueueRecord(item)
        try await dbWriter.write { db in
            try record.save(db)
            _ = try SyncQueueRecord.writes(of: [item.taskId]).deleteAll(db)
        }
    }

    public func enqueueIfLive(_ item: SyncQueueItem) async throws -> Bool {
        let record = try SyncQueueRecord(item)
        return try await dbWriter.write { db in
            guard try TaskRecord.exists(db, key: item.taskId) else { return false }
            try record.save(db)
            return true
        }
    }

    public func raiseEdits(of taskId: String, past stamp: Date) async throws {
        try await dbWriter.write { db in
            let row = try TaskRecord.fetchOne(db, key: taskId)?.toDomain()
            var edits = try SyncQueueRecord.writes(of: [taskId]).fetchAll(db).map { try $0.toDomain() }
                .sorted { ($0.timestamp, $0.payload?.updatedAt ?? .distantPast) < ($1.timestamp, $1.payload?.updatedAt ?? .distantPast) }
            if let row, let newest = edits.last?.payload, Self.ms(row.updatedAt) > Self.ms(newest.updatedAt) {
                edits[edits.count - 1].payload = row
            }
            var last = stamp
            for var edit in edits {
                guard let old = edit.payload?.updatedAt else { continue }
                last = max(old, last.addingTimeInterval(0.001))
                edit.payload?.updatedAt = last
                try SyncQueueRecord(edit).update(db)
                if let row, Self.ms(row.updatedAt) == Self.ms(old) {
                    try db.execute(sql: "UPDATE tasks SET updatedAt = ? WHERE id = ?", arguments: [last, taskId])
                }
            }
        }
    }

    // Rounds, as `GRDBTaskRepository` does: a stamp can read back a hair below its millisecond.
    private static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }

    public func remove(id: String) async throws {
        try await dbWriter.write { db in _ = try SyncQueueRecord.deleteOne(db, key: id) }
    }

    public func allTaskIds() async throws -> Set<String> {
        try await dbWriter.read { db in
            Set(try SyncQueueRecord.fetchAll(db).map(\.taskId))
        }
    }

    public func all() async throws -> [SyncQueueItem] {
        try await dbWriter.read { db in
            try SyncQueueRecord.order(Column("timestamp")).fetchAll(db).map { try $0.toDomain() }
        }
    }
}

/// The default queue for `TaskStore` when no real sync is wired (mirrors `NoopReminderScheduler`). Only an
/// archive's delete goes through it. An edit queues itself in the task repository's own write.
public struct NoopSyncQueueRepository: SyncQueueRepository {
    public init() {}
    public func enqueue(_ item: SyncQueueItem) async throws {}
    public func pending() async throws -> [SyncQueueItem] { [] }
    public func update(_ item: SyncQueueItem) async throws {}
    public func enqueueClearingWrites(_ item: SyncQueueItem) async throws {}
    public func enqueueIfLive(_ item: SyncQueueItem) async throws -> Bool { false }
    public func raiseEdits(of taskId: String, past stamp: Date) async throws {}
    public func remove(id: String) async throws {}
    public func allTaskIds() async throws -> Set<String> { [] }
    public func all() async throws -> [SyncQueueItem] { [] }
}
