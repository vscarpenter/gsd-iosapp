import SwiftUI
import UserNotifications
import GSDModel
import GSDStore
import GSDSync

/// The full Settings screen (design-spec §3 scope call): Appearance, Archive, Notifications,
/// Data & Storage, About. Cloud Sync is intentionally absent (Phase 5 — the project ships no
/// control that does nothing). `reshowOnboarding` flips the App-owned flag.
struct SettingsView: View {
    @Environment(TaskStore.self) private var store
    @Environment(SessionStore.self) private var session
    @Environment(SyncCoordinator.self) private var sync
    @Environment(PaletteController.self) private var palette
    @AppStorage("showCompleted", store: .shared) private var showCompleted = false
    @AppStorage("appTheme", store: .shared) private var themeRaw = AppTheme.system.rawValue
    @AppStorage(AppGroupDefaults.Key.escalationWindowDays, store: .shared)
    private var escalationWindowRaw = EscalationWindow.default.rawValue
    @AppStorage("hasOnboarded", store: .shared) private var hasOnboarded = false
    @AppStorage(AppGroupDefaults.Key.fetchShareTitles, store: .shared) private var fetchShareTitles = false

    /// Local mirror of the store's archive settings (UserDefaults-backed); writes flush back.
    @State private var archiveSettings: ArchiveSettings = .init()
    @State private var archiveStatus: String?
    @State private var archiveStatusIsError = false

    @State private var notificationSettings: NotificationSettings = .init()
    @State private var sweepReminder: WeeklySweep.Reminder = WeeklySweepSettings.reminder()
    /// OS authorization status, refreshed on appear (nil = not yet read).
    @State private var authStatusText: String?
    @State private var authIsDenied = false

    @State private var showDeleteAccount = false
    @State private var showSignOutWarning = false
    @State private var showSignOutEverywhere = false
    /// Read when the user taps, so an open dialog can't count down to zero.
    @State private var unsyncedCount = 0
    /// Palette "Send feedback" pushes the Feedback screen via `.gsdShowFeedback`.
    @State private var showFeedback = false

