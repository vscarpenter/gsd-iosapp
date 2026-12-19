import Foundation
import Observation
import os
import GSDModel

/// Snooze durations (product spec §6.7). `.custom` supports arbitrary intervals
/// (clamped to `FieldLimits.maxSnoozeInterval`).
public enum SnoozePreset: Equatable, Sendable {
    case fifteenMinutes, thirtyMinutes, oneHour, threeHours, tomorrow, nextWeek
    case custom(TimeInterval)

    public var interval: TimeInterval {
        switch self {
        case .fifteenMinutes: 15 * 60
        case .thirtyMinutes:  30 * 60
        case .oneHour:        60 * 60
        case .threeHours:     3 * 60 * 60
        case .tomorrow:       24 * 60 * 60
        case .nextWeek:       7 * 24 * 60 * 60
        case .custom(let seconds): seconds
        }
    }
}

public struct BulkActionFailure: Equatable, Sendable {
    public let taskID: String
    public let message: String

    public init(taskID: String, message: String) {
        self.taskID = taskID
        self.message = message
    }
}

public struct BulkActionResult: Equatable, Sendable {
    /// IDs the caller can remove from selection: mutated, already in the requested state,
    /// or no longer present in the active snapshot.
    public let completedIDs: Set<String>
    public let failures: [BulkActionFailure]

    public init(completedIDs: Set<String>, failures: [BulkActionFailure]) {
        self.completedIDs = completedIDs
        self.failures = failures
    }

    public var failedIDs: Set<String> { Set(failures.map(\.taskID)) }
    public var hasFailures: Bool { !failures.isEmpty }
}

public enum TaskStoreError: Error, LocalizedError, Equatable {
    /// A delete could not be recorded for sync (the one write that queues it and moves the row into
    /// Trash failed), so the local row was KEPT rather than deleted. Deleting it would let the next
    /// pull resurrect the task (a deleted row is gone, so the next sync's seed cannot re-enqueue the
    /// lost delete). Surfaced so the user can retry, instead of a silent delete-then-resurrect.
    case deleteNotRecorded
    /// An archive's server delete could not be queued. The task is put back to active when that
    /// write succeeds, rather than left archived here with a server copy other devices keep showing.
    case archiveNotRecorded
    case completedTaskCannotBeSaved
    case stopTimerBeforeSaving
    case savedItemRequiresReturn
    case savedItemUnavailable

    public var errorDescription: String? {
        switch self {
        case .deleteNotRecorded:
            String(localized: "Couldn't delete the task right now. Please try again.")
        case .archiveNotRecorded:
            // Shown after "Couldn't run auto-archive:" in Settings and Archive, so it doesn't repeat it.
            // No mention of sync: signed out, nothing leaves the device (offline-first copy rule).
            String(localized: "A task couldn't be archived. Please try again.")
        case .completedTaskCannotBeSaved:
            String(localized: "Only incomplete tasks can be moved to Saved.")
        case .stopTimerBeforeSaving:
            String(localized: "Stop the timer before moving this task to Saved.")
        case .savedItemRequiresReturn:
            String(localized: "Return this item to the matrix before completing it or starting a timer.")
        case .savedItemUnavailable:
            String(localized: "This item has changed or is no longer in Saved. Reopen it to see the latest details.")
        }
    }
}

/// The single mutation path and observable task snapshot for the UI. Bridges
/// `TaskRepository.observeAll()` into `tasks`, and stamps `updatedAt` (via an
/// injected clock) on every PRIMARY mutation — satisfying the §3.3 invariant at
/// the use-case layer (the repository only stamps its own cascade side-effects).
@MainActor
@Observable
public final class TaskStore {
    private static let log = Logger(subsystem: "dev.vinny.gsd", category: "store")
    public private(set) var tasks: [Task] = []
    /// True once the task observer has delivered its first snapshot. Lets the UI tell
    /// "loaded, and empty" apart from "not loaded yet" — `tasks` starts empty either way.
    public private(set) var hasLoadedTasks = false
    public private(set) var customViews: [SmartView] = []
    public private(set) var archivedTasks: [Task] = []
    public var matrixTasks: [Task] { tasks.filter { !$0.isSaved } }
    public var savedTasks: [Task] {
        tasks.filter(\.isSaved).sorted { ($0.savedAt ?? .distantPast) > ($1.savedAt ?? .distantPast) }
    }

    private let repository: any TaskRepository
    private let smartViewRepository: any SmartViewRepository
    private let archiveRepository: any ArchiveRepository
    private let trashRepository: any TrashRepository
    private let defaults: UserDefaults
    private let feedbackDefaults: UserDefaults
    private let clock: @Sendable () -> Date
    private let newID: @Sendable () -> String
    private let calendar: Calendar
    private let reminders: any ReminderScheduling
    private let syncQueue: any SyncQueueRepository
    // Stored var so @Observable tracks mutations; UserDefaults is the persistence backing.
    private var pinnedIDs: [String] = []
    /// Fired after every enqueue so the App can schedule a debounced push (5d). Not observed.
    @ObservationIgnored public var onMutation: (() -> Void)?
    /// Fired after every observed task-set change (local + remote + background sync), with the
    /// new value already committed to `tasks`. Drives the widget snapshot (6a). Not observed.
    @ObservationIgnored public var onTasksChanged: (() -> Void)?
    // ObservationIgnored because lifecycle task handles are not UI state.
    @ObservationIgnored private var observerTask: _Concurrency.Task<Void, Never>?
    @ObservationIgnored private var smartViewObserverTask: _Concurrency.Task<Void, Never>?
    @ObservationIgnored private var archiveObserverTask: _Concurrency.Task<Void, Never>?

    /// Trash, Undo from Trash, and Import Replace skip `syncQueue` and write their queue rows through
    /// `trashRepository` and `repository`, in the same write as the move, so all three must share one
    /// database, as `App/GSDApp.swift` does.
    public init(
        repository: any TaskRepository,
        smartViewRepository: any SmartViewRepository,
        archiveRepository: any ArchiveRepository,
        trashRepository: any TrashRepository,
        defaults: UserDefaults = AppGroupDefaults.shared,
        feedbackDefaults: UserDefaults = .standard,
        clock: @escaping @Sendable () -> Date = { Date() },
        newID: @escaping @Sendable () -> String = { IDGenerator.generate(size: IDGenerator.Size.smartView) },
        calendar: Calendar = .current,
        reminders: any ReminderScheduling = NoopReminderScheduler(),
        syncQueue: any SyncQueueRepository = NoopSyncQueueRepository()
    ) {
        self.repository = repository
        self.smartViewRepository = smartViewRepository
        self.archiveRepository = archiveRepository
        self.trashRepository = trashRepository
        self.defaults = defaults
        self.feedbackDefaults = feedbackDefaults
        self.clock = clock
        self.newID = newID
        self.calendar = calendar
        self.reminders = reminders
        self.syncQueue = syncQueue
        self.pinnedIDs = defaults.stringArray(forKey: AppGroupDefaults.Key.pinnedSmartViewIds) ?? []
    }

