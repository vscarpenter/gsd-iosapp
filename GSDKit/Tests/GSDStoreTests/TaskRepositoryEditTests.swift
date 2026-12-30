import Foundation
import GRDB
import Testing
import GSDModel
@testable import GSDStore

/// The two checked saves: a local edit with its queue row, and a remote copy over the row it was judged against.
struct TaskRepositoryEditTests {
    private static let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let db: AppDatabase, tasks: GRDBTaskRepository, queue: GRDBSyncQueueRepository

    init() throws {
        db = try AppDatabase.inMemory()
        tasks = GRDBTaskRepository(db); queue = GRDBSyncQueueRepository(db)
    }

    private func task(_ title: String, at stamp: Date = clock) -> Task {
        Task(id: "a", title: title, urgent: false, important: false, createdAt: Self.clock, updatedAt: stamp)
    }
    private func edit(_ task: Task) async throws -> Task {
        try await tasks.upsert(task, queueing: {
            SyncQueueItem(id: "q", taskId: $0.id, operation: .update, timestamp: 1, payload: $0)
        })
    }
    private func ms(_ date: Date?) -> Int? { date.map { Int(($0.timeIntervalSince1970 * 1000).rounded()) } }

    // MARK: A local edit

    @Test func anEditIsStampedAfterALaterRowEverywhere() async throws {
        let pulled = Self.clock.addingTimeInterval(20)
        try await tasks.upsert(task("pulled", at: pulled))

        let saved = try await edit(task("edit"))

        let expected = try #require(ms(pulled)) + 1
        #expect(ms(saved.updatedAt) == expected)
        #expect(ms(try await tasks.fetch(id: "a")?.updatedAt) == expected)
        #expect(ms(try await queue.all().first?.payload?.updatedAt) == expected)
        #expect(try await tasks.fetch(id: "a")?.title == "edit")
    }

    /// Makes SQLite refuse one of the two rows, so only a single write can leave both tables as they were.
    @Test(arguments: ["syncQueue", "tasks"]) func aRefusedRowLeavesNeitherHalf(table: String) async throws {
        try await tasks.upsert(task("before", at: Self.clock.addingTimeInterval(-60)))
        try await db.writer.write { db in
            for event in ["INSERT", "UPDATE"] {
                try db.execute(sql: "CREATE TRIGGER refuse\(event) BEFORE \(event) ON \(table) BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
        }
        await #expect(throws: DatabaseError.self) { try await edit(task("edit")) }
        #expect(try await tasks.fetch(id: "a")?.title == "before")
        #expect(try await queue.all().isEmpty)
    }

    // MARK: A remote copy

    @Test func aRemoteCopyReplacesTheRowItWasJudgedAgainst() async throws {
        try await tasks.upsert(task("local"))
        #expect(try await tasks.upsertIfUnchanged(task("remote", at: Self.clock.addingTimeInterval(5)), since: Self.clock))
        #expect(try await tasks.fetch(id: "a")?.title == "remote")
    }

    @Test func aRemoteCopyLandsWhereThereIsStillNoRow() async throws {
        #expect(try await tasks.upsertIfUnchanged(task("remote"), since: nil))
        #expect(try await tasks.fetch(id: "a")?.title == "remote")
    }

    @Test func aRemoteCopyLeavesARowEditedSinceItWasRead() async throws {
        try await tasks.upsert(task("edit", at: Self.clock.addingTimeInterval(1)))
        #expect(try await !tasks.upsertIfUnchanged(task("remote", at: Self.clock.addingTimeInterval(5)), since: Self.clock))
        #expect(try await !tasks.upsertIfUnchanged(task("remote", at: Self.clock.addingTimeInterval(5)), since: nil))
        #expect(try await tasks.fetch(id: "a")?.title == "edit")
    }

    /// The task was trashed or archived after the read. Saving would bring it back to life.
    @Test func aRemoteCopyDoesNotReviveARowRemovedSinceItWasRead() async throws {
        #expect(try await !tasks.upsertIfUnchanged(task("remote"), since: Self.clock))
        #expect(try await tasks.fetch(id: "a") == nil)
    }
}
