import Foundation
import Observation
import Network
import GSDSync
import GSDStore

/// Owns *when* sync fires and *what status shows* (§7.6/§7.7). The pure `SyncEngine` stays the
/// tested core; this is the app-lifecycle wrapper (the `SessionStore`-wraps-`AuthService` precedent).
/// Owns the 2-min cadence, reachability, scenePhase reactions, the debounced post-mutation push, and
/// (Group C) the SSE subscription lifecycle. `@MainActor @Observable` so the chip + Settings observe it.
@MainActor
@Observable
final class SyncCoordinator {
    enum Phase: Equatable { case idle, syncing, error }

    private(set) var phase: Phase = .idle
    private(set) var pendingCount = 0
    private(set) var lastSync: SyncResult?
    private(set) var health = SyncHealth(level: .ok, message: nil)
    /// The server ended the session, and nobody has signed in or out since. Settings says so
    /// beside the sign-in buttons.
    private(set) var sessionEnded = false
    /// Non-nil when sync is paused because E2EE needs unlock, migration, rotation, or user review.
    private(set) var e2eePaused: E2EEStatus?
    private(set) var e2eeActive = false

    var isE2EEPaused: Bool { e2eePaused != nil }

    /// Optional callbacks set by GSDApp so sign-out clears DEK (preserving TOFU pin) and erase clears both.
    @ObservationIgnored var onSignOutCleanup: (() -> Void)?
    @ObservationIgnored var onEraseCleanup: (() -> Void)?

    private let engine: SyncEngine
    private let realtime: PocketBaseRealtime
    private let tokenProvider: @Sendable () async -> String?
    private let signedIn: @MainActor () -> Bool

    /// The engine, for the read-only Sync History screen.
    var engineForHistory: SyncEngine { engine }

    @ObservationIgnored private var cadenceTask: _Concurrency.Task<Void, Never>?
    @ObservationIgnored private var debounceTask: _Concurrency.Task<Void, Never>?
    @ObservationIgnored private var sseTask: _Concurrency.Task<Void, Never>?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var online = true
    @ObservationIgnored private var active = false
    @ObservationIgnored private var heldForAccountDeletion = false

    /// Runs after every sync that pulled cleanly. GSDApp hangs the auto-archive sweep here: archiving
    /// deletes the server copy (parity B-43), so while signed in the sweep must decide from data at
    /// least as fresh as the last pull, never from a stale local copy at launch or in the background.
    @ObservationIgnored var afterCleanSync: (@MainActor () async -> Void)?

    /// Whether a sync session exists, for callers that must not act on stale data while signed in.
    var isSignedIn: Bool { signedIn() }

    init(engine: SyncEngine, realtime: PocketBaseRealtime,
         tokenProvider: @escaping @Sendable () async -> String?,
         signedIn: @escaping @MainActor () -> Bool) {
        self.engine = engine
        self.realtime = realtime
        self.tokenProvider = tokenProvider
        self.signedIn = signedIn
    }

    // MARK: Lifecycle

    /// Launch / after-sign-in: begin cadence + reachability + SSE and run an initial sync.
    func start(trigger: SyncTrigger = .launch) {
        guard signedIn() else {
            // No token means no sync to report it, so a session the server ended is read here.
            _Concurrency.Task { await self.showEndedSessionIfAny() }
            return
        }
        clearEndedSession()
        resume(trigger: trigger)
    }

    // MARK: Ended session (docs/2026-12-19-rejected-session.md)

    /// The server refused the token and it's been forgotten. Nothing here can run without one, so
    /// everything stops, and the chip and Settings say why. The cursor stays: this isn't a sign-out.
    private func endSession() {
        stop()
        sessionEnded = true
        _Concurrency.Task { await self.refreshHealth() }
    }

    private func showEndedSessionIfAny() async {
        guard await engine.sessionEnded() else { return }
        sessionEnded = true
        await refreshHealth()
    }

    private func clearEndedSession() {
        guard sessionEnded else { return }
        sessionEnded = false
        health = SyncHealth(level: .ok, message: nil)
    }

    /// The user is starting to sign in, and no token exists yet. The engine's next run, whatever
    /// triggers it, drops the deletes queued while signed out before anything else (resurrect on
    /// sight, spec section 5). `previousOwner` lets a cursor from an older build learn whose it is
    /// (docs/2026-12-19-cursor-follows-account.md).
    func beginSignIn(previousOwner: String?) async { await engine.beginSignIn(previousOwner: previousOwner) }

    /// Shared bring-up for launch and foreground-return (kept in one place so the two entry points
    /// never diverge in which subsystems they spin up). Cadence/SSE cancel-and-restart; reachability
    /// is idempotent (`guard monitor == nil`).
    private func resume(trigger: SyncTrigger) {
        active = true
        startReachability()
        startCadence()
        startSSE()
        _Concurrency.Task { await self.runSync(trigger: trigger) }
    }