    /// Whether this device holds any task. `tasks` is empty until the first snapshot, so before
    /// that this reads the database. A launch-time caller can't take "not loaded yet" for "none".
    public func hasStoredTasks() async throws -> Bool {
        if hasLoadedTasks { return !tasks.isEmpty }
        return try await !repository.fetchAll().isEmpty
    }

    /// Begin observing all repositories. Idempotent; call once from the app root.
    public func start() {
        startTaskObserver()
        startSmartViewObserver()
        startArchiveObserver()
    }

    /// Observation streams retry on error (bounded): a transient I/O failure must not freeze
    /// the UI for the session (design 2026-06-10 Fix D). The failure counter resets on any
    /// successful emission; on final give-up the last good snapshot stays visible. Each
    /// repository is captured strongly (an immutable seam); `self` stays weak so
    /// deinit-cancellation still works.
    private static let observerMaxConsecutiveFailures = 5

    private func startTaskObserver() {
        guard observerTask == nil else { return }
        let repository = self.repository
        observerTask = _Concurrency.Task { [weak self] in
            var failures = 0
            while !_Concurrency.Task.isCancelled && failures < Self.observerMaxConsecutiveFailures {
                do {
                    for try await snapshot in repository.observeAll() {
                        failures = 0
                        self?.tasks = snapshot
                        self?.hasLoadedTasks = true
                        self?.onTasksChanged?()
                    }
                    return   // stream ended cleanly (cancellation/termination) — stop
                } catch {
                    failures += 1
                    try? await _Concurrency.Task.sleep(for: .seconds(1))
                }
            }
        }
    }
    private func startSmartViewObserver() {
        guard smartViewObserverTask == nil else { return }
        let repository = self.smartViewRepository
        smartViewObserverTask = _Concurrency.Task { [weak self] in
            var failures = 0
            while !_Concurrency.Task.isCancelled && failures < Self.observerMaxConsecutiveFailures {
                do {
                    for try await snapshot in repository.observeAll() { failures = 0; self?.customViews = snapshot }
                    return
                } catch {
                    failures += 1
                    try? await _Concurrency.Task.sleep(for: .seconds(1))
                }
            }
        }
    }
    private func startArchiveObserver() {
        guard archiveObserverTask == nil else { return }
        let repository = self.archiveRepository
        archiveObserverTask = _Concurrency.Task { [weak self] in
            var failures = 0
            while !_Concurrency.Task.isCancelled && failures < Self.observerMaxConsecutiveFailures {
                do {
                    for try await snapshot in repository.observeAll() { failures = 0; self?.archivedTasks = snapshot }
                    return
                } catch {
                    failures += 1
                    try? await _Concurrency.Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    deinit {
        observerTask?.cancel()
        smartViewObserverTask?.cancel()
        archiveObserverTask?.cancel()
    }

    // MARK: Reads

    /// Direct repository read, independent of the observation snapshot. Deep-link
    /// routing on a cold launch (and intents launched in the background, where no
    /// scene has started observation) must not depend on `tasks` being populated.
    public func fetchTask(id: String) async throws -> Task? {
        try await repository.fetch(id: id)
    }

    /// Direct repository read of all tasks (see `fetchTask(id:)` for why).
    public func fetchAllTasks() async throws -> [Task] {
        try await repository.fetchAll()
    }

    @discardableResult
    public func moveToSaved(_ task: Task) async throws -> Task {
        guard var current = try await repository.fetch(id: task.id) else { throw TaskStoreError.savedItemUnavailable }
        switch SavedPlacement.refusal(for: current) {
        case .completed: throw TaskStoreError.completedTaskCannotBeSaved
        case .timerRunning: throw TaskStoreError.stopTimerBeforeSaving
        case nil: break
        }
        if current.isSaved { return current }
        let now = clock()
        current.savedAt = now
        current.updatedAt = now
        try await upsertEnqueued(current, op: .update)
        // SQLite normalizes fractional dates; Undo must compare the committed snapshot.
        let saved = try await repository.fetch(id: current.id) ?? current
        await reminders.cancel(taskID: current.id)
        return saved
    }

    public func updateSavedNotes(id: String, notes: String) async throws {
        guard notes.utf16.count <= FieldLimits.descriptionMax else { throw ValidationError.descriptionTooLong }
        guard var current = try await repository.fetch(id: id), current.isSaved else {
            throw TaskStoreError.savedItemUnavailable
        }
        current.description = notes
        current.updatedAt = clock()
        try TaskValidator.validate(current)
        try await upsertEnqueued(current, op: .update)
        await reminders.cancel(taskID: id)
    }

    public func returnToMatrix(id: String, quadrant: Quadrant, dueDate: Date?) async throws {
        guard var current = try await repository.fetch(id: id), current.isSaved else {
            throw TaskStoreError.savedItemUnavailable
        }
        current.savedAt = nil
        current.urgent = quadrant.isUrgent
        current.important = quadrant.isImportant
        current.dueDate = dueDate
        current.notificationSent = false
        current.lastNotificationAt = nil
        current.snoozedUntil = nil
        current.updatedAt = clock()
        try await upsertEnqueued(current, op: .update)
        await refreshReminder(current)
    }

    public func undoMoveToSaved(_ saved: Task) async throws {
        guard var current = try await repository.fetch(id: saved.id), current.isSaved, current == saved else {
            throw TaskStoreError.savedItemUnavailable
        }
        current.savedAt = nil
        current.updatedAt = clock()
        try await upsertEnqueued(current, op: .update)
        await refreshReminder(current)
    }

    // MARK: Mutations (all stamp updatedAt via the injected clock)

    public func add(_ parsed: ParsedCapture, override: Quadrant? = nil, dueDate: Date? = nil) async throws {
        let now = clock()
        let task = Task(
            id: newID(), title: parsed.title,
            description: parsed.descriptionAdditions.joined(separator: "\n"),
            urgent: override?.isUrgent ?? parsed.urgent,
            important: override?.isImportant ?? parsed.important,
            createdAt: now, updatedAt: now, dueDate: dueDate, tags: parsed.tags,
            notifyBefore: notificationSettings.defaultReminder
        )
        try TaskValidator.validate(task)
        try await upsertEnqueued(task, op: .create)   // capture-bar quick-add is a creation path → must enqueue (else reconcile deletes it)
        if dueDate != nil { await refreshReminder(task) }   // dated captures (Siri due date) get a reminder like create()
    }

    /// Tags are canonically lowercase and deduped (matching `CaptureParser` and the web app).
    /// Enforced here on the single mutation path so editor edits of legacy/mixed-case tags and
    /// bulk adds all converge. Sync-pulled rows go through `repository.upsert` directly and are
    /// intentionally left as the remote sent them, to avoid last-write-wins churn.
    static func canonicalTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags.compactMap { tag in
            let lower = tag.lowercased()
            return seen.insert(lower).inserted ? lower : nil
        }
    }

    public func create(_ task: Task) async throws {
        var t = task
        t.tags = Self.canonicalTags(task.tags)
        t.notifyBefore = t.notifyBefore ?? notificationSettings.defaultReminder   // D-10: a new task stores a number
        let now = clock()
        t.createdAt = now
        t.updatedAt = now
        try TaskValidator.validate(t)
        try await upsertEnqueued(t, op: .create)
        await refreshReminder(t)
    }

    /// Land a task the server ALREADY holds — the Share Extension pushed it directly and the app
    /// is catching up (`ShareInbox` → `ingestPushed`). Same validation and tag canonicalization as
    /// `create`, but the timestamps are kept as given (they are the server copy's, so LWW sees one
    /// write, not two) and NO sync item is enqueued: a queued create would only re-PATCH the record.
    /// `onMutation` stays quiet for the same reason; the observer still fires `onTasksChanged`.
    public func ingestSynced(_ task: Task) async throws {
        var t = task
        t.tags = Self.canonicalTags(task.tags)
        t.notifyBefore = t.notifyBefore ?? notificationSettings.defaultReminder
        try TaskValidator.validate(t)
        try await repository.upsert(t)
        await refreshReminder(t)
    }

    public func duplicate(_ task: Task) async throws -> Task {
        let now = clock()
        var copy = task
        copy.id = newID()
        // Clamp: the localized prefix can push a near-limit title past titleRange.
        let prefixed = String(localized: "Copy of \(task.title)")
        copy.title = String(prefixed.prefix(FieldLimits.titleRange.upperBound))
        copy.completed = false
        copy.completedAt = nil
        copy.createdAt = now
        copy.updatedAt = now
        copy.notificationSent = false
        copy.lastNotificationAt = nil
        copy.timeSpent = nil
        copy.timeEntries = []
        copy.focusDate = nil                       // a copy is a new task, so it isn't one of today's picks
        copy.focusRank = nil
        copy.subtasks = task.subtasks.map {
            Subtask(id: newID(size: IDGenerator.Size.task), title: $0.title, completed: $0.completed)
        }
        try await create(copy)
        return copy
    }

    public func save(_ task: Task) async throws {
        var t = task
        if let current = try await repository.fetch(id: task.id) { t.savedAt = current.savedAt }
        guard !(t.isSaved && t.completed) else { throw TaskStoreError.savedItemRequiresReturn }
        t.tags = Self.canonicalTags(task.tags)
        t.notifyBefore = t.notifyBefore ?? notificationSettings.defaultReminder   // D-10: any write settles a legacy null
        t.updatedAt = clock()
        try TaskValidator.validate(t)
        try await upsertEnqueued(t, op: .update)
        await refreshReminder(t)
    }

    /// Writes (or clears) a top three pick on the row as it is now, not on a copy the caller read
    /// earlier, so an edit that landed in between survives. Does nothing for a row that is gone.
    public func setFocus(id: String, date: String?, rank: Int?) async throws {
        guard var current = try await repository.fetch(id: id) else { return }
        current.focusDate = date
        current.focusRank = rank
        try await save(current)
    }

    /// The editor's Save for an existing task (parity C10). Merges the fields the user changed onto
    /// the row as it is now, not the snapshot the editor opened with, so a completion, snooze, or
    /// pulled edit that landed while the sheet was open survives. `original` is the opened task as
    /// the editor would save it untouched (`EditorMerge.untouched`). Returns false and writes
    /// nothing when the task is no longer live (deleted, trashed, or archived meanwhile).
    @discardableResult
    public func saveEdits(_ edited: Task, openedAs original: Task) async throws -> Bool {
        guard let current = try await repository.fetch(id: original.id) else { return false }
        try await save(EditorMerge.merge(current: current, original: original, edited: edited))
        return true
    }

    public func toggleComplete(_ task: Task) async throws {
        let now = clock()
        // Decide the completion transition from the PERSISTED row, not the
        // (async-lagging) snapshot the caller holds — otherwise a double-fired
        // complete spawns duplicate recurrence instances (mirrors addDependency's
        // ground-truth read).
        let persisted = try await repository.fetch(id: task.id)
        guard !(persisted ?? task).isSaved else { throw TaskStoreError.savedItemRequiresReturn }
        let willComplete = !(persisted?.completed ?? task.completed)

        var t = persisted ?? task
        t.completed = willComplete
        t.completedAt = willComplete ? now : nil
        t.updatedAt = now
        try await upsertEnqueued(t, op: .update)

        if willComplete { await reminders.cancel(taskID: t.id) }
        else { await refreshReminder(t) }

        // Completing a recurring task spawns the next instance (product spec §6.5).
        guard willComplete,
              let next = RecurrenceEngine.spawnNext(from: t, now: now, newID: newID(), calendar: calendar)
        else { return }
        try await upsertEnqueued(next, op: .create)   // spawned recurrence instance is a NEW local task
        await refreshReminder(next)
    }

    public func move(_ task: Task, to quadrant: Quadrant) async throws {
        var t = try await repository.fetch(id: task.id) ?? task
        t.urgent = quadrant.isUrgent; t.important = quadrant.isImportant
        t.updatedAt = clock()
        try await upsertEnqueued(t, op: .update)
    }

    /// Soft delete: the row moves to the trash, recoverable for `TrashRetention.days`.
    ///
    /// The WIRE behaviour is deliberately unchanged — this still enqueues a `.delete` and
    /// still refuses to touch the row if that enqueue fails. Trash is device-local recovery
    /// layered over the same server delete the web client performs, so the two clients
    /// remain byte-identical on the wire while both now offer a way back.
    public func delete(_ task: Task) async throws {
        // One write reads the live row, moves it into Trash, queues the delete, and removes the task's
        // queued creates and updates. A removed row can't be re-queued by the next sync's seed, so a Trash
        // that landed without its delete would let the next pull resurrect the task. A failed write keeps
        // the row live.
        let trashedAt = clock()   // one reading for the Trash time and the delete's queue time
        let item = Self.makeQueueItem(task.id, .delete, payload: nil, at: trashedAt)
        do {
            try await trashRepository.trash(task, at: trashedAt, queueing: item)
        } catch {
            // Nothing landed, whichever part failed, so the user can retry. The cause is logged first,
            // because a lasting fault such as a full disk reads the same as a passing one to the user.
            Self.log.error("Trash write failed, task kept live: \(String(describing: type(of: error)), privacy: .public) \(String(describing: error))")
            throw TaskStoreError.deleteNotRecorded
        }
        onMutation?()
        await reminders.cancel(taskID: task.id)   // after the write commits, so a failed Trash leaves it armed
    }

    // MARK: Trash (soft delete, 30-day retention — see TrashRetention)

    /// Trashed tasks, newest first. Read on demand rather than observed: the trash is a
    /// settings-screen surface, not something the matrix renders.
    public func trashedTasks() async throws -> [ArchivedTask] {
        try await trashRepository.fetchAllStamped()
    }

    /// Archived tasks WITH their `archivedAt` stamp. `archivedTasks` (the observed snapshot)
    /// drops it; callers that need the age — backup, and any "archived N days ago" copy —
    /// use this instead.
    public func archivedTasksStamped() async throws -> [ArchivedTask] {
        try await archiveRepository.fetchAllStamped()
    }

    /// Move a task back out of the trash. Queues `.create`, as the web does, because the Trash's delete
    /// may already have removed the server copy. The same write removes the task's
    /// queued delete: a delete still waiting out a backoff would land after the create and take the
    /// task off every device. If the write fails, the task stays in Trash with its delete queued.
    public func restoreFromTrash(id: String) async throws {
        let queuedAt = clock()
        let restored = try await trashRepository.restore(id: id, queueing: { task in
            Self.makeQueueItem(task.id, .create, payload: task, at: queuedAt)
        })
        guard let task = restored else { return }
        onMutation?()
        await refreshReminder(task)
    }

    /// Permanently drop one trashed row. No enqueue: the server deleted it at trash time.
    public func deleteForever(id: String) async throws {
        try await trashRepository.deleteForever(id: id)
    }

    @discardableResult
    public func emptyTrash() async throws -> Int {
        try await trashRepository.empty()
    }

    /// Purge trashed rows past the retention window. Runs alongside the auto-archive sweep
    /// (launch + background refresh) rather than on an in-app timer.
    @discardableResult
    public func runTrashRetentionSweep() async throws -> Int {
        try await trashRepository.purge(before: TrashRetention.cutoff(now: clock(), calendar: calendar))
    }

    /// Set `snoozedUntil = now + preset`, clamped to the 1-year max (product spec §6.7).
    public func snooze(_ task: Task, by preset: SnoozePreset) async throws {
        var t = try await repository.fetch(id: task.id) ?? task
        let now = clock()
        let interval = min(preset.interval, FieldLimits.maxSnoozeInterval)
        t.snoozedUntil = now.addingTimeInterval(interval)
        t.updatedAt = now
        try await upsertEnqueued(t, op: .update)
        await refreshReminder(t)   // live impl schedules at snoozedUntil
    }

    /// Start a time-tracking entry; rejects a second concurrent timer (product spec §6.9).
    public func startTimer(_ task: Task) async throws {
        var t = try await repository.fetch(id: task.id) ?? task
        guard !t.isSaved else { throw TaskStoreError.savedItemRequiresReturn }
        let now = clock()
        t.timeEntries = try TimeTracking.start(t.timeEntries, now: now,
                                               newID: newID(size: IDGenerator.Size.timeEntry))
        t.updatedAt = now
        try await upsertEnqueued(t, op: .update)
    }

    /// Stop the running entry and recalculate `timeSpent` (product spec §6.9).
    public func stopTimer(_ task: Task, notes: String? = nil) async throws {
        var t = try await repository.fetch(id: task.id) ?? task
        let now = clock()
        t.timeEntries = try TimeTracking.stop(t.timeEntries, now: now, notes: notes)
        t.timeSpent = TimeTracking.timeSpentMinutes(t.timeEntries)
        t.updatedAt = now
        try await upsertEnqueued(t, op: .update)
    }

    private func newID(size: Int) -> String {
        size == IDGenerator.Size.task ? newID() : IDGenerator.generate(size: size)
    }

    // MARK: Subtasks (product spec §6.6)

    public func addSubtask(to task: Task, title: String) async throws {
        var t = task
        t.subtasks.append(Subtask(id: newID(), title: title, completed: false))
        try await persist(t)
    }

    public func toggleSubtask(in task: Task, subtaskID: String) async throws {
        var t = task
        guard let index = t.subtasks.firstIndex(where: { $0.id == subtaskID }) else { return }
        t.subtasks[index].completed.toggle()
        try await persist(t)
    }

    public func deleteSubtask(in task: Task, subtaskID: String) async throws {
        var t = task
        guard t.subtasks.contains(where: { $0.id == subtaskID }) else { return }
        t.subtasks.removeAll { $0.id == subtaskID }
        try await persist(t)
    }

    public func moveSubtask(in task: Task, fromOffsets: IndexSet, toOffset: Int) async throws {
        var t = task
        // `Array.move(fromOffsets:toOffset:)` is SwiftUI-only; implement it with
        // Foundation primitives so GSDStore stays SwiftUI-free.
        // Remove in reverse-index order to preserve stable indices during removal.
        let moved = fromOffsets.sorted(by: >).map { idx -> Subtask in
            let item = t.subtasks[idx]; t.subtasks.remove(at: idx); return item
        }.reversed()
        // Adjust destination: only source offsets strictly below toOffset have been
        // removed, shifting remaining elements left by exactly that count.
        let shift = fromOffsets.filter { $0 < toOffset }.count
        t.subtasks.insert(contentsOf: moved, at: toOffset - shift)
        try await persist(t)
    }

    // MARK: Dependencies (product spec §6.8)

    /// Add a dependency edge after validating it against the live graph (no
    /// self-reference, the id must exist, no cycle). Throws `DependencyError` on rejection.
    public func addDependency(_ dependencyID: String, to task: Task) async throws {
        let allTasks = try await repository.fetchAll()
        let graph = DependencyGraph(tasks: allTasks)
        try graph.validateAdd(dependency: dependencyID, to: task.id)
        var t = task
        guard !t.dependencies.contains(dependencyID) else { return }
        t.dependencies.append(dependencyID)
        try await persist(t)
    }

    public func removeDependency(_ dependencyID: String, from task: Task) async throws {
        var t = task
        guard t.dependencies.contains(dependencyID) else { return }
        t.dependencies.removeAll { $0 == dependencyID }
        try await persist(t)
    }

    /// Shared write path: stamp `updatedAt` and upsert. (Subtask/dependency edits do
    /// not re-validate field limits here — the editor's Save path does, via `save`.)
    private func persist(_ task: Task) async throws {
        var t = task
        if let current = try await repository.fetch(id: task.id) { t.savedAt = current.savedAt }
        t.updatedAt = clock()
        try await upsertEnqueued(t, op: .update)
    }

    private func refreshReminder(_ task: Task) async {
        if task.isSaved { await reminders.cancel(taskID: task.id) }
        else { await reminders.schedule(task) }
    }

    /// Enqueue a sync op for a local mutation (§7.5). Only an archive's `.delete` carries a payload. Best-effort —
    /// a queue failure must not fail the user's mutation (the next sync's seed/reconcile
    /// self-heals). Returns the queue-item id so a failed companion write can remove the orphan.
    @discardableResult
    private func enqueue(_ taskId: String, _ op: SyncQueueItem.Operation, payload: Task?, at stamp: Date? = nil,
                         clearingWrites: Bool = false) async -> String? {
        let item = Self.makeQueueItem(taskId, op, payload: payload, at: stamp ?? clock())
        do {
            if clearingWrites { try await syncQueue.enqueueClearingWrites(item) } else { try await syncQueue.enqueue(item) }
        } catch { return nil }
        onMutation?()
        return item.id
    }

    /// The one place a queue item is built: a fresh id and the clock reading in milliseconds. Nonisolated
    /// because Undo builds its item inside the trash repository's write, off the main actor.
    nonisolated private static func makeQueueItem(_ taskId: String, _ op: SyncQueueItem.Operation,
                                                  payload: Task?, at stamp: Date) -> SyncQueueItem {
        SyncQueueItem(id: IDGenerator.generate(size: IDGenerator.Size.task), taskId: taskId, operation: op,
                      timestamp: Int(stamp.timeIntervalSince1970 * 1000), payload: payload)
    }

    /// Race-proof write (design 2026-06-10 Fix E): persist the queue item BEFORE the task row.
    /// Both serialize through the same GRDB writer, so any task visible to a reconcile
    /// `fetchAll` already has queue protection. If the upsert then fails, the orphaned item is
    /// removed — an unpersisted task must not push a ghost create.
    private func upsertEnqueued(_ task: Task, op: SyncQueueItem.Operation) async throws {
        let queueItemId = await enqueue(task.id, op, payload: task)
        do {
            try await repository.upsert(task)
        } catch {
            if let queueItemId { try? await syncQueue.remove(id: queueItemId) }
            throw error
        }
    }

    // MARK: Reads

    public func tasks(in quadrant: Quadrant, showCompleted: Bool) -> [Task] {
        tasks
            .filter { !$0.isSaved && $0.quadrant == quadrant && (showCompleted || !$0.completed) }
            .sorted { a, b in a.completed == b.completed ? a.updatedAt > b.updatedAt : !a.completed }
    }

    /// Tasks matching a `FilterCriteria` (product spec §5.9), resolved with the store's
    /// injected clock/calendar. Pure/derived — delegates to `TaskFilter`; never mutates.
    public func tasks(matching criteria: FilterCriteria) -> [Task] {
        TaskFilter.apply(criteria, to: tasks, now: clock(), calendar: calendar)
    }

    /// The dashboard summary over the live task snapshot, resolved with the store's
    /// injected clock/calendar. Pure/derived — delegates to `AnalyticsEngine`; never mutates.
    public func analytics(trendDays: Int) -> AnalyticsSummary {
        AnalyticsEngine.compute(tasks: tasks, now: clock(), calendar: calendar, trendDays: trendDays)
    }

    // MARK: Smart views (custom CRUD + pinning)

    /// Pinned ids first (in pin order), then the 9 built-ins, then custom views — with
    /// pinned ids de-duplicated out of their home section (product spec §6.13).
    public var allViews: [SmartView] {
        let everything = BuiltInSmartViews.all + customViews
        let byID = Dictionary(everything.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let pinned = pinnedSmartViewIds.compactMap { byID[$0] }
        let pinnedSet = Set(pinned.map(\.id))
        let rest = everything.filter { !pinnedSet.contains($0.id) }
        return pinned + rest
    }

    public var pinnedViews: [SmartView] {
        let byID = Dictionary((BuiltInSmartViews.all + customViews).map { ($0.id, $0) },
                              uniquingKeysWith: { a, _ in a })
        return pinnedSmartViewIds.compactMap { byID[$0] }
    }

    public func createView(name: String, icon: String, criteria: FilterCriteria) async throws {
        let now = clock()
        let view = SmartView(id: newID(), name: name, icon: icon, criteria: criteria, isBuiltIn: false)
        try await smartViewRepository.upsert(view, createdAt: now, updatedAt: now)
    }

    /// Update a custom view's name/icon/criteria, stamping `updatedAt` via the clock.
    /// `createdAt` is re-stamped to `now` on edit (the `SmartView` domain model doesn't
    /// carry it, and UI ordering uses `updatedAt`) — see the note below.
    public func updateView(_ view: SmartView) async throws {
        let now = clock()
        try await smartViewRepository.upsert(view, createdAt: now, updatedAt: now)
    }

    public func deleteView(id: String) async throws {
        try await smartViewRepository.delete(id: id)
        unpin(id)   // a deleted view can't stay pinned
    }

    // MARK: Pinning (App-Group UserDefaults; ordered, capped at SmartViewPinning.maxPins)

    // pinnedIDs is the reactive source of truth (@Observable tracks it); defaults is
    // the persistence backing. Both are kept in sync on every mutation.
    public var pinnedSmartViewIds: [String] { pinnedIDs }

    public func pin(_ id: String) {
        let newList = SmartViewPinning.pin(id, in: pinnedIDs)
        pinnedIDs = newList
        defaults.set(newList, forKey: AppGroupDefaults.Key.pinnedSmartViewIds)
    }
    public func unpin(_ id: String) {
        let newList = SmartViewPinning.unpin(id, in: pinnedIDs)
        pinnedIDs = newList
        defaults.set(newList, forKey: AppGroupDefaults.Key.pinnedSmartViewIds)
    }
    public func reorderPins(fromOffsets: IndexSet, toOffset: Int) {
        let newList = SmartViewPinning.reorder(pinnedIDs, fromOffsets: fromOffsets, toOffset: toOffset)
        pinnedIDs = newList
        defaults.set(newList, forKey: AppGroupDefaults.Key.pinnedSmartViewIds)
    }

    // MARK: Archive

    /// Move a task into the archive (removed from active). Goes through the archive
    /// repository's single-transaction move; the observers refresh `tasks`/`archivedTasks`.
    /// Archiving also deletes the server copy, as web and Android do and product spec §6.12 says
    /// (parity B-43): the archive row lives on this device only, other devices drop the task, and
    /// `restore` re-uploads it. Until 2026-10-13 archive was device-local, which left an archived
    /// task active on every other client.
    ///
    /// Unlike `delete`, the row moves BEFORE the delete is queued. The two are separate writes, and
    /// the database can be suspended between them in the background. Moving first means a failure
    /// can at worst leave an archived task whose server copy survives. Queuing first could leave a
    /// delete pending for a task that is still live, and once it pushed, deletion reconcile would
    /// remove that task with no archive or trash copy. If the queue write fails, the task goes
    /// back to active and nothing changes on the server.
    public func archive(_ task: Task) async throws {
        let task = try await repository.fetch(id: task.id) ?? task
        // One clock reading for `archivedAt` and the delete's queue time. Two readings let a write land
        // between them: the pull would see it as newer than the archive and bring the task back, while
        // the push sees it as older than the delete and sends it.
        let archivedAt = clock()
        try await archiveRepository.archive(task, at: archivedAt)
        // The delete carries the task as archived, so push can skip it if the server copy moved on (B-47).
        // The delete and the removal of the task's queued writes are one write: a failure restores the task.
        guard await enqueue(task.id, .delete, payload: task, at: archivedAt, clearingWrites: true) != nil else {
            try? await archiveRepository.restore(id: task.id)
            throw TaskStoreError.archiveNotRecorded
        }
        await reminders.cancel(taskID: task.id)   // an archived task must not fire a reminder
    }

    /// Restore an archived task to active, stamping `updatedAt` so it sorts fresh.
    /// Two writes: the repository re-inserts the stored row, then we upsert the freshened
    /// `updatedAt` (the active observer coalesces both into one snapshot). The task is active again,
    /// so it enqueues `.update`, which re-uploads it after archiving deleted the server copy and
    /// keeps deletion-reconcile from removing it. The archive membership itself never syncs.
    public func restore(_ task: Task) async throws {
        var t = task
        t.updatedAt = clock()
        try await archiveRepository.restore(id: task.id)
        try await upsertEnqueued(t, op: .update)
    }

    public func deletePermanently(_ task: Task) async throws {
        try await archiveRepository.deletePermanently(id: task.id)
    }

    /// Archive every completed task older than the configured threshold — but only when
    /// auto-archive is enabled. Pure selection via `AutoArchive`; gating lives here. Each task goes
    /// through `archive`, so it also leaves the server.
    public func runAutoArchiveSweep() async throws {
        let settings = archiveSettings
        guard settings.autoEnabled else { return }
        let allTasks = try await repository.fetchAll()
        let toArchive = AutoArchive.tasksToArchive(allTasks, afterDays: settings.afterDays,
                                                   now: clock(), calendar: calendar)
        for task in toArchive { try await archive(task) }
    }

    // MARK: Archive settings (App-Group UserDefaults; design-spec scope call)

    public var archiveSettings: ArchiveSettings {
        get {
            ArchiveSettings(
                autoEnabled: defaults.bool(forKey: AppGroupDefaults.Key.archiveAutoEnabled),
                afterDays: defaults.object(forKey: AppGroupDefaults.Key.archiveAfterDays) as? Int ?? 30
            )
        }
        set {
            defaults.set(newValue.autoEnabled, forKey: AppGroupDefaults.Key.archiveAutoEnabled)
            defaults.set(newValue.afterDays, forKey: AppGroupDefaults.Key.archiveAfterDays)
        }
    }

    // MARK: Notification settings (App-Group UserDefaults; mirrors archiveSettings, product spec §5.4)

    /// Read `NotificationSettings` from a `UserDefaults` suite without a store instance — used
    /// by the App's live scheduler (which captures the App-Group suite directly to avoid a
    /// store-construction cycle). The instance getter delegates here so the shape can't drift.
    /// `nonisolated` so it can be called from the scheduler's non-MainActor `@Sendable` closure.
    nonisolated public static func readNotificationSettings(from defaults: UserDefaults) -> NotificationSettings {
        NotificationSettings(
            enabled: defaults.object(forKey: AppGroupDefaults.Key.notificationsEnabled) as? Bool ?? true,
            defaultReminder: defaults.object(forKey: AppGroupDefaults.Key.notificationDefaultReminder) as? Int ?? 15,
            soundEnabled: defaults.object(forKey: AppGroupDefaults.Key.notificationSoundEnabled) as? Bool ?? true,
            quietHoursStart: defaults.string(forKey: AppGroupDefaults.Key.notificationQuietHoursStart),
            quietHoursEnd: defaults.string(forKey: AppGroupDefaults.Key.notificationQuietHoursEnd),
            permissionAsked: defaults.bool(forKey: AppGroupDefaults.Key.notificationPermissionAsked)
        )
    }

    public var notificationSettings: NotificationSettings {
        get { TaskStore.readNotificationSettings(from: defaults) }
        set {
            defaults.set(newValue.enabled, forKey: AppGroupDefaults.Key.notificationsEnabled)
            defaults.set(newValue.defaultReminder, forKey: AppGroupDefaults.Key.notificationDefaultReminder)
            defaults.set(newValue.soundEnabled, forKey: AppGroupDefaults.Key.notificationSoundEnabled)
            setOrRemove(newValue.quietHoursStart, forKey: AppGroupDefaults.Key.notificationQuietHoursStart)
            setOrRemove(newValue.quietHoursEnd, forKey: AppGroupDefaults.Key.notificationQuietHoursEnd)
            defaults.set(newValue.permissionAsked, forKey: AppGroupDefaults.Key.notificationPermissionAsked)
        }
    }

    private func setOrRemove(_ value: String?, forKey key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// Pending-notification budget for a resync, under iOS's 64-request limit.
    static let maxScheduledReminders = 60

    /// Recompute the app-icon badge over the live snapshot and forward it (product spec §9.4).
    /// Uses the pure `ReminderMath.badgeCount` (the only scheduling math the store touches —
    /// it returns an `Int`, so `GSDStore` stays free of `UserNotifications`).
    public func refreshBadge() async {
        // Launch calls this before the observer's first snapshot, when `tasks` is still empty and
        // would clear the badge (B-62). Read the rows until the snapshot arrives, as
        // `resyncReminders` does; a failed read leaves the badge as it is.
        let live: [Task]
        if hasLoadedTasks {
            live = tasks
        } else {
            guard let rows = try? await repository.fetchAll() else { return }
            live = rows
        }
        let count = ReminderMath.badgeCount(tasks: live, now: clock(), calendar: calendar)
        await reminders.setBadge(count)
    }

    /// Rebuild reminder + badge state from the store (design 2026-06-10 Fix A).
    /// Repository-direct writes — sync pull, SSE, deletion-reconcile — never pass through the
    /// §9.1 mutation hooks, so remote changes leave reminders stale on this device. The App
    /// calls this (debounced) whenever the task set changes, and after background refresh.
    /// Idempotent: `schedule()` uses the stable `task-<id>` identifier, so re-scheduling replaces
    /// rather than duplicates. The
    /// eligibility pre-filter bounds notification-center IPC to reminder-bearing tasks;
    /// `schedule()` keeps final say (quiet hours, past-due → cancel).
    public func resyncReminders() async {
        // The rows, not the observed snapshot: background refresh can run before any scene has
        // started observation, and an empty snapshot would cancel every reminder and schedule
        // none (IOS-CAP-BG). A failed read leaves the pending reminders as they are.
        guard let rows = try? await repository.fetchAll() else { return }
        await reminders.cancelAll()
        await reminders.rescheduleSweepReminder()   // cancelAll also removed the repeating sweep reminder
        for task in soonestReminderTasks(rows) { await refreshReminder(task) }
        await refreshBadge()
    }

    /// iOS keeps 64 pending notification requests and does not document which survive, so the
    /// sweep picks: the soonest `maxScheduledReminders` by `ReminderMath.nextFire` (the one fire
    /// rule: all-day hour, snooze, quiet hours). A task with no future fire takes no slot. Equal
    /// fire times break by id so every resync picks the same tasks (Android `ReminderPlanner.soonest`).
    /// 60 leaves room for single-task edits between resyncs. Tasks past the cap wait for the next
    /// resync, which runs on store changes and launch.
    private func soonestReminderTasks(_ rows: [Task]) -> [Task] {
        let settings = notificationSettings
        let inputs = ReminderMath.Inputs(masterEnabled: settings.enabled, defaultReminder: settings.defaultReminder)
        let now = clock()
        return rows
            .compactMap { task -> (task: Task, fire: Date)? in
                guard !task.isSaved,
                      let fire = ReminderMath.nextFire(for: task, inputs: inputs,
                                                       quietStart: settings.quietHoursStart,
                                                       quietEnd: settings.quietHoursEnd,
                                                       now: now, calendar: calendar)
                else { return nil }
                return (task, fire)
            }
            .sorted { ($0.fire, $0.task.id) < ($1.fire, $1.task.id) }
            .prefix(Self.maxScheduledReminders)
            .map(\.task)
    }

    /// Request OS notification authorization (contextual — product spec §9.2) and stamp
    /// `permissionAsked`. Routes through the injected scheduler so `GSDStore` stays free of
    /// `UserNotifications`. Returns whether reminders are authorized after the request. The
    /// scheduler's own `requestAuthorizationIfNeeded` no-ops when already determined, so calling
    /// this repeatedly (e.g. on every editor enable) only prompts once.
    @discardableResult
    public func requestNotificationAuthorization() async -> Bool {
        let granted = await reminders.requestAuthorizationIfNeeded()
        var settings = notificationSettings
        settings.permissionAsked = true
        notificationSettings = settings
        return granted
    }

    // MARK: Bulk operations (multi-select; each op is per-task, validated, stamps updatedAt)

    private func selectedTasks(_ ids: Set<String>) -> [Task] {
        tasks.filter { ids.contains($0.id) }
    }

    @discardableResult
    public func bulkComplete(ids: Set<String>) async throws -> BulkActionResult {
        await bulkApply(ids: ids) { task in
            if !task.completed {
                try await toggleComplete(task)   // stamps completedAt/updatedAt + spawns recurrence
            }
        }
    }
    @discardableResult
    public func bulkMove(ids: Set<String>, to quadrant: Quadrant) async throws -> BulkActionResult {
        await bulkApply(ids: ids) { task in try await move(task, to: quadrant) }
    }
    @discardableResult
    public func bulkAddTags(ids: Set<String>, tags newTags: [String]) async throws -> BulkActionResult {
        await bulkApply(ids: ids) { task in
            var t = task
            let canonicalNewTags = Self.canonicalTags(newTags)
            let merged = t.tags + canonicalNewTags.filter { !t.tags.contains($0) }
            t.tags = merged
            try await save(t)             // save validates (tag count/length) + stamps updatedAt
        }
    }
    @discardableResult
    public func bulkRemoveTags(ids: Set<String>, tags removeTags: [String]) async throws -> BulkActionResult {
        let toRemove = Set(Self.canonicalTags(removeTags))
        return await bulkApply(ids: ids) { task in
            var t = task
            t.tags.removeAll { toRemove.contains($0) }
            try await save(t)
        }
    }
    @discardableResult
    public func bulkSetDue(ids: Set<String>, to dueDate: Date?) async throws -> BulkActionResult {
        await bulkApply(ids: ids) { task in
            var t = task
            t.dueDate = dueDate
            try await save(t)
        }
    }
    @discardableResult
    public func bulkDelete(ids: Set<String>) async throws -> BulkActionResult {
        await bulkApply(ids: ids) { task in try await delete(task) }
    }

    private func bulkApply(
        ids: Set<String>,
        operation: (Task) async throws -> Void
    ) async -> BulkActionResult {
        let selected = selectedTasks(ids)
        let selectedIDs = Set(selected.map(\.id))
        var completedIDs = ids.subtracting(selectedIDs)
        var failures: [BulkActionFailure] = []

        for task in selected {
            do {
                try await operation(task)
                completedIDs.insert(task.id)
            } catch {
                failures.append(BulkActionFailure(taskID: task.id, message: error.localizedDescription))
            }
        }

        return BulkActionResult(completedIDs: completedIDs, failures: failures)
    }

    // MARK: Data (export / import / reset)

    public enum ImportMode: Sendable { case replace, merge }

    /// Serialize every user-owned store to a `TaskExport` JSON payload (design-spec §3),
    /// in the web client's envelope shape so either client can restore the other's backup.
    ///
    /// Through 2.2.0 this wrote `tasks` alone, which silently dropped the archive, custom
    /// smart views and settings from every backup a user had ever taken — the same failure
    /// the web app fixed in its ADR 0014. Async because the archive and view stores are
    /// behind repositories.
    public func exportJSON() async throws -> Data {
        let export = TaskExport(
            tasks: tasks,
            exportedAt: clock(),
            archivedTasks: try await archiveRepository.fetchAllStamped(),
            deletedTasks: try await trashRepository.fetchAllStamped(),
            smartViews: try await smartViewRepository.fetchAllForBackup(),
            notificationSettings: NotificationSettingsWire(notificationSettings, updatedAt: clock()),
            archiveSettings: ArchiveSettingsWire(autoEnabled: archiveSettings.autoEnabled,
                                                 afterDays: archiveSettings.afterDays),
            appPreferences: AppPreferencesWire(pinnedSmartViewIds: pinnedSmartViewIds,
                                               maxPinnedViews: SmartViewPinning.maxPins))
        return try TaskExport.encode(export)
    }

    /// Parse and persist an import. Limits and lenient decode live in `TaskImporter`. Returns the parse
    /// result so the UI can report the skipped count. Each imported task gets a queued `.update`, so it
    /// pushes and survives deletion reconcile.
    ///
    /// Replace is one write. It queues those updates and a `.delete` for each task the backup leaves
    /// out, read in that write, removes the left-out tasks' queued creates and updates, and swaps the
    /// task table. If the write fails, nothing changes. Then the backup's companion stores are restored, and the app
    /// drains the deletes through `SyncCoordinator.flushAfterReplace`.
    ///
    /// Merge regenerates colliding ids and remaps references, then upserts each task with a fresh
    /// `updatedAt`.
    @discardableResult
    public func importTasks(_ data: Data, mode: ImportMode) async throws -> ImportResult {
        switch mode {
        case .replace:
            let result = try TaskImporter.replace(from: data)
            let now = clock()
            // D3: the import restores the backup's settings, so its default is the one in effect after.
            let defaultReminder = result.notificationSettings?.defaultReminder ?? notificationSettings.defaultReminder
            let stamped = result.tasks.map { task -> Task in
                var t = task; t.updatedAt = now
                t.notifyBefore = t.notifyBefore ?? defaultReminder   // D-10: a backup with no offset
                return t
            }
            // §3.4: left-out tasks are deleted remotely too. The app drains those deletes right after,
            // under the pull-suppression gate, so a create or update still queued for one would find no
            // record later and POST it back. The same write clears them (I3). It also reads which tasks
            // are left out, so a task saved after this point is deleted like the rest.
            let items = stamped.map { Self.makeQueueItem($0.id, .update, payload: $0, at: now) }
            // A task the backup lists but the parse skipped isn't left out, so it keeps its row.
            try await repository.replaceAll(stamped, queueing: items, sparing: result.skippedTaskIDs,
                                            deletingLeftOut: { id in
                Self.makeQueueItem(id, .delete, payload: nil, at: now)
            })
            onMutation?()
            try await restoreCompanionStores(result, mode: .replace)
            return result
        case .merge:
            // An id in the archive or trash is taken too. A backup task that reused one would put
            // the id in two lifecycle tables, so it gets a new id like any other collision.
            let existing = Set(try await repository.fetchAll().map(\.id))
                .union(try await archiveRepository.fetchAll().map(\.id))
                .union(try await trashRepository.fetchAll().map(\.id))
            let result = try TaskImporter.merge(from: data, existingIDs: existing, newID: { self.newID() })
            let defaultReminder = result.notificationSettings?.defaultReminder ?? notificationSettings.defaultReminder
            for task in result.tasks {
                var t = task; t.updatedAt = clock()
                t.notifyBefore = t.notifyBefore ?? defaultReminder
                try await upsertEnqueued(t, op: .update)
            }
            try await restoreCompanionStores(result, mode: .merge)
            return result
        }
    }

    /// Write back the non-task stores a backup carried: archive, trash, custom smart
    /// views, the two settings singletons and pinned view ids.
    ///
    /// A nil store means the backup said nothing about it, and is left untouched — the
    /// distinction that lets an old tasks-only export restore without wiping the archive.
    /// An empty array is a statement and does clear, but only under `.replace`.
    ///
    /// None of this enqueues. Archive and trash membership is device-local state that has
    /// no column in the §7.1 wire model, and the settings singletons never sync at all;
    /// the tasks themselves were already enqueued by the caller.
    private func restoreCompanionStores(_ result: ImportResult, mode: ImportMode) async throws {
        try await restoreLifecycleStores(result, mode: mode)

        if let views = result.smartViews {
            if mode == .replace {
                for existing in try await smartViewRepository.fetchAll() {
                    try await smartViewRepository.delete(id: existing.id)
                }
            }
            for wire in views where !wire.isBuiltIn {
                let view = SmartView(id: wire.id, name: wire.name, icon: wire.icon ?? "line.3.horizontal.decrease.circle",
                                     criteria: wire.criteria, isBuiltIn: false)
                try await smartViewRepository.upsert(view, createdAt: wire.createdAt, updatedAt: wire.updatedAt)
            }
        }

        if let settings = result.notificationSettings { notificationSettings = settings }
        if let archive = result.archiveSettings {
            archiveSettings = ArchiveSettings(autoEnabled: archive.autoEnabled, afterDays: archive.afterDays)
        }
        if let pins = result.pinnedSmartViewIds {
            pinnedIDs = Array(pins.prefix(SmartViewPinning.maxPins))
            defaults.set(pinnedIDs, forKey: AppGroupDefaults.Key.pinnedSmartViewIds)
        }
    }

    /// The archive and the trash a backup carried.
    ///
    /// An id lives in one lifecycle table (web ADR 0013 and 0015, `applyArchivedTasks` and
    /// `applyTrashedTasks`). The archive and trash writes also delete the live row, so a backup
    /// row is skipped when its id is live: bringing an old tombstone back over live work loses
    /// data, and dropping a redundant tombstone doesn't. Under `.merge` the device's own archive
    /// or trash row wins too, with its content and its retention clock.
    private func restoreLifecycleStores(_ result: ImportResult, mode: ImportMode) async throws {
        let liveIDs = Set(try await repository.fetchAll().map(\.id))
        if mode == .replace { try await clearTombstones(of: liveIDs) }
        // A skipped task's only copy can sit in the archive or trash. Replace keeps it there too.
        let spared = result.skippedTaskIDs
        if let archived = result.archivedTasks {
            try await restoreArchive(archived, mode: mode, liveIDs: liveIDs, sparing: spared)
        }
        if let trashed = result.deletedTasks {
            try await restoreTrash(trashed, mode: mode, liveIDs: liveIDs, sparing: spared)
        }
    }

    /// A backup that says nothing about the archive or trash leaves them in place, but a task it
    /// restores as live can't also keep a row there.
    private func clearTombstones(of liveIDs: Set<String>) async throws {
        for task in try await archiveRepository.fetchAll() where liveIDs.contains(task.id) {
            try await archiveRepository.deletePermanently(id: task.id)
        }
        for task in try await trashRepository.fetchAll() where liveIDs.contains(task.id) {
            try await trashRepository.deleteForever(id: task.id)
        }
    }

    private func restoreArchive(_ archived: [ArchivedTask], mode: ImportMode, liveIDs: Set<String>,
                                sparing: Set<String>) async throws {
        if mode == .replace {
            for existing in try await archiveRepository.fetchAll() where !sparing.contains(existing.id) {
                try await archiveRepository.deletePermanently(id: existing.id)
            }
        }
        let localArchive = Set(try await archiveRepository.fetchAll().map(\.id))
        let localTrash = Set(try await trashRepository.fetchAll().map(\.id))
        for row in archived where !liveIDs.contains(row.task.id) {
            if mode == .merge, localArchive.contains(row.task.id) || localTrash.contains(row.task.id) { continue }
            if localTrash.contains(row.task.id) { try await trashRepository.deleteForever(id: row.task.id) }
            try await archiveRepository.archive(row.task, at: row.stampedAt)
        }
    }

    private func restoreTrash(_ trashed: [ArchivedTask], mode: ImportMode, liveIDs: Set<String>,
                              sparing: Set<String>) async throws {
        if mode == .replace {
            for existing in try await trashRepository.fetchAll() where !sparing.contains(existing.id) {
                try await trashRepository.deleteForever(id: existing.id)
            }
        }
        let archivedIDs = Set(try await archiveRepository.fetchAll().map(\.id))
        let localTrash = Set(try await trashRepository.fetchAll().map(\.id))
        for row in trashed where !liveIDs.contains(row.task.id) && !archivedIDs.contains(row.task.id) {
            if localTrash.contains(row.task.id) { continue }
            try await trashRepository.trash(row.task, at: row.stampedAt)
        }
    }

    /// Erase all app data EXCEPT the theme (design-spec §3 reset scope call): clears tasks,
    /// archived tasks, custom smart views, pinning, archive settings — and the sync queue +
    /// scheduled reminders. The queue clear matters even signed-out: stale queued mutations
    /// would otherwise re-create every "erased" task on the server at the next sign-in.
    /// `appTheme` + `hasOnboarded` live in the App layer's `@AppStorage` and are intentionally
    /// untouched.
    public func eraseAllData() async throws {
        try await repository.replaceAll([])
        for archived in try await archiveRepository.fetchAll() {
            try await archiveRepository.deletePermanently(id: archived.id)
        }
        // "Erase all data" must mean all of it — leaving the trash behind would keep a
        // recoverable copy of tasks the user just asked to be rid of.
        _ = try await trashRepository.empty()
        for view in try await smartViewRepository.fetchAll() {
            try await smartViewRepository.delete(id: view.id)
        }
        for item in try await syncQueue.all() {
            try await syncQueue.remove(id: item.id)
        }
        await reminders.cancelAll()
        await reminders.setBadge(0)
        pinnedIDs = []
        defaults.removeObject(forKey: AppGroupDefaults.Key.pinnedSmartViewIds)
        defaults.removeObject(forKey: AppGroupDefaults.Key.archiveAutoEnabled)
        defaults.removeObject(forKey: AppGroupDefaults.Key.archiveAfterDays)
        defaults.removeObject(forKey: AppGroupDefaults.Key.resurrectOnSight)   // resurrect on sight, rule 2
        FeedbackLocalState.reset(in: feedbackDefaults)
        WeeklySweepSettings.reset(in: defaults)
    }
}
