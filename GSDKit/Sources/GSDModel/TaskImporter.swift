import Foundation

public enum ImportError: Error, Equatable {
    case payloadTooLarge(bytes: Int)
    case tooManyTasks(count: Int)
    case malformed(String)
}

/// The outcome of a pure import parse: tasks to write, the count of active, archived,
/// or trashed rows skipped during decoding or validation, and every other user-owned
/// store the envelope carried.
///
/// Each extra store is OPTIONAL and nil means "the backup said nothing about it" — the
/// store must leave that table alone rather than clearing it. An empty array is a
/// different statement: it means the backup genuinely holds none.
public struct ImportResult: Equatable, Sendable {
    public let tasks: [Task]
    public let skipped: Int
    /// Ids of tasks the backup lists, as live, archived, or trashed, but the parse skipped. A
    /// Replace must not read such a task as left out of the backup and delete this device's copy,
    /// whichever table holds it.
    public let skippedTaskIDs: Set<String>
    public let archivedTasks: [ArchivedTask]?
    public let deletedTasks: [ArchivedTask]?
    public let smartViews: [SmartViewWire]?
    public let notificationSettings: NotificationSettings?
    public let archiveSettings: (autoEnabled: Bool, afterDays: Int)?
    public let pinnedSmartViewIds: [String]?

    public init(tasks: [Task], skipped: Int,
                skippedTaskIDs: Set<String> = [],
                archivedTasks: [ArchivedTask]? = nil,
                deletedTasks: [ArchivedTask]? = nil,
                smartViews: [SmartViewWire]? = nil,
                notificationSettings: NotificationSettings? = nil,
                archiveSettings: (autoEnabled: Bool, afterDays: Int)? = nil,
                pinnedSmartViewIds: [String]? = nil) {
        self.tasks = tasks
        self.skipped = skipped
        self.skippedTaskIDs = skippedTaskIDs
        self.archivedTasks = archivedTasks
        self.deletedTasks = deletedTasks
        self.smartViews = smartViews
        self.notificationSettings = notificationSettings
        self.archiveSettings = archiveSettings
        self.pinnedSmartViewIds = pinnedSmartViewIds
    }

    public static func == (a: ImportResult, b: ImportResult) -> Bool {
        a.tasks == b.tasks && a.skipped == b.skipped && a.skippedTaskIDs == b.skippedTaskIDs
            && a.archivedTasks == b.archivedTasks && a.deletedTasks == b.deletedTasks
            && a.smartViews == b.smartViews && a.notificationSettings == b.notificationSettings
            && a.archiveSettings?.autoEnabled == b.archiveSettings?.autoEnabled
            && a.archiveSettings?.afterDays == b.archiveSettings?.afterDays
            && a.pinnedSmartViewIds == b.pinnedSmartViewIds
    }
}

/// Pure import parsing (design-spec §3): lenient per-task decode (unknown keys ignored,
/// missing optionals defaulted, a structurally-broken task skipped+counted), enforced
/// limits, and the two import modes. `merge` regenerates colliding ids and remaps internal
/// references; `replace` returns the parsed set verbatim. The store does the writing.
public enum TaskImporter {
    public static let maxImportTasks = 10_000
    public static let maxImportBytes = 10 * 1024 * 1024   // ~10 MB

    /// Replace-mode parse: validate limits + lenient-decode; return the set as-is.
    ///
    /// A file that lists rows and yields none isn't a backup this app can restore, such as another
    /// app's export. Replace deletes every task the file doesn't name, here and on the server, so
    /// it's refused as an unreadable file. An empty list is still a backup of nothing.
    public static func replace(from data: Data) throws -> ImportResult {
        try parse(data, refusingWhenNothingImports: true)
    }

