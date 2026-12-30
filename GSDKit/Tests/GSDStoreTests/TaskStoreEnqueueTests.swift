import Testing
import Foundation
import GSDModel
@testable import GSDStore

/// What a mutation queued, read from the table: an edit queues itself in the task repository's own write.
extension GRDBSyncQueueRepository {
    func ops() async throws -> [(taskId: String, op: SyncQueueItem.Operation)] { try await all().map { ($0.taskId, $0.operation) } }
    func clear() async throws { for item in try await all() { try await remove(id: item.id) } }
}

@MainActor
struct TaskStoreEnqueueTests {
    private func makeStore() throws -> (TaskStore, GRDBSyncQueueRepository) {
        let db = try AppDatabase.inMemory()
        let queue = GRDBSyncQueueRepository(db)
        let store = TaskStore(repository: GRDBTaskRepository(db),
                         smartViewRepository: GRDBSmartViewRepository(db),
                         archiveRepository: GRDBArchiveRepository(db),
                         trashRepository: GRDBTrashRepository(db),
                         defaults: UserDefaults(suiteName: "t.\(UUID().uuidString)")!,
                         clock: { Date(timeIntervalSince1970: 1000) },
                         calendar: { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }(),
                         syncQueue: queue)
        return (store, queue)
    }
    private func sample(_ id: String, recurrence: RecurrenceType = .none, due: Date? = nil) -> Task {
        Task(id: id, title: "t", urgent: false, important: false, createdAt: Date(timeIntervalSince1970: 0),
             updatedAt: Date(timeIntervalSince1970: 0), dueDate: due, recurrence: recurrence)
    }

    @Test func addEnqueuesCreate() async throws {   // capture-bar quick-add — a creation path the plan's step-3 list omitted
        let (store, q) = try makeStore()
        try await store.add(ParsedCapture(title: "Quick", urgent: true, important: false, tags: [], descriptionAdditions: []))
        #expect(try await q.ops().filter { $0.op == .create }.count == 1)   // enqueued for push (else deletion-reconcile wipes it)
    }

    @Test func ingestSyncedPersistsWithoutEnqueueing() async throws {   // share-extension direct push: the server already has it
        let (store, q) = try makeStore()
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        store.onMutation = { counter.n += 1 }
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        var t = sample("pushed-1"); t.createdAt = when; t.updatedAt = when; t.tags = ["Read", "read"]
        try await store.ingestSynced(t)
        #expect(try await q.ops().isEmpty)                                   // no push for a record the server holds
        #expect(counter.n == 0)                                  // nothing to debounce either
        let fetched = try await store.fetchTask(id: "pushed-1")
        let stored = try #require(fetched)
        #expect(stored.createdAt == when && stored.updatedAt == when)   // timestamps kept, not restamped
        #expect(stored.tags == ["read"])                         // same canonical tags as create()
    }

    @Test func ingestSyncedRejectsAnInvalidTask() async throws {
        let (store, _) = try makeStore()
        var t = sample("bad"); t.title = ""
        await #expect(throws: (any Error).self) { try await store.ingestSynced(t) }
        let fetched = try await store.fetchTask(id: "bad")
        #expect(fetched == nil)
    }

    @Test func mutationFiresOnMutationHook() async throws {
        let (store, _) = try makeStore()
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        store.onMutation = { counter.n += 1 }
        try await store.add(ParsedCapture(title: "Quick", urgent: true, important: false, tags: [], descriptionAdditions: []))
        #expect(counter.n == 1)
    }

    @Test func observerFiresOnTasksChangedHook() async throws {
        let (store, _) = try makeStore()
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        store.onTasksChanged = { counter.n += 1 }
        store.start()
        try await store.add(ParsedCapture(title: "Quick", urgent: true, important: false,
                                          tags: [], descriptionAdditions: []))
        // The GRDB observer emits asynchronously; drain until the hook fires.
        var waited = 0
        while counter.n == 0 && waited < 100 {
            try await _Concurrency.Task.sleep(for: .milliseconds(10)); waited += 1
        }
        #expect(counter.n >= 1)
    }

    @Test func replaceEnqueuesDeletesForClearedTasks() async throws {
        let (store, q) = try makeStore()
        try await store.create(sample("A"))
        try await store.create(sample("B")); try await q.clear()
        // import-replace with only B and a new C → A is cleared
        let payload = try TaskExport.encode(TaskExport(tasks: [sample("B"), sample("C")],
                                                       exportedAt: Date(timeIntervalSince1970: 2)))
        _ = try await store.importTasks(payload, mode: .replace)
        let rows = try await q.all()
        #expect(rows.contains { $0.operation == .delete && $0.taskId == "A" })
        #expect(rows.contains { $0.operation == .update && $0.taskId == "B" })
        #expect(rows.contains { $0.operation == .update && $0.taskId == "C" })
        #expect(!rows.contains { $0.operation == .delete && $0.taskId == "B" })
    }

    @Test func createEnqueuesCreate() async throws {
        let (store, q) = try makeStore()
        try await store.create(sample("a"))
        #expect(try await q.ops().contains { $0.taskId == "a" && $0.op == .create })
    }

    @Test func saveEnqueuesUpdate() async throws {
        let (store, q) = try makeStore()
        try await store.save(sample("a"))
        #expect(try await q.ops().contains { $0.taskId == "a" && $0.op == .update })
    }

    @Test func deleteEnqueuesDelete() async throws {
        let (store, q) = try makeStore()
        try await store.delete(sample("a"))
        let rows = try await q.all()
        #expect(rows.contains { $0.taskId == "a" && $0.operation == .delete })
    }

    @Test func toggleCompleteEnqueuesSpawnAsCreate() async throws {
        let (store, q) = try makeStore()
        let recurring = sample("r", recurrence: .daily, due: Date(timeIntervalSince1970: 500))
        try await store.create(recurring); try await q.clear()
        try await store.toggleComplete(recurring)
        #expect(try await q.ops().contains { $0.taskId == "r" && $0.op == .update })          // the completed task
        #expect(try await q.ops().contains { $0.op == .create && $0.taskId != "r" })          // the spawned next instance
    }

    @Test func archiveEnqueuesDeleteAndRestoreEnqueuesUpdate() async throws {
        let (store, q) = try makeStore()
        try await store.create(sample("a")); try await q.clear()
        try await store.archive(sample("a"))
        // Archiving deletes the server copy, as on web and Android (parity B-43). The archive row
        // itself stays on this device.
        #expect(try await q.ops().map { "\($0.taskId) \($0.op.rawValue)" } == ["a delete"])
        try await q.clear()
        try await store.restore(sample("a"))
        #expect(try await q.ops().map { "\($0.taskId) \($0.op.rawValue)" } == ["a update"])   // restore re-activates → push it
    }
}
