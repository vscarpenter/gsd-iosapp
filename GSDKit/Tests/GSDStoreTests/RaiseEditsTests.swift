import Foundation
import GRDB
import Testing
import GSDModel
@testable import GSDStore

/// `raiseEdits` moves a task's queued edits past the time the server saved a fast clock's copy.
struct RaiseEditsTests {
    private static let savedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let db: AppDatabase, tasks: GRDBTaskRepository, queue: GRDBSyncQueueRepository

    init() throws {
        db = try AppDatabase.inMemory()
        tasks = GRDBTaskRepository(db); queue = GRDBSyncQueueRepository(db)
    }

    /// Queues an edit made `offset` seconds after the server's time, and shows it on the row.
    private func edit(_ title: String, _ offset: TimeInterval, task id: String = "a", status: SyncQueueItem.Status = .pending) async throws {
        let stamp = Self.savedAt.addingTimeInterval(offset)
        let task = Task(id: id, title: title, urgent: false, important: false, createdAt: stamp, updatedAt: stamp)
        try await tasks.upsert(task)
        try await queue.enqueue(SyncQueueItem(id: title, taskId: id, operation: .update,
                                              timestamp: Int(stamp.timeIntervalSince1970 * 1000), payload: task, status: status))
    }
    /// Milliseconds after the server's time.
    private func ms(_ date: Date?) -> Int? { date.map { Int(($0.timeIntervalSince(Self.savedAt) * 1000).rounded()) } }
    private func queued() async throws -> [String: Int?] {
        Dictionary(uniqueKeysWithValues: try await queue.all().map { ($0.id, ms($0.payload?.updatedAt)) })
    }

    @Test func olderEditsLandAfterTheStampInTheirOwnOrder() async throws {
        try await edit("first", -20, status: .failed); try await edit("second", -10)
        try await queue.raiseEdits(of: "a", past: Self.savedAt)
        #expect(try await queued() == ["first": 1, "second": 2])
        let row = try await tasks.fetch(id: "a")
        #expect(row?.title == "second" && ms(row?.updatedAt) == 2)
    }

    @Test func anEditStampedLaterKeepsItsStamp() async throws {
        try await edit("first", -10); try await edit("second", 10)
        try await queue.raiseEdits(of: "a", past: Self.savedAt)
        #expect(try await queued() == ["first": 1, "second": 10_000])
        #expect(ms(try await tasks.fetch(id: "a")?.updatedAt) == 10_000)
    }

    @Test func raisingTwiceChangesNothingMore() async throws {
        try await edit("first", -20); try await edit("second", -10)
        try await queue.raiseEdits(of: "a", past: Self.savedAt)
        try await queue.raiseEdits(of: "a", past: Self.savedAt)
        #expect(try await queued() == ["first": 1, "second": 2])
    }

    /// Another device's newer edit replaced the row, so the queued one already lost. Sent as it is, it would
    /// come back stamped later than the edit that beat it.
    @Test func anEditTheRowAlreadyReplacedCarriesTheRow() async throws {
        try await edit("first", -20); try await edit("second", -15)
        try await tasks.upsert(Task(id: "a", title: "theirs", urgent: false, important: false,
                                    createdAt: Self.savedAt, updatedAt: Self.savedAt.addingTimeInterval(-5)))
        try await queue.raiseEdits(of: "a", past: Self.savedAt)
        #expect(try await queued() == ["first": 1, "second": 2])
        #expect(try await queue.all().map(\.payload?.title) == ["first", "theirs"])
        let row = try await tasks.fetch(id: "a")
        #expect(row?.title == "theirs" && ms(row?.updatedAt) == 2)
    }

    @Test func otherTasksAndDeletesStayAsTheyWere() async throws {
        try await edit("other", -10, task: "b")
        try await queue.enqueue(SyncQueueItem(id: "delete", taskId: "a", operation: .delete, timestamp: 1))
        try await queue.raiseEdits(of: "a", past: Self.savedAt)
        #expect(try await queued() == ["other": -10_000, "delete": nil])
        #expect(ms(try await tasks.fetch(id: "b")?.updatedAt) == -10_000)
    }
}