    /// Merge-mode parse: as `replace`, then two-phase id-remap of any task whose id
    /// collides with an existing store id, remapping `dependencies`/`parentTaskId`
    /// references through the complete map (forward references handled).
    public static func merge(from data: Data, existingIDs: Set<String>,
                             newID: () -> String) throws -> ImportResult {
        let parsed = try parse(data)

        // Phase 1: assign new ids to colliding imported tasks; a new id must collide with
        // neither existing ids, other imported ids, nor already-assigned new ids.
        var reserved = existingIDs.union(parsed.tasks.map(\.id))
        var remap: [String: String] = [:]
        for task in parsed.tasks where existingIDs.contains(task.id) {
            var candidate = newID()
            while reserved.contains(candidate) { candidate = newID() }
            remap[task.id] = candidate
            reserved.insert(candidate)
        }

        // Phase 2: rewrite ids + internal references through the complete map.
        let remapped = parsed.tasks.map { task -> Task in
            var t = task
            t.id = remap[task.id] ?? task.id
            t.dependencies = task.dependencies.map { remap[$0] ?? $0 }
            if let p = task.parentTaskId { t.parentTaskId = remap[p] ?? p }
            return t
        }
        return ImportResult(tasks: remapped, skipped: parsed.skipped,
                            skippedTaskIDs: parsed.skippedTaskIDs,
                            archivedTasks: parsed.archivedTasks, deletedTasks: parsed.deletedTasks,
                            smartViews: parsed.smartViews,
                            notificationSettings: parsed.notificationSettings,
                            archiveSettings: parsed.archiveSettings,
                            pinnedSmartViewIds: parsed.pinnedSmartViewIds)
    }

    // MARK: parsing

    /// Decode the envelope leniently: read `tasks` as raw JSON values, decode each task
    /// independently (skip+count failures), enforce the byte + count limits.
    private static func parse(_ data: Data, refusingWhenNothingImports: Bool = false) throws -> ImportResult {
        guard data.count <= maxImportBytes else { throw ImportError.payloadTooLarge(bytes: data.count) }

        // Decode the envelope structurally, leaving `tasks` as opaque per-task containers
        // so one bad task doesn't fail the whole decode.
        let envelope: LenientEnvelope
        do {
            envelope = try TaskExport.decoder().decode(LenientEnvelope.self, from: data)
        } catch {
            throw ImportError.malformed("\(error)")
        }

        // Count every task-bearing store: a lossless backup carries archived and
        // deleted tasks too, and the cap exists to bound total records written.
        let totalTaskRecords = envelope.tasks.count
            + (envelope.archivedTasks?.count ?? 0)
            + (envelope.deletedTasks?.count ?? 0)
        guard totalTaskRecords <= maxImportTasks else {
            throw ImportError.tooManyTasks(count: totalTaskRecords)
        }

        var tasks: [Task] = []
        var skipped = 0
        var skippedTaskIDs: Set<String> = []
        for raw in envelope.tasks {
            // Imported files are untrusted: a task must satisfy the same `TaskValidator`
            // invariants every other write path enforces (else import becomes a back door
            // for unbounded fields that then sync ecosystem-wide). Invalid → skip + count.
            if let task = raw.decoded, (try? TaskValidator.validate(task)) != nil {
                tasks.append(task)
            } else {
                skipped += 1
                if let id = raw.id { skippedTaskIDs.insert(id) }
            }
        }
        // Companion stores are restored directly by the store, so validate their tasks
        // here too and include every dropped row in the import feedback.
        func validated(_ rows: [LenientArchived]?) -> [ArchivedTask]? {
            rows?.compactMap { raw in
                guard let row = raw.decoded, (try? TaskValidator.validate(row.task)) != nil else {
                    skipped += 1
                    if let id = raw.id { skippedTaskIDs.insert(id) }   // the backup lists it here too
                    return nil
                }
                return row
            }
        }
        let archived = validated(envelope.archivedTasks)
        let deleted = validated(envelope.deletedTasks)
        // An archived or trashed row whose id the file also lists unreadable doesn't count. Replace
        // keeps this device's copy of that task, and the kept copy wins over the row.
        func landing(_ rows: [ArchivedTask]?) -> Int {
            rows?.count { !skippedTaskIDs.contains($0.task.id) } ?? 0
        }
        let imported = tasks.count + landing(archived) + landing(deleted)
        if refusingWhenNothingImports, totalTaskRecords > 0, imported == 0 {
            throw ImportError.malformed("none of the \(totalTaskRecords) task rows could be read")
        }
        let (views, droppedViewIDs) = admittedSmartViews(envelope.smartViews, skipped: &skipped)
        return ImportResult(
            tasks: tasks, skipped: skipped,
            skippedTaskIDs: skippedTaskIDs,
            archivedTasks: archived,
            deletedTasks: deleted,
            smartViews: views,
            notificationSettings: envelope.notificationSettings?.settings,
            archiveSettings: envelope.archiveSettings.map { ($0.enabled, $0.archiveAfterDays) },
            // A pin to a dropped view would hold a slot with nothing behind it. Filter before
            // capping so the freed slot goes to the next pin.
            pinnedSmartViewIds: envelope.appPreferences.map {
                Array($0.pinnedSmartViewIds.filter { !droppedViewIDs.contains($0) }
                    .prefix(SmartViewLimits.maxPinned))
            })
    }

