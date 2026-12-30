import Foundation
import GRDB
import GSDModel

/// Async persistence boundary for tasks. Holds NO business rules.
///
/// Responsibility split for `updatedAt`:
/// - The caller (Phase 1 use-case/store layer) stamps `updatedAt` on the PRIMARY
///   mutation (upsert) with its own injected clock (increment spec §3.3, product
///   spec §5.1). `upsert(_:queueing:)` moves that stamp later only when the row it
///   replaces is stamped later (`EditStamp`). The caller can't do that itself,
///   because a pulled copy can land between its read and its write.
/// - The repository stamps `updatedAt` on CASCADE SIDE-EFFECTS it originates —
///   specifically, the dependency-scrub rows produced by `delete` (§6.8). The
///   caller can't know which rows were scrubbed, so the repository owns that stamp
///   via its own injected clock (`now`).
public protocol TaskRepository: Sendable {
    func upsert(_ task: Task) async throws
    /// A local edit: saves `task` and queues it for the server, as one write. A push then never reads
    /// the queued edit beside the row it replaced, and a task is never live without its queue row. The
    /// edit is stamped after the row it replaces (`EditStamp.next`), and `makeItem` gets it with that
    /// stamp. It runs inside the write, so it only builds the item. Returns the task as saved. This writes
    /// the queue row through the task repository's own database writer, so the two must share one database,
    /// as `replaceAll(_:queueing:sparing:deletingLeftOut:)` needs too.
    @discardableResult
    func upsert(_ task: Task, queueing makeItem: @Sendable (Task) -> SyncQueueItem) async throws -> Task
    /// A remote copy: saves `task` only if the row still carries `updatedAt`, the stamp the caller judged
    /// it against, or if there is still no row when `updatedAt` is nil. Returns false and writes nothing
    /// when the row changed since, so an edit that landed after the caller's read isn't overwritten.
    func upsertIfUnchanged(_ task: Task, since updatedAt: Date?) async throws -> Bool
    func fetchAll() async throws -> [Task]
    func fetch(id: String) async throws -> Task?
    /// One write that sets only `notifyBefore`, and only where it is still null (D-10). The sync
    /// drain settles a legacy null this way, so a local write that lands in between is never
    /// reverted by a whole-row save. Touches no other column, not even `updatedAt`.
    func setNotifyBeforeIfNull(id: String, value: Int) async throws
    /// One write that sets only `updatedAt` to `to`, and only where the row's stamp still equals `from`
    /// to the millisecond. Push uses it to record the stamp a bumped write sent, so a local edit made
    /// since is never reverted. Returns whether it wrote. Touches no other column.
    func restampIfUnchanged(id: String, from: Date, to: Date) async throws -> Bool
    func delete(id: String) async throws
    /// Replace the entire task table in a single transaction: delete all rows, then insert
    /// `tasks`. Erase All Data uses it with no tasks. No dependency-scrub is needed (a full clear
    /// leaves no surviving rows that could reference a deleted id).
    func replaceAll(_ tasks: [Task]) async throws
    /// Import Replace, as one write: queue `items`, then for each task in the table that `tasks` leaves
    /// out, queue `makeDelete(id)` and remove that task's queued creates and updates, then replace the
    /// task table with `tasks`. The left-out set is read inside the write, so a task saved after the
    /// caller read the table gets its delete like the rest. A create or update left queued for a removed
    /// task would come due after its delete landed and POST the task back. `makeDelete` runs inside the
    /// write, so it only builds the item. If the write fails, the tasks and the queue stay exactly as
    /// they were. This writes the queue rows through the task repository's own database writer. The task
    /// repository and the sync queue must therefore share one database, which `App/GSDApp.swift` does.
    ///
    /// `spared` holds ids the backup lists but the importer couldn't take. Such a task isn't left out:
    /// its row and its queue rows stay exactly as they are. An id also in `tasks` is replaced as usual.
    func replaceAll(_ tasks: [Task], queueing items: [SyncQueueItem], sparing spared: Set<String>,
                    deletingLeftOut makeDelete: @Sendable (String) -> SyncQueueItem) async throws
    func observeAll() -> AsyncThrowingStream<[Task], Error>
}

public final class GRDBTaskRepository: TaskRepository {
    private let dbWriter: any DatabaseWriter
    private let now: @Sendable () -> Date
    private let observerQueue = DispatchQueue(label: "dev.vinny.gsd.task-observer")

    public init(_ database: AppDatabase, now: @escaping @Sendable () -> Date = { Date() }) {
        self.dbWriter = database.writer
        self.now = now
    }

    public func upsert(_ task: Task) async throws {
        let record = try TaskRecord(task)
        try await dbWriter.write { db in try record.save(db) }
    }

