import Testing
import Foundation
import GSDModel
@testable import GSDStore

@MainActor
struct TaskStoreLoadStateTests {
    private func makeStore() throws -> TaskStore {
        let db = try AppDatabase.inMemory()
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        return TaskStore(
            repository: GRDBTaskRepository(db, now: now),
            smartViewRepository: GRDBSmartViewRepository(db),
            archiveRepository: GRDBArchiveRepository(db, now: now),
            trashRepository: GRDBTrashRepository(db, now: now),
            defaults: UserDefaults(suiteName: "test-\(UUID().uuidString)")!,
            clock: now
        )
    }

    @Test func hasLoadedTasksIsFalseBeforeStart() throws {
        let store = try makeStore()
        #expect(store.hasLoadedTasks == false)
    }

    /// The flag is what lets the UI tell "loaded, and empty" apart from "not yet
    /// loaded" — an empty database must still flip it on the first snapshot.
    @Test func hasLoadedTasksFlipsOnFirstSnapshotEvenWhenEmpty() async throws {
        let store = try makeStore()
        store.start()
        var waited = 0
        while !store.hasLoadedTasks && waited < 100 {
            try await _Concurrency.Task.sleep(for: .milliseconds(10)); waited += 1
        }
        #expect(store.hasLoadedTasks)
        #expect(store.tasks.isEmpty)
    }

    private func makeStore(holding ids: [String]) async throws -> TaskStore {
        let db = try AppDatabase.inMemory()
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let repository = GRDBTaskRepository(db, now: now)
        for id in ids {
            try await repository.upsert(Task(id: id, title: id, urgent: false, important: false,
                                             createdAt: now(), updatedAt: now()))
        }
        return TaskStore(
            repository: repository,
            smartViewRepository: GRDBSmartViewRepository(db),
            archiveRepository: GRDBArchiveRepository(db, now: now),
            trashRepository: GRDBTrashRepository(db, now: now),
            defaults: UserDefaults(suiteName: "test-\(UUID().uuidString)")!,
            clock: now
        )
    }

    /// `tasks` is empty until the first snapshot. A launch-time caller that must know whether the
    /// device holds tasks, such as the account-switch check, can't read "none" from that.
    @Test func storedTasksAreSeenBeforeTheFirstSnapshot() async throws {
        let store = try await makeStore(holding: ["a"])
        #expect(store.tasks.isEmpty && !store.hasLoadedTasks)
        #expect(try await store.hasStoredTasks())
    }

    @Test func anEmptyDeviceHasNoStoredTasks() async throws {
        let store = try await makeStore(holding: [])
        #expect(try await store.hasStoredTasks() == false)
    }

    @Test func storedTasksAreReadFromTheSnapshotOnceLoaded() async throws {
        let store = try await makeStore(holding: ["a"])
        store.start()
        var waited = 0
        while !store.hasLoadedTasks && waited < 100 {
            try await _Concurrency.Task.sleep(for: .milliseconds(10)); waited += 1
        }
        #expect(store.hasLoadedTasks)
        #expect(try await store.hasStoredTasks())
    }

    // Loaded and empty is the state launch reaches on a device with no tasks.
    @Test func aLoadedEmptyDeviceHasNoStoredTasks() async throws {
        let store = try await makeStore(holding: [])
        store.start()
        var waited = 0
        while !store.hasLoadedTasks && waited < 100 {
            try await _Concurrency.Task.sleep(for: .milliseconds(10)); waited += 1
        }
        #expect(store.hasLoadedTasks)
        #expect(try await store.hasStoredTasks() == false)
    }

    /// A task repository whose reads fail.
    private struct UnreadableRepository: TaskRepository {
        struct ReadFailed: Error {}
        func upsert(_ task: Task) async throws {}
        func fetchAll() async throws -> [Task] { throw ReadFailed() }
        func fetch(id: String) async throws -> Task? { throw ReadFailed() }
        func setNotifyBeforeIfNull(id: String, value: Int) async throws {}
        func restampIfUnchanged(id: String, from: Date, to: Date) async throws -> Bool { false }
        func delete(id: String) async throws {}
        func replaceAll(_ tasks: [Task]) async throws {}
        func replaceAll(_ tasks: [Task], queueing items: [SyncQueueItem], deletingLeftOut makeDelete: @Sendable (String) -> SyncQueueItem) async throws {}
        func observeAll() -> AsyncThrowingStream<[Task], Error> { AsyncThrowingStream { $0.finish() } }
    }

    // The caller accepts a new account when the device holds no tasks. A read that failed must not
    // answer "none": it throws, and the caller treats that as "has tasks".
    @Test func aFailedReadThrowsAndNeverSaysNone() async throws {
        let db = try AppDatabase.inMemory()
        let store = TaskStore(
            repository: UnreadableRepository(),
            smartViewRepository: GRDBSmartViewRepository(db),
            archiveRepository: GRDBArchiveRepository(db),
            trashRepository: GRDBTrashRepository(db),
            defaults: UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        )
        await #expect(throws: UnreadableRepository.ReadFailed.self) { try await store.hasStoredTasks() }
    }
}