    var body: some View {
        NavigationStack {
            Form {
                appearanceSection
                sharingSection
                accountSection
                archiveSection
                trashSection
                sweepSection
                notificationSection
                DataStorageView()          // Group D sections
                feedbackSection
                aboutSection
            }
            .scrollContentBackground(.hidden)
            .background(Surface.paper)
            .tint(Surface.tint)   // baseline calm action tint (never system blue); values → ink3 and navigation → ink are overridden by role below
            .navigationTitle(String(localized: "Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleDisplayMode(.inline)
            .brandedNavigationTitle(String(localized: "Settings"))
            .toolbar {
                paletteButton(palette)
            }
            .navigationDestination(isPresented: $showFeedback) { FeedbackView() }
            .onReceive(NotificationCenter.default.publisher(for: .gsdShowFeedback)) { _ in
                showFeedback = true
            }
            .onAppear {
                archiveSettings = store.archiveSettings
                notificationSettings = store.notificationSettings
                refreshAuthStatus()
            }
        }
    }

    private var appearanceSection: some View {
        Section {
            Picker(String(localized: "Theme"), selection: $themeRaw) {
                ForEach(AppTheme.allCases) { theme in Text(theme.label).tag(theme.rawValue) }
            }
            .tint(Surface.ink3)   // value is information, not an action — read it graphite
            Toggle(String(localized: "Show Completed Tasks"), isOn: $showCompleted)
                .tint(Surface.tint)   // toggles read the single interactive tint, not a third "on" color
            Picker(String(localized: "Escalate tasks due within"), selection: $escalationWindowRaw) {
                ForEach(EscalationWindow.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            .tint(Surface.ink3)
        } header: {
            Text(String(localized: "Appearance"))
        } footer: {
            Text(String(localized: "Flags tasks that aren’t marked urgent when their due date gets this close. Nothing moves until you say so."))
        }
    }

    private var sharingSection: some View {
        Section {
            Toggle(String(localized: "Fetch titles for shared links"), isOn: $fetchShareTitles)
                .tint(Surface.tint)   // toggles read the single interactive tint, not a third "on" color
        } header: {
            Text(String(localized: "Sharing"))
        } footer: {
            Text(String(localized: "Off by default. When enabled, GSD contacts the shared page to fetch a readable title. Only links you share are requested."))
        }
    }

    private var accountSection: some View {
        Section(String(localized: "Account")) {
            if session.isSignedIn {
                LabeledContent(String(localized: "Signed in"),
                               value: session.email ?? String(localized: "Account"))
                if let note = session.accountNote {
                    Text(accountNoteText(note))
                        .font(.footnote)
                        .foregroundStyle(Surface.ink3)
                }
                if let last = sync.lastSync, last.error == nil {
                    LabeledContent(String(localized: "Status"),
                                   value: String(localized: "Synced · \(sync.pendingCount) pending"))
                }
                if let msg = sync.health.message {
                    Text(msg).font(.footnote).foregroundStyle(Surface.ink3)
                }
                Button {
                    _Concurrency.Task { await session.syncNow() }
                } label: {
                    if sync.phase == .syncing {
                        ProgressView()
                    } else {
                        Label(String(localized: "Sync Now"), systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(sync.phase == .syncing)
                NavigationLink {
                    SyncHistoryView(engine: sync.engineForHistory)
                } label: {
                    Label(String(localized: "Sync History"), systemImage: "clock.arrow.circlepath")
                }
                .foregroundStyle(Surface.ink)   // navigation reads ink, not tide; chevron stays system gray
                E2EESettingsSection()
                signOutButton
                signOutEverywhereButton
                if session.signOutEverywhereFailed {
                    Text(String(localized: "Couldn't sign out everywhere. You're still signed in. Check your connection and try again."))
                        .font(.footnote)
                        .foregroundStyle(Surface.alert)
                }
                Button(role: .destructive) {
                    showDeleteAccount = true
                } label: {
                    Label(String(localized: "Delete Account…"), systemImage: "trash")
                }
                .disabled(session.inProgress)
            } else {
                if sync.sessionEnded {
                    Text(String(localized: "Your session ended. Sign in again to keep syncing. Your tasks are still on this device."))
                        .font(.footnote)
                        .foregroundStyle(Surface.ink3)
                }
                Button {
                    _Concurrency.Task { await session.signIn(provider: "google") }
                } label: {
                    if session.inProgress {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                    } else {
                        ProviderSignInButtonLabel(title: String(localized: "Sign in with Google"),
                                                  systemImage: "person.crop.circle")
                    }
                }
                .buttonStyle(.plain)
                .disabled(session.inProgress)

                // Hand-rendered "Sign in with Apple" (see `AppleSignInButtonLabel`): drives the
                // same web-redirect flow as Google (Guideline 4.8), so the native button can't be
                // used. Appearance lives in one shared view to stay identical to Onboarding's.
                Button {
                    _Concurrency.Task { await session.signIn(provider: "apple") }
                } label: {
                    AppleSignInButtonLabel()
                }
                .buttonStyle(.plain)
                .disabled(session.inProgress)

                Button {
                    _Concurrency.Task { await session.signIn(provider: "github") }
                } label: {
                    ProviderSignInButtonLabel(title: String(localized: "Sign in with GitHub"),
                                              systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .buttonStyle(.plain)
                .disabled(session.inProgress)

                Text(String(localized: "To sync with the web app and your other devices, sign in with the same email you use there."))
                    .font(.footnote)
                    .foregroundStyle(Surface.ink3)
            }
            if let error = session.lastError {
                Text(error).font(.footnote).foregroundStyle(Surface.alert)
            }
        }
        .confirmationDialog(
            String(localized: "Delete your account?"),
            isPresented: $showDeleteAccount,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Delete & keep tasks on this device"), role: .destructive) {
                _Concurrency.Task { await session.deleteAccount(eraseLocalData: false) }
            }
            Button(String(localized: "Delete & erase everything"), role: .destructive) {
                _Concurrency.Task { await session.deleteAccount(eraseLocalData: true) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "This permanently deletes your account and every task synced to it. This can't be undone."))
        }
    }

    /// Signs out at once when everything has synced, and asks first when something hasn't.
    private var signOutButton: some View {
        Button(role: .destructive) {
            _Concurrency.Task {
                unsyncedCount = await session.unsyncedCount()
                if unsyncedCount == 0 { session.signOut() } else { showSignOutWarning = true }
            }
        } label: {
            Label(String(localized: "Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
        }
        .disabled(session.inProgress)
        .confirmationDialog(SignOutCopy.unsyncedTitle(count: unsyncedCount),
                            isPresented: $showSignOutWarning, titleVisibility: .visible) {
            Button(String(localized: "Sync Now")) { _Concurrency.Task { await session.syncNow() } }
            Button(String(localized: "Sign Out Anyway"), role: .destructive) { session.signOut() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(SignOutCopy.unsyncedBody)
        }
    }

    private var signOutEverywhereButton: some View {
        Button(role: .destructive) {
            _Concurrency.Task {
                unsyncedCount = await session.unsyncedCount()
                showSignOutEverywhere = true
            }
        } label: {
            Label(String(localized: "Sign Out Everywhere…"), systemImage: "macbook.and.iphone")
        }
        .disabled(session.inProgress)
        .confirmationDialog(String(localized: "Sign out everywhere?"),
                            isPresented: $showSignOutEverywhere, titleVisibility: .visible) {
            Button(String(localized: "Sign Out Everywhere"), role: .destructive) {
                _Concurrency.Task { await session.signOutEverywhere() }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(SignOutCopy.everywhereBody(unsynced: unsyncedCount))
        }
    }

    private var archiveSection: some View {
        Section(String(localized: "Archive")) {
            Toggle(String(localized: "Auto-archive completed tasks"), isOn: Binding(
                get: { archiveSettings.autoEnabled },
                set: { archiveSettings.autoEnabled = $0; store.archiveSettings = archiveSettings }
            ))
            .tint(Surface.tint)   // toggles read the single interactive tint, not a third "on" color
            if archiveSettings.autoEnabled {
                Picker(String(localized: "Archive after"), selection: Binding(
                    get: { archiveSettings.afterDays },
                    set: { archiveSettings.afterDays = $0; store.archiveSettings = archiveSettings }
                )) {
                    ForEach(ArchiveSettings.allowedDays, id: \.self) { d in
                        Text(String(localized: "\(d) days")).tag(d)
                    }
                }
                .tint(Surface.ink3)   // value graphite

            }
            Button {
                _Concurrency.Task {
                    do {
                        try await store.runAutoArchiveSweep()
                        archiveStatus = String(localized: "Archive sweep complete.")
                        archiveStatusIsError = false
                    } catch {
                        archiveStatus = String(localized: "Couldn’t run auto-archive: \(error.localizedDescription)")
                        archiveStatusIsError = true
                    }
                }
            } label: {
                Label(String(localized: "Archive Now"), systemImage: "archivebox")
            }
            if let archiveStatus {
                Text(archiveStatus)
                    .font(.footnote)
                    .foregroundStyle(archiveStatusIsError ? Surface.alert : Surface.ink3)
            }
        }
    }

    /// Copy for the signed-in account hint. Each provider is a distinct account on the
    /// backend, so the provider a person picked decides which tasks they see — a fact that
    /// is otherwise invisible until sync appears to do nothing.
    private func accountNoteText(_ note: AppleIdentity.AccountNote) -> String {
        switch note {
        case .relaySeparateAccount:
            String(localized: "Signed in with a private relay email — this is a separate account from your web tasks.")
        case .appleMayDiffer:
            String(localized: "Signed in with Apple. If your web account uses a different email, it won’t show the same tasks.")
        }
    }

    /// Sits directly under Archive, matching where the web client groups it, so the two
    /// "where did my task go" destinations are found in the same place on both.
    private var trashSection: some View {
        Section {
            NavigationLink {
                TrashListView()
            } label: {
                Label(String(localized: "Trash"), systemImage: "trash")
            }
            .foregroundStyle(Surface.ink)   // navigation reads ink, not tide
        } footer: {
            Text(String(localized: "Deleted tasks are recoverable for \(TrashRetention.days) days."))
        }
    }

    private var notificationSection: some View {
        Section(String(localized: "Notifications")) {
            Toggle(String(localized: "Enable Reminders"), isOn: Binding(
                get: { notificationSettings.enabled },
                set: { notificationSettings.enabled = $0; flushNotificationSettings() }
            ))
            .tint(Surface.tint)   // toggles read the single interactive tint, not a third "on" color
            if notificationSettings.enabled {
                Picker(String(localized: "Default reminder"), selection: Binding(
                    get: { notificationSettings.defaultReminder },
                    set: { notificationSettings.defaultReminder = $0; flushNotificationSettings() }
                )) {
                    ForEach(NotificationSettings.allowedReminders, id: \.self) { minutes in
                        Text(reminderLabel(minutes)).tag(minutes)
                    }
                }
                .tint(Surface.ink3)   // value graphite
                Text("For new tasks")
                    .font(.footnote)
                    .foregroundStyle(Surface.ink2)

                Toggle(String(localized: "Sound"), isOn: Binding(
                    get: { notificationSettings.soundEnabled },
                    set: { notificationSettings.soundEnabled = $0; flushNotificationSettings() }
                ))
                .tint(Surface.tint)   // toggles read the single interactive tint, not a third "on" color
                quietHoursControls
                authStatusRow
            }
            sweepReminderControls
        }
    }

    /// Always available here, whether or not the Matrix entry line is showing.
    private var sweepSection: some View {
        Section {
            NavigationLink {
                SweepView()
            } label: {
                Label(String(localized: "Weekly sweep"), systemImage: "wind")
            }
            .foregroundStyle(Surface.ink)
        }
    }

    /// "Weekly sweep reminder", with day and time (spec-weekly-sweep section 7). Turning it on starts
    /// at Sunday 09:00, then keeps the last day and time. Per device, never synced. The notification text is fixed and has no count.
    @ViewBuilder private var sweepReminderControls: some View {
        Toggle(String(localized: "Weekly sweep reminder"), isOn: Binding(
            get: { sweepReminder.enabled },
            set: { on in
                sweepReminder = WeeklySweepSettings.toggled(sweepReminder, on: on)
                applySweepReminder(askPermission: on)
            }
        ))
        .tint(Surface.tint)
        if sweepReminder.enabled {
            Picker(String(localized: "Day"), selection: Binding(
                get: { sweepReminder.weekday },
                set: { sweepReminder.weekday = $0; applySweepReminder() }
            )) {
                ForEach(1...7, id: \.self) { iso in
                    Text(Calendar.current.weekdaySymbols[(iso % 7)]).tag(iso)
                }
            }
            .tint(Surface.ink3)
            DatePicker(String(localized: "Time"), selection: Binding(
                get: {
                    Calendar.current.date(from: DateComponents(hour: sweepReminder.hour, minute: sweepReminder.minute))
                        ?? Date()
                },
                set: { picked in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: picked)
                    sweepReminder.hour = parts.hour ?? 9
                    sweepReminder.minute = parts.minute ?? 0
                    applySweepReminder()
                }
            ), displayedComponents: .hourAndMinute)
        }
    }

    private func applySweepReminder(askPermission: Bool = false) {
        WeeklySweepSettings.setReminder(sweepReminder)
        _Concurrency.Task {
            if askPermission { await store.requestNotificationAuthorization() }
            await store.resyncReminders()   // reschedules the sweep reminder after its cancelAll
        }
    }

    /// Quiet-hours start/end, each a toggle (nil ↔ a default time) + a `.hourAndMinute` picker.
    @ViewBuilder private var quietHoursControls: some View {
        Toggle(String(localized: "Quiet Hours"), isOn: Binding(
            get: { notificationSettings.quietHoursStart != nil && notificationSettings.quietHoursEnd != nil },
            set: { on in
                if on {
                    notificationSettings.quietHoursStart = notificationSettings.quietHoursStart ?? "22:00"
                    notificationSettings.quietHoursEnd = notificationSettings.quietHoursEnd ?? "07:00"
                } else {
                    notificationSettings.quietHoursStart = nil
                    notificationSettings.quietHoursEnd = nil
                }
                flushNotificationSettings()
            }
        ))
        .tint(Surface.tint)   // toggles read the single interactive tint, not a third "on" color
        if notificationSettings.quietHoursStart != nil {
            DatePicker(String(localized: "From"), selection: quietBinding(\.quietHoursStart, default: "22:00"),
                       displayedComponents: .hourAndMinute)
            DatePicker(String(localized: "To"), selection: quietBinding(\.quietHoursEnd, default: "07:00"),
                       displayedComponents: .hourAndMinute)
        }
    }

    /// The OS permission status + a contextual action (request when not-asked; open Settings when denied).
    @ViewBuilder private var authStatusRow: some View {
        if let authStatusText {
            LabeledContent(String(localized: "System Permission"), value: authStatusText)
        }
        if authIsDenied {
            Button(String(localized: "Open System Settings")) {
                #if targetEnvironment(macCatalyst)
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                    UIApplication.shared.open(url)
                }
                #else
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
                #endif
            }
        } else if !store.notificationSettings.permissionAsked {
            Button(String(localized: "Enable Notifications")) {
                _Concurrency.Task { @MainActor in
                    _ = await store.requestNotificationAuthorization()
                    // Re-sync the local mirror so the store's stamped `permissionAsked`
                    // isn't overwritten by a later flushNotificationSettings() (e.g. a toggle).
                    notificationSettings = store.notificationSettings
                    refreshAuthStatus()
                }
            }
        }
    }

    /// Bind a `"HH:mm"` setting field to a `DatePicker` `Date` (today at that time, injected-tz-free
    /// since the picker shows local). Reading parses HH:mm → today's date; writing formats back.
    private func quietBinding(_ keyPath: WritableKeyPath<NotificationSettings, String?>,
                              default fallback: String) -> Binding<Date> {
        Binding(
            get: { Self.dateFrom(notificationSettings[keyPath: keyPath] ?? fallback) },
            set: { notificationSettings[keyPath: keyPath] = Self.hhmm(from: $0); flushNotificationSettings() }
        )
    }

    private func flushNotificationSettings() { store.notificationSettings = notificationSettings }

    private func refreshAuthStatus() {
        _Concurrency.Task { @MainActor in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                authStatusText = String(localized: "Allowed"); authIsDenied = false
            case .denied:
                authStatusText = String(localized: "Denied"); authIsDenied = true
            case .notDetermined:
                authStatusText = String(localized: "Not requested"); authIsDenied = false
            @unknown default:
                authStatusText = nil; authIsDenied = false
            }
        }
    }

    private func reminderLabel(_ minutes: Int) -> String {
        switch minutes {
        case 15:   String(localized: "15 minutes before")
        case 30:   String(localized: "30 minutes before")
        case 60:   String(localized: "1 hour before")
        case 120:  String(localized: "2 hours before")
        case 1440: String(localized: "1 day before")
        default:   String(localized: "\(minutes) minutes before")
        }
    }

    /// Parse `"HH:mm"` → a Date at that time today (local). Malformed → start of today.
    private static func dateFrom(_ hhmm: String) -> Date {
        let parts = hhmm.split(separator: ":")
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: .now)
        comps.hour = parts.count == 2 ? Int(parts[0]) : 0
        comps.minute = parts.count == 2 ? Int(parts[1]) : 0
        return Calendar.current.date(from: comps) ?? .now
    }
    /// Format a Date → `"HH:mm"` (local, zero-padded).
    private static func hhmm(from date: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// Anonymous, opt-in feedback (parity with web Settings → Feedback). Sits
    /// directly above About, next to the privacy copy it complements.
    private var feedbackSection: some View {
        Section {
            NavigationLink {
                FeedbackView()
            } label: {
                Label(String(localized: "Feedback"), systemImage: "bubble.left")
            }
            .foregroundStyle(Surface.ink)   // navigation reads ink, not tide
        } footer: {
            Text(String(localized: "Anonymous and opt-in — nothing is sent until you press Send."))
        }
    }

    private var aboutSection: some View {
        Section(String(localized: "About")) {
            LabeledContent(String(localized: "Version"), value: appVersion)
            Text(String(localized: "GSD stores your task data locally on your device. Signing in syncs tasks with your account; shared-link title fetching is separate and off by default."))
                .font(.footnote).foregroundStyle(Surface.ink3)
            Link(String(localized: "Privacy Policy"), destination: URL(string: "https://gsdtaskmanager.com/privacy/")!)
                .foregroundStyle(Surface.ink)   // reference link reads ink, not tide
            Link(String(localized: "Contact Support"), destination: URL(string: "mailto:gsdapp@vinny.dev?subject=GSD%20Task%20Manager%20Support")!)
                .foregroundStyle(Surface.ink)
            NavigationLink {
                WhatsNewView()
            } label: {
                Label(String(localized: "What's New"), systemImage: "sparkles")
            }
            .foregroundStyle(Surface.ink)   // navigation reads ink, not tide
            Button {
                // ContentView owns the Help sheet (one host for Settings + the Mac Help menu).
                NotificationCenter.default.post(name: .gsdShowHelp, object: nil)
            } label: {
                Label(String(localized: "How to use GSD"), systemImage: "questionmark.circle")
            }
            Button {
                hasOnboarded = false       // App root re-presents onboarding on the flag change
            } label: {
                Label(String(localized: "Show Onboarding Again"), systemImage: "sparkles")
            }
        }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }
}