    @discardableResult
    public func upsert(_ task: Task, queueing makeItem: @Sendable (Task) -> SyncQueueItem) async throws -> Task {
        try await dbWriter.write { db in
            var edited = task
            let replaced = try TaskRecord.fetchOne(db, key: task.id)?.updatedAt
            edited.updatedAt = EditStamp.next(after: replaced, clock: task.updatedAt)
            try SyncQueueRecord(makeItem(edited)).save(db)
            try TaskRecord(edited).save(db)
            return edited
        }
    }

    public func upsertIfUnchanged(_ task: Task, since updatedAt: Date?) async throws -> Bool {
        let record = try TaskRecord(task)
        return try await dbWriter.write { db in
            let row = try TaskRecord.fetchOne(db, key: task.id)
            guard row.map({ Self.ms($0.updatedAt) }) == updatedAt.map(Self.ms) else { return false }
            try record.save(db)
            return true
        }
    }

    public func fetchAll() async throws -> [Task] {
        try await dbWriter.read { db in
            try TaskRecord.order(Column("updatedAt").desc).fetchAll(db).map { try $0.toDomain() }
        }
    }

    public func fetch(id: String) async throws -> Task? {
        try await dbWriter.read { db in
            guard let record = try TaskRecord.fetchOne(db, key: id) else { return nil }
            return try record.toDomain()
        }
    }

    public func setNotifyBeforeIfNull(id: String, value: Int) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE tasks SET notifyBefore = ? WHERE id = ? AND notifyBefore IS NULL",
                           arguments: [value, id])
        }
    }

    public func restampIfUnchanged(id: String, from: Date, to: Date) async throws -> Bool {
        try await dbWriter.write { db in
            guard let record = try TaskRecord.fetchOne(db, key: id),
                  Self.ms(record.updatedAt) == Self.ms(from) else { return false }
            try db.execute(sql: "UPDATE tasks SET updatedAt = ? WHERE id = ?", arguments: [to, id])
            return true
        }
    }

    // Rounds, not truncates: GRDB's .datetime and the queue's JSON both round to the millisecond, and their read-back Dates differ below it.
    private static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }

    public func delete(id: String) async throws {
        let scrubTimestamp = now()
        try await dbWriter.write { db in
            // O(n) scrub: scans every row to strip the deleted id from `dependencies`.
            // This relies on every row's `dependencies` being well-formed JSON (guaranteed
            // by the NOT NULL DEFAULT '[]' column constraint + all writes going through
            // TaskRecord). A malformed row would throw here and abort the whole transaction.
            // YAGNI: a targeted index-based approach is not worth the added complexity yet.
            //
            // `updatedAt` is stamped here (via injected clock) because this repository
            // originates the scrub — the caller can't know which rows were affected.
            for var record in try TaskRecord.fetchAll(db) where record.id != id {
                var deps = try GSDJSON.value([String].self, record.dependencies)
                guard deps.contains(id) else { continue }
                deps.removeAll { $0 == id }
                record.dependencies = try GSDJSON.string(deps)
                record.updatedAt = scrubTimestamp
                try record.update(db, columns: ["dependencies", "updatedAt"])
            }
            _ = try TaskRecord.deleteOne(db, key: id)
        }
    }

    public func replaceAll(_ tasks: [Task]) async throws {
        let records = try tasks.map { try TaskRecord($0) }
        try await dbWriter.write { db in
            _ = try TaskRecord.deleteAll(db)
            for record in records { try record.insert(db) }
        }
    }

    public func replaceAll(_ tasks: [Task], queueing items: [SyncQueueItem], sparing spared: Set<String>,
                           deletingLeftOut makeDelete: @Sendable (String) -> SyncQueueItem) async throws {
        let records = try tasks.map { try TaskRecord($0) }
        let queued = try items.map { try SyncQueueRecord($0) }
        let kept = Set(tasks.map(\.id))
        let spared = spared.subtracting(kept)
        try await dbWriter.write { db in
            let leftOut = try TaskRecord.select(Column("id"), as: String.self).fetchSet(db)
                .subtracting(kept).subtracting(spared)
            for item in queued { try item.save(db) }
            for id in leftOut { try SyncQueueRecord(makeDelete(id)).save(db) }
            _ = try SyncQueueRecord.writes(of: leftOut).deleteAll(db)
            _ = try TaskRecord.filter(!spared.contains(Column("id"))).deleteAll(db)
            for record in records { try record.insert(db) }
        }
    }

    public func observeAll() -> AsyncThrowingStream<[Task], Error> {
        AsyncThrowingStream { continuation in
            let observation = ValueObservation.tracking { db in
                try TaskRecord.order(Column("updatedAt").desc).fetchAll(db).map { try $0.toDomain() }
            }
            let cancellable = observation.start(
                in: dbWriter,
                scheduling: .async(onQueue: observerQueue),
                onError: { continuation.finish(throwing: $0) },
                onChange: { continuation.yield($0) }
            )
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }
}