    /// Sign-out / teardown: stop everything (local data is NOT wiped).
    func stop() {
        active = false
        cadenceTask?.cancel(); cadenceTask = nil
        debounceTask?.cancel(); debounceTask = nil
        sseTask?.cancel(); sseTask = nil
        monitor?.cancel(); monitor = nil
        phase = .idle; pendingCount = 0
    }

    /// Sign-out: tear down AND reset the engine's pull cursor (re-seed + full-pull next sign-in;
    /// local tasks are NOT wiped). Keeps the engine out of `SessionStore`.
    func signedOut() {
        heldForAccountDeletion = false
        e2eePaused = nil
        e2eeActive = false
        clearEndedSession()
        stop()
        onSignOutCleanup?()
        _Concurrency.Task { await engine.resetCursor() }
    }

    func updateObservedE2EEStatus(_ status: E2EEStatus) async {
        await engine.setObservedE2EEStatus(status)
        e2eeActive = status.isEncryptedActive
        e2eePaused = status.isSyncPaused ? status : nil
        if active && signedIn() {
            if status.isSyncPaused {
                sseTask?.cancel(); sseTask = nil
            } else {
                startSSE()
            }
        }
        await refreshHealth()
    }

    /// Account deletion: no sync and no realtime until it ends. Each server delete arrives here as a
    /// realtime event that removes the local row, and a sync would read the emptied server the same
    /// way, so either one would lose the tasks a user chose to keep. The erase passes call the
    /// engine directly and aren't held.
    func holdForAccountDeletion() {
        heldForAccountDeletion = true
        stop()
    }

    /// The deletion failed with nothing removed from the server, so normal sync can return.
    func releaseAfterFailedAccountDeletion() {
        heldForAccountDeletion = false
        start(trigger: .manual)
    }

    func enteredForeground() {
        guard signedIn(), !heldForAccountDeletion else { return }
        resume(trigger: .foreground)
    }

    func enteredBackground() {
        active = false
        cadenceTask?.cancel(); cadenceTask = nil
        sseTask?.cancel(); sseTask = nil
        monitor?.cancel(); monitor = nil
    }

    // MARK: Triggers

    /// Manual "Sync Now" + pull-to-refresh.
    func syncNow() async { await runSync(trigger: .manual) }

    /// How many changes the server doesn't have yet, read fresh for the sign-out warning.
    func unsyncedCount() async -> Int { await engine.unsyncedCount() }

    /// One full sync inside a `BGAppRefreshTask` window (§9.4), so a share-captured task reaches the
    /// server before the app is next opened. The window is short and the database is re-suspended
    /// when it ends, so this cancels any debounced push the drain just scheduled (its 1.5 s timer
    /// would otherwise fire against a suspended store) and runs the sync inline instead. Cadence,
    /// SSE and reachability stay down: they are foreground-only. No-op when signed out.
    func backgroundSync() async {
        guard signedIn() else { return }
        debounceTask?.cancel(); debounceTask = nil
        await runSync(trigger: .background)
    }

    /// §3.4 erase everywhere: wipe remote (pull suppressed) THEN clear local. Returns whether the erase
    /// completed. Wipes local ONLY when the remote side is handled — signed-out (local-only erase is the
    /// intent) or a clean signed-in wipe — so a remote wipe dropped by single-flight (a cadence/SSE/
    /// debounced sync was in-flight) or failed by network does NOT leave local empty while remote is
    /// intact (which would just re-pull every task back). Retries a single-flight skip a few times.
    @discardableResult
    func eraseEverywhere(store: TaskStore) async -> Bool {
        var result = await engine.eraseAllRemote()
        var tries = 0
        while result.skipped && tries < 5 {
            try? await _Concurrency.Task.sleep(for: .milliseconds(400))
            result = await engine.eraseAllRemote()
            tries += 1
        }
        guard result.notSignedIn || (result.error == nil && !result.skipped) else {
            await refreshStatus()
            return false
        }
        do {
            try await store.eraseAllData()
        } catch {
            await refreshStatus()
            return false
        }
        onEraseCleanup?()
        await refreshStatus()
        return true
    }

    /// One remote task-erase pass for account deletion (no local wipe; the caller decides the local
    /// fate). A pass that deletes nothing means a complete listing came back empty. A single-flight
    /// skip is retried a few times, then reported as a retryable failure.
    func eraseRemoteTasksPass() async -> AccountDeleter.ErasePass {
        var result = await engine.eraseAllRemote()
        var tries = 0
        while result.skipped && tries < 5 {
            try? await _Concurrency.Task.sleep(for: .milliseconds(400))
            result = await engine.eraseAllRemote()
            tries += 1
        }
        await refreshStatus()
        return AccountDeleter.ErasePass(result)
    }