    /// Drops custom views that break a bound and any past the cap, counting each drop.
    /// Built-ins are derived at read time and never stored, so they pass through uncounted
    /// (the store ignores them).
    private static func admittedSmartViews(_ views: [SmartViewWire]?, skipped: inout Int) -> (views: [SmartViewWire]?, droppedIDs: Set<String>) {
        guard let views else { return (nil, []) }
        var admitted: [SmartViewWire] = []
        var dropped: Set<String> = []
        var customCount = 0
        for view in views {
            if view.isBuiltIn { admitted.append(view); continue }
            guard SmartViewLimits.isWithinBounds(view), customCount < SmartViewLimits.maxViews else {
                skipped += 1
                dropped.insert(view.id)
                continue
            }
            customCount += 1
            admitted.append(view)
        }
        // An id that is dropped in one row but admitted in another still has a view behind it.
        return (admitted, dropped.subtracting(admitted.map(\.id)))
    }

    /// Envelope whose `tasks` are decoded one-at-a-time via `LenientTask` so a single
    /// malformed entry is isolated. Unknown envelope keys are ignored by `Codable` default.
    private struct LenientEnvelope: Decodable {
        let tasks: [LenientTask]
        // Absent stays nil ("the backup says nothing"); a present-but-broken ROW inside a
        // store is dropped by `compactMap` rather than failing the whole import, matching
        // how a broken task entry is handled.
        let archivedTasks: [LenientArchived]?
        let deletedTasks: [LenientArchived]?
        let smartViews: [SmartViewWire]?
        let notificationSettings: NotificationSettingsWire?
        let archiveSettings: ArchiveSettingsWire?
        let appPreferences: AppPreferencesWire?
    }
    /// Per-row isolation for an archived/trashed entry, mirroring `LenientTask`.
    private struct LenientArchived: Decodable {
        let decoded: ArchivedTask?
        /// Read on its own, as `LenientTask.id` is.
        let id: String?
        private enum IDKey: String, CodingKey { case id }
        init(from decoder: Decoder) throws {
            decoded = try? ArchivedTask(from: decoder)
            id = decoded?.task.id ?? (try? decoder.container(keyedBy: IDKey.self).decode(String.self, forKey: .id))
        }
    }
    /// Wraps a per-task decode attempt. `Task` already defaults its optional fields and
    /// `Codable` ignores unknown keys, so a missing-key or extra-key task decodes fine;
    /// only a structurally-broken task (wrong value type) yields `nil`.
    private struct LenientTask: Decodable {
        let decoded: Task?
        /// Read on its own, so a task that doesn't decode still says which id the backup listed.
        let id: String?
        private enum IDKey: String, CodingKey { case id }
        init(from decoder: Decoder) throws {
            decoded = try? Task(from: decoder)
            id = decoded?.id ?? (try? decoder.container(keyedBy: IDKey.self).decode(String.self, forKey: .id))
        }
    }
}

extension TaskExport {
    /// Reuse the export decoder (fractional-seconds ISO-8601) for imports.
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let c = try dec.singleValueContainer()
            let s = try c.decode(String.self)
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = f.date(from: s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "bad ISO-8601 date: \(s)")
            }
            return date
        }
        return decoder
    }
}
