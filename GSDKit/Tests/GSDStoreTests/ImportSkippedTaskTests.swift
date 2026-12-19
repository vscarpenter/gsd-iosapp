import Testing
import Foundation
import GRDB
import GSDModel
@testable import GSDStore

/// A Replace import deletes the tasks a backup leaves out, here and on the server. "Left out" means
/// absent from the file. A task the file lists but this build can't validate or decode is not left
/// out: it keeps the row it has. The device can hold such a row because a pull stores what the
/// server sends, and another client's limits can differ from this one's.
@MainActor
struct ImportSkippedTaskTests {
    private struct Rig {
        let store: TaskStore
        let tasks: GRDBTaskRepository
        let queue: GRDBSyncQueueRepository
    }

    private func rig() throws -> Rig {
        let db = try AppDatabase.inMemory()
        let tasks = GRDBTaskRepository(db)
        let queue = GRDBSyncQueueRepository(db)
        let store = TaskStore(repository: tasks,
                              smartViewRepository: GRDBSmartViewRepository(db),
                              archiveRepository: GRDBArchiveRepository(db),
                              trashRepository: GRDBTrashRepository(db),
                              defaults: UserDefaults(suiteName: "test-\(UUID().uuidString)")!,
                              clock: { Date(timeIntervalSince1970: 1000) },
                              syncQueue: queue)
        return Rig(store: store, tasks: tasks, queue: queue)
    }

    private static let stored = Date(timeIntervalSince1970: 5)
    private static let overLimit = String(repeating: "x", count: FieldLimits.titleRange.upperBound + 1)

    private func task(_ id: String, title: String? = nil) -> Task {
        Task(id: id, title: title ?? id, urgent: true, important: true,
             createdAt: Self.stored, updatedAt: Self.stored)
    }
    private func backup(_ tasks: [Task]) throws -> Data {
        try TaskExport.encode(TaskExport(tasks: tasks, exportedAt: Date(timeIntervalSince1970: 0)))
    }
    private func queuedDeletes(_ rig: Rig) async throws -> [String] {
        try await rig.queue.all().filter { $0.operation == .delete }.map(\.taskId).sorted()
    }

    @Test func aReplaceKeepsAnExistingTaskTheBackupListsButValidationSkips() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("long", title: Self.overLimit))
        let result = try await rig.store.importTasks(
            try backup([task("long", title: Self.overLimit), task("keep")]), mode: .replace)
        let rows = try await rig.tasks.fetchAll()
        #expect(rows.map(\.id).sorted() == ["keep", "long"])
        let long = try #require(rows.first { $0.id == "long" })
        #expect(long.title == Self.overLimit)
        #expect(long.updatedAt == Self.stored)   // left as it was: not restamped, nothing to push
        #expect(try await rig.queue.all().filter { $0.taskId == "long" }.isEmpty)
        #expect(result.skipped == 1)
    }

    // No row can be imported, so this isn't a backup the app can restore. The Replace is refused
    // (decision D12), and the task the file never names stays too.
    @Test func aBackupWhoseTasksAllFailValidationIsRefusedAndDeletesNothing() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("long1", title: Self.overLimit))
        try await rig.tasks.upsert(task("long2", title: Self.overLimit))
        try await rig.tasks.upsert(task("unnamed"))
        let file = try backup([task("long1", title: Self.overLimit), task("long2", title: Self.overLimit)])
        await #expect(throws: ImportError.self) { try await rig.store.importTasks(file, mode: .replace) }
        #expect(try await rig.tasks.fetchAll().map(\.id).sorted() == ["long1", "long2", "unnamed"])
        #expect(try await rig.queue.all().isEmpty)
    }

    // Merge deletes nothing, so the same file still reports its skipped rows.
    @Test func aMergeOfTheSameFileStillReportsItsSkippedRows() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("unnamed"))
        let file = try backup([task("long1", title: Self.overLimit), task("long2", title: Self.overLimit)])
        let result = try await rig.store.importTasks(file, mode: .merge)
        #expect(result.tasks.isEmpty && result.skipped == 2)
        #expect(try await rig.tasks.fetchAll().map(\.id) == ["unnamed"])
    }

    @Test func aTaskTheBackupLeavesOutIsStillDeleted() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("long", title: Self.overLimit))
        try await rig.tasks.upsert(task("gone"))
        try await rig.store.importTasks(try backup([task("long", title: Self.overLimit), task("keep")]), mode: .replace)
        #expect(try await rig.tasks.fetchAll().map(\.id).sorted() == ["keep", "long"])
        #expect(try await queuedDeletes(rig) == ["gone"])
    }

    @Test func aQueuedWriteOfASkippedTaskSurvivesTheReplace() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("long", title: Self.overLimit))
        try await rig.queue.enqueue(SyncQueueItem(id: "q-long", taskId: "long", operation: .update,
                                                  timestamp: 100_000, payload: task("long", title: Self.overLimit)))
        try await rig.store.importTasks(try backup([task("long", title: Self.overLimit), task("keep")]), mode: .replace)
        #expect(try await rig.queue.all().filter { $0.taskId == "long" }.map(\.id) == ["q-long"])
    }

    // The id is read on its own, so a row this build can't decode still says which task it was.
    @Test func aTaskThatFailsToDecodeIsKeptByItsId() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("broken"))
        var envelope = try #require(JSONSerialization.jsonObject(with: try backup([task("broken"), task("keep")])) as? [String: Any])
        var rows = try #require(envelope["tasks"] as? [[String: Any]])
        rows[0]["urgent"] = "yes"   // the wrong type, so the row doesn't decode
        envelope["tasks"] = rows
        try await rig.store.importTasks(try JSONSerialization.data(withJSONObject: envelope), mode: .replace)
        #expect(try await rig.tasks.fetchAll().map(\.id).sorted() == ["broken", "keep"])
        #expect(try await queuedDeletes(rig).isEmpty)
    }

    @Test func aSkippedTaskWithNoExistingRowStaysSkipped() async throws {
        let rig = try rig()
        try await rig.store.importTasks(try backup([task("new", title: Self.overLimit), task("keep")]), mode: .replace)
        #expect(try await rig.tasks.fetchAll().map(\.id) == ["keep"])
    }

    // A valid copy of the same id wins over a skipped one: the row is replaced, as any restored row is.
    @Test func anIdListedBothValidAndInvalidIsRestoredFromTheValidRow() async throws {
        let rig = try rig()
        try await rig.tasks.upsert(task("dup", title: "old"))
        try await rig.store.importTasks(
            try backup([task("dup", title: "from backup"), task("dup", title: Self.overLimit)]), mode: .replace)
        #expect(try await rig.tasks.fetchAll().map(\.title) == ["from backup"])
    }
}