    /// §3.4 after a destructive import-replace: drain the cleared-task deletes under the gate.
    func flushAfterReplace() async {
        _ = await engine.flushDeletes()
        await refreshStatus()
    }

    /// Debounced post-mutation push — called from `TaskStore.onMutation`. Coalesces rapid edits.
    func scheduleDebouncedPush() {
        guard signedIn() else { return }
        debounceTask?.cancel()
        debounceTask = _Concurrency.Task { [weak self] in
            try? await _Concurrency.Task.sleep(for: .milliseconds(1500))
            guard let self, !_Concurrency.Task.isCancelled else { return }
            await self.runPush()
        }
    }

    // MARK: Internals

    private func startCadence() {
        cadenceTask?.cancel()
        cadenceTask = _Concurrency.Task { [weak self] in
            while !_Concurrency.Task.isCancelled {
                try? await _Concurrency.Task.sleep(for: .seconds(120))
                guard let self, !_Concurrency.Task.isCancelled, self.active else { return }
                await self.runSync(trigger: .periodic)
            }
        }
    }

    /// Foreground-only realtime: stream `tasks` events → `applyRealtime`; on stream end/error run a
    /// full sync (catch missed events) and reconnect with capped backoff while active + signed-in.
    private func startSSE() {
        sseTask?.cancel()
        sseTask = _Concurrency.Task { [weak self] in
            var backoff = 1.0
            while let self, !_Concurrency.Task.isCancelled, self.signedIn(), self.active {
                if self.isE2EEPaused { return }
                guard let token = await self.tokenProvider() else {
                    try? await _Concurrency.Task.sleep(for: .seconds(min(backoff, 30)))
                    backoff = min(backoff * 2, 30)
                    continue
                }
                let isEncrypted = self.e2eeActive
                let collection = isEncrypted ? "encrypted_tasks" : "tasks"
                do {
                    for try await data in self.realtime.events(token: token, collection: collection) {
                        if _Concurrency.Task.isCancelled { return }
                        backoff = 1.0                       // a healthy stream resets the reconnect backoff
                        await self.engine.applyRealtime(rawData: data, encrypted: isEncrypted)
                        await self.refreshStatus()
                    }
                } catch { /* fall through to reconnect */ }
                if _Concurrency.Task.isCancelled { return }
                await self.runSync(trigger: .foreground)   // reconnect → catch missed events
                try? await _Concurrency.Task.sleep(for: .seconds(min(backoff, 30)))
                backoff = min(backoff * 2, 30)
            }
        }
    }

    private func startReachability() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let nowOnline = path.status == .satisfied
            _Concurrency.Task { @MainActor in
                guard let self else { return }
                let regained = nowOnline && !self.online
                self.online = nowOnline
                await self.refreshHealth()
                if regained, self.signedIn(), self.active {
                    await self.runSync(trigger: .networkRegained)
                }
            }
        }
        m.start(queue: DispatchQueue(label: "dev.vinny.gsd.reachability"))
        monitor = m
    }

    private func runSync(trigger: SyncTrigger) async {
        guard !heldForAccountDeletion else { return }
        phase = .syncing
        let result = await engine.sync(trigger: trigger)
        apply(result)
        if !result.skipped, !result.notSignedIn, result.error == nil { await afterCleanSync?() }
    }

    private func runPush() async {
        phase = .syncing
        let result = await engine.pushNow()
        apply(result)
    }

    private func apply(_ result: SyncResult) {
        if result.skipped { return }                  // a concurrent in-flight sync owns the phase
        if result.sessionRejected { endSession(); return }
        if let paused = result.e2eePaused {
            e2eePaused = paused
            e2eeActive = false
            sseTask?.cancel(); sseTask = nil
            phase = .idle
            _Concurrency.Task { await self.refreshStatus() }
            return
        }
        e2eePaused = nil
        if !result.notSignedIn { lastSync = result }  // a no-op (no token) isn't a successful sync
        phase = result.error != nil ? .error : .idle
        _Concurrency.Task {
            let cur = await self.engine.currentE2EEStatus()
            let nextEncrypted = cur?.isEncryptedActive ?? false
            if nextEncrypted != self.e2eeActive {
                self.e2eeActive = nextEncrypted
                if self.active && self.signedIn() { self.startSSE() }
            }
            await self.refreshStatus()
        }
    }

    private func refreshStatus() async {
        pendingCount = await engine.pendingCount()
        await refreshHealth()
    }

    /// Any token read can be the one the server refuses: a sync's, the realtime connection's, a
    /// replace flush's, or this health read's own. The engine knows whichever it was, so the
    /// session ends here too, and the notice doesn't depend on a sync being the caller.
    private func refreshHealth() async {
        health = await engine.health(online: online)
        if !sessionEnded, await engine.sessionEnded() { endSession() }
    }
}
