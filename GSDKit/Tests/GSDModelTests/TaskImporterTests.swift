import Testing
import Foundation
@testable import GSDModel

struct TaskImporterTests {
    private func task(_ id: String, deps: [String] = [], parent: String? = nil) -> Task {
        Task(id: id, title: id, urgent: false, important: false,
             createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
             dependencies: deps, parentTaskId: parent)
    }
    private func data(_ tasks: [Task]) throws -> Data {
        try TaskExport.encode(TaskExport(tasks: tasks, exportedAt: Date(timeIntervalSince1970: 0)))
    }
    private func counter(_ prefix: String) -> () -> String {
        var n = 0; return { n += 1; return "\(prefix)\(n)" }
    }

    // MARK: replace
    @Test func replaceReturnsAllTasksUnchanged() throws {
        let result = try TaskImporter.replace(from: try data([task("a"), task("b")]))
        #expect(result.tasks.map(\.id) == ["a", "b"])
        #expect(result.skipped == 0)
    }

    // An archived or trashed row that doesn't decode still names its task, read from `id` alone,
    // so Replace can keep this device's copy of it (docs/2026-12-19-import-safety.md).
    @Test func replaceReportsTheIdOfAnArchivedOrTrashedRowThatDoesNotDecode() throws {
        let bytes = Data(#"""
        {"tasks":[{"id":"ok","title":"ok","urgent":true,"important":false,"createdAt":"1970-01-01T00:00:00.000Z","updatedAt":"1970-01-01T00:00:00.000Z"}],
         "archivedTasks":[{"id":"arch","title":42},{"title":"a row with no id"}],
         "deletedTasks":[{"id":"gone","title":42}]}
        """#.utf8)
        let result = try TaskImporter.replace(from: bytes)
        #expect(result.skippedTaskIDs == ["arch", "gone"])
        #expect(result.skipped == 3)
    }

    // Replace deletes what the file doesn't list, so a file with no task list isn't a backup.
    @Test func aFileWithNoTaskListIsRefused() {
        #expect(throws: ImportError.self) { try TaskImporter.replace(from: Data(#"{"name":"some other app"}"#.utf8)) }
        #expect(throws: ImportError.self) { try TaskImporter.merge(from: Data(#"{"archivedTasks":[]}"#.utf8), existingIDs: [], newID: { "n" }) }
    }

    // MARK: replace refuses a file it can't import from (decision D12)

    // Another app's export can carry a `tasks` array. Every row is skipped, so a Replace would
    // import nothing and delete every task the file doesn't name, here and on the server.
    /// The app shows its "couldn't read that file" message for this case and no other.
    private func isMalformed(_ error: any Error) -> Bool {
        if case ImportError.malformed = error { return true }
        return false
    }

    @Test func replaceRefusesAFileWhoseRowsAreAllUnreadable() {
        let bytes = Data(#"{"tasks":[{"id":"x","title":42},{"name":"not a task"}]}"#.utf8)
        #expect { try TaskImporter.replace(from: bytes) } throws: { isMalformed($0) }
    }

    @Test func replaceRefusesWhenOnlyUnreadableArchiveOrTrashRowsAreListed() {
        let bytes = Data(#"{"tasks":[],"archivedTasks":[{"id":"arch","title":42}],"deletedTasks":[{"id":"gone","title":42}]}"#.utf8)
        #expect { try TaskImporter.replace(from: bytes) } throws: { isMalformed($0) }
    }

    private func envelope(tasks: [[String: Any]], archived: [Task] = [], trashed: [Task] = []) throws -> Data {
        var json = try #require(JSONSerialization.jsonObject(with: try data(archived + trashed)) as? [String: Any])
        let rows = try #require(json["tasks"] as? [[String: Any]])
        json["tasks"] = tasks
        json["archivedTasks"] = rows.prefix(archived.count).map { $0.merging(["archivedAt": "2026-01-01T00:00:00.000Z"]) { $1 } }
        json["deletedTasks"] = rows.suffix(trashed.count).map { $0.merging(["deletedAt": "2026-01-01T00:00:00.000Z"]) { $1 } }
        return try JSONSerialization.data(withJSONObject: json)
    }

    @Test func replaceTakesAFileWhoseOnlyReadableRowIsTrashed() throws {
        let result = try TaskImporter.replace(from: try envelope(tasks: [["id": "bad", "title": 42]], trashed: [task("gone")]))
        #expect(result.deletedTasks?.map(\.task.id) == ["gone"])
        #expect(result.skippedTaskIDs == ["bad"])
    }

    // A file that lists one id as an unreadable row and again as a readable archived or trashed
    // row restores nothing when this device holds that task: the kept copy wins. Such a row
    // doesn't make the file a backup.
    @Test func replaceRefusesWhenItsOnlyReadableRowNamesASkippedTask() throws {
        let archivedTwin = try envelope(tasks: [["id": "x", "title": 42]], archived: [task("x")])
        #expect { try TaskImporter.replace(from: archivedTwin) } throws: { isMalformed($0) }
        let trashedTwin = try envelope(tasks: [["id": "x", "title": 42]], trashed: [task("x")])
        #expect { try TaskImporter.replace(from: trashedTwin) } throws: { isMalformed($0) }
    }

    // A readable live row wins over an unreadable row with its id, so it still counts.
    @Test func replaceTakesALiveRowWhoseIdIsAlsoListedUnreadable() throws {
        var json = try #require(JSONSerialization.jsonObject(with: try data([task("dup")])) as? [String: Any])
        var rows = try #require(json["tasks"] as? [[String: Any]])
        rows.append(["id": "dup", "title": 42])
        json["tasks"] = rows
        let result = try TaskImporter.replace(from: try JSONSerialization.data(withJSONObject: json))
        #expect(result.tasks.map(\.id) == ["dup"])
    }

    // One readable row, in any of the three lists, makes it a backup. Its skipped rows keep this
    // device's copies, as before.
    @Test func replaceStillTakesAFileWithOneReadableRow() throws {
        var json = try #require(JSONSerialization.jsonObject(with: try data([task("ok")])) as? [String: Any])
        var rows = try #require(json["tasks"] as? [[String: Any]])
        rows.append(["id": "bad", "title": 42])
        json["tasks"] = rows
        let result = try TaskImporter.replace(from: try JSONSerialization.data(withJSONObject: json))
        #expect(result.tasks.map(\.id) == ["ok"])
        #expect(result.skippedTaskIDs == ["bad"])
    }

    @Test func replaceTakesAFileWhoseOnlyReadableRowIsArchived() throws {
        var json = try #require(JSONSerialization.jsonObject(with: try data([task("arch")])) as? [String: Any])
        let row = try #require((json["tasks"] as? [[String: Any]])?.first)
        var archived = row
        archived["archivedAt"] = "2026-01-01T00:00:00.000Z"
        json["archivedTasks"] = [archived]
        json["tasks"] = [["id": "bad", "title": 42]]
        let result = try TaskImporter.replace(from: try JSONSerialization.data(withJSONObject: json))
        #expect(result.archivedTasks?.map(\.task.id) == ["arch"])
        #expect(result.skippedTaskIDs == ["bad"])
    }

    // An empty list is a statement: this backup holds no tasks. Replace still clears the device.
    @Test func replaceStillTakesABackupOfNothing() throws {
        let result = try TaskImporter.replace(from: try data([]))
        #expect(result.tasks.isEmpty && result.skipped == 0)
    }

    // Merge deletes nothing, so a file with no readable row is reported, not refused.
    @Test func mergeStillReportsAFileWhoseRowsAreAllUnreadable() throws {
        let bytes = Data(#"{"tasks":[{"id":"x","title":42},{"name":"not a task"}]}"#.utf8)
        let result = try TaskImporter.merge(from: bytes, existingIDs: [], newID: { "n" })
        #expect(result.tasks.isEmpty && result.skipped == 2)
    }

    // MARK: merge id-remap (two-phase)
    @Test func mergeRegeneratesCollidingIdAndRemapsForwardDependency() throws {
        // B listed before A; B depends on A; A collides with an existing id.
        let bytes = try data([task("B", deps: ["A"]), task("A")])
        let result = try TaskImporter.merge(from: bytes, existingIDs: ["A"], newID: counter("new-"))
        let a = result.tasks.first { $0.dependencies.isEmpty }!
        let b = result.tasks.first { $0.id == "B" }!
        #expect(a.id == "new-1")                  // A regenerated
        #expect(b.dependencies == ["new-1"])      // B's forward dep remapped
    }
    @Test func mergeRemapsParentTaskId() throws {
        let bytes = try data([task("child", parent: "parent"), task("parent")])
        let result = try TaskImporter.merge(from: bytes, existingIDs: ["parent"], newID: counter("g-"))
        let child = result.tasks.first { $0.id == "child" }!
        #expect(result.tasks.contains { $0.id == "g-1" })
        #expect(child.parentTaskId == "g-1")
    }
    @Test func mergeLeavesNonCollidingAndDanglingRefsUntouched() throws {
        let bytes = try data([task("x", deps: ["ghost"], parent: "z")])
        let result = try TaskImporter.merge(from: bytes, existingIDs: ["other"], newID: counter("n-"))
        #expect(result.tasks[0].id == "x")
        #expect(result.tasks[0].dependencies == ["ghost"])   // dangling ref preserved
        #expect(result.tasks[0].parentTaskId == "z")
    }

    // MARK: validation (imported files are untrusted)
    @Test func parseSkipsTasksThatFailFieldLimitValidation() throws {
        var oversized = task("big")
        oversized.title = String(repeating: "x", count: 200)   // breaks the 80-char title limit
        let result = try TaskImporter.replace(from: try data([task("ok"), oversized]))
        #expect(result.tasks.map(\.id) == ["ok"])
        #expect(result.skipped == 1)
    }

    @Test func parseValidatesAndCountsSkippedArchiveAndTrashRows() throws {
        let stamp = Date(timeIntervalSince1970: 0)
        var invalid = task("invalid")
        invalid.title = String(repeating: "x", count: 81)
        let backup = TaskExport(tasks: [task("active")], exportedAt: stamp,
            archivedTasks: [ArchivedTask(task: task("archived"), stampedAt: stamp),
                            ArchivedTask(task: invalid, stampedAt: stamp)],
            deletedTasks: [ArchivedTask(task: task("trashed"), stampedAt: stamp, stampKey: .deletedAt),
                           ArchivedTask(task: invalid, stampedAt: stamp, stampKey: .deletedAt)])
        let result = try TaskImporter.replace(from: TaskExport.encode(backup))
        #expect(result.archivedTasks?.map(\.task.id) == ["archived"])
        #expect(result.deletedTasks?.map(\.task.id) == ["trashed"])
        #expect(result.skipped == 2)
    }

    @Test func parseCountsMalformedCompanionRowsAndPreservesAbsentStores() throws {
        let bytes = Data(#"{"tasks":[{"id":"ok","title":"ok","urgent":true,"important":false,"createdAt":"1970-01-01T00:00:00.000Z","updatedAt":"1970-01-01T00:00:00.000Z"}],"archivedTasks":[{"title":42}]}"#.utf8)
        let result = try TaskImporter.replace(from: bytes)
        #expect(result.archivedTasks == [])
        #expect(result.deletedTasks == nil)
        #expect(result.skipped == 1)
    }

    // MARK: lenient decode
    @Test func lenientDecodeIgnoresUnknownKeysAndFillsMissing() throws {
        // A hand-rolled envelope: one task with ONLY the 6 required keys (every defaulted
        // field omitted) + a legacy `vectorClock` key — decodes via C0's lenient init; one
        // task structurally broken (title is a number) — skipped + counted.
        let json = """
        {"version":1,"exportedAt":"1970-01-01T00:00:00.000Z","tasks":[
          {"id":"ok","title":"Legacy","urgent":true,"important":false,
           "createdAt":"1970-01-01T00:00:00.000Z","updatedAt":"1970-01-01T00:00:00.000Z",
           "vectorClock":{"node":5}},
          {"id":"bad","title":42,"urgent":true,"important":true,
           "createdAt":"1970-01-01T00:00:00.000Z","updatedAt":"1970-01-01T00:00:00.000Z"}
        ]}
        """
        let result = try TaskImporter.replace(from: Data(json.utf8))
        #expect(result.tasks.map(\.id) == ["ok"])   // bad task skipped
        #expect(result.skipped == 1)
        #expect(result.tasks.first?.urgent == true)  // decoded fields preserved
        #expect(result.tasks.first?.tags == [])      // missing key → default
    }

    // MARK: limits
    @Test func tooManyTasksThrows() throws {
        let many = (0..<(TaskImporter.maxImportTasks + 1)).map { task("t\($0)") }
        #expect(throws: ImportError.self) { _ = try TaskImporter.replace(from: try data(many)) }
    }
    @Test func capCountsEveryTaskBearingStore() throws {
        // 4,000 active + 4,000 archived + 2,001 deleted = 10,001 records — over the
        // guard even though `tasks` alone is far under it. A lossless backup carries
        // all three stores, and the cap exists to bound total records written.
        let stamp = Date(timeIntervalSince1970: 0)
        let export = TaskExport(
            tasks: (0..<4_000).map { task("t\($0)") },
            exportedAt: stamp,
            archivedTasks: (0..<4_000).map { ArchivedTask(task: task("a\($0)"), stampedAt: stamp) },
            deletedTasks: (0..<2_001).map { ArchivedTask(task: task("d\($0)"), stampedAt: stamp, stampKey: .deletedAt) }
        )
        #expect(throws: ImportError.self) { _ = try TaskImporter.replace(from: try TaskExport.encode(export)) }
    }
    @Test func capAdmitsAFullEnvelopeUnderTheLimit() throws {
        let stamp = Date(timeIntervalSince1970: 0)
        let export = TaskExport(
            tasks: [task("t1"), task("t2")],
            exportedAt: stamp,
            archivedTasks: [ArchivedTask(task: task("a1"), stampedAt: stamp)],
            deletedTasks: [ArchivedTask(task: task("d1"), stampedAt: stamp, stampKey: .deletedAt)]
        )
        let result = try TaskImporter.replace(from: try TaskExport.encode(export))
        #expect(result.tasks.count == 2)
        #expect(result.archivedTasks?.count == 1)
        #expect(result.deletedTasks?.count == 1)
    }
    @Test func oversizedPayloadThrows() throws {
        let big = Data(count: TaskImporter.maxImportBytes + 1)
        #expect(throws: ImportError.self) { _ = try TaskImporter.replace(from: big) }
    }
    @Test func malformedEnvelopeThrows() throws {
        #expect(throws: ImportError.self) { _ = try TaskImporter.replace(from: Data("not json".utf8)) }
    }
}
