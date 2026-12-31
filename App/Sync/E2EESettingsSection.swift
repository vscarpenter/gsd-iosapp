import SwiftUI
import UIKit
import GSDSync

/// End-to-End Encryption controls embedded inside Settings → Account when signed in.
struct E2EESettingsSection: View {
    @Environment(E2EEStateStore.self) private var e2ee

    @State private var activeSheet: SheetKind?

    enum SheetKind: Identifiable {
        case enable, unlock, resumeMigration, changePassphrase, forgotPassphrase, rotateKey, resetVault, acknowledgeReset
        var id: Int { hashValue }
    }

    var body: some View {
        Group {
            if let status = e2ee.status {
                statusRow(for: status)
                actionControls(for: status)
            }
            if let progress = e2ee.progress {
                ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1))) {
                    Text(String(localized: "Encrypting tasks (\(progress.completed) of \(progress.total))…"))
                        .font(.footnote)
                        .foregroundStyle(Surface.ink3)
                }
            }
            if let notice = e2ee.statusNotice {
                Text(notice).font(.footnote).foregroundStyle(Surface.ink3)
            }
            if let error = e2ee.lastError {
                Text(error).font(.footnote).foregroundStyle(Surface.alert)
            }
        }
        .task { await e2ee.refresh() }
        .sheet(item: $activeSheet) { kind in
            E2EEOperationSheet(kind: kind, e2ee: e2ee)
        }
        .sheet(isPresented: Binding(
            get: { e2ee.freshRecoveryKey != nil },
            set: { if !$0 { e2ee.freshRecoveryKey = nil } }
        )) {
            if let key = e2ee.freshRecoveryKey {
                RecoveryKeyDisplaySheet(recoveryKey: key) { e2ee.freshRecoveryKey = nil }
            }
        }
        .sheet(isPresented: Binding(
            get: { e2ee.exportedMcpJson != nil },
            set: { if !$0 { e2ee.exportedMcpJson = nil } }
        )) {
            if let json = e2ee.exportedMcpJson {
                McpKeyExportSheet(jsonText: json) { e2ee.exportedMcpJson = nil }
            }
        }
    }

    @ViewBuilder
    private func statusRow(for status: E2EEStatus) -> some View {
        switch status {
        case .plaintext:
            LabeledContent(String(localized: "Encryption"), value: String(localized: "Standard (Off)"))
        case .newE2EEDefault, .e2eeRequired:
            LabeledContent(String(localized: "Encryption"), value: String(localized: "Setup Required"))
        case .locked:
            LabeledContent(String(localized: "Encryption"), value: String(localized: "Locked"))
        case .migrating:
            LabeledContent(String(localized: "Encryption"), value: String(localized: "Migrating"))
        case .rotating:
            LabeledContent(String(localized: "Encryption"), value: String(localized: "Rotating Key"))
        case .active(let vault):
            LabeledContent(String(localized: "Encryption"), value: String(localized: "End-to-End (v\(vault.keyVersion))"))
        case .vaultMissing, .vaultChanged, .vaultRollback:
            LabeledContent(String(localized: "Encryption"), value: String(localized: "Security Warning"))
        }
    }

    @ViewBuilder
    private func actionControls(for status: E2EEStatus) -> some View {
        switch status {
        case .plaintext(let enrollEnabled):
            if enrollEnabled {
                Button { activeSheet = .enable } label: {
                    Label(String(localized: "Enable End-to-End Encryption…"), systemImage: "lock.shield")
                }
                .disabled(e2ee.isBusy)
            }
        case .newE2EEDefault, .e2eeRequired:
            Button { activeSheet = .enable } label: {
                Label(String(localized: "Set Up End-to-End Encryption…"), systemImage: "lock.shield")
            }
            .disabled(e2ee.isBusy)
        case .locked:
            Button { activeSheet = .unlock } label: {
                Label(String(localized: "Unlock Encrypted Sync…"), systemImage: "lock.open")
            }
            .disabled(e2ee.isBusy)
            Button(role: .destructive) { activeSheet = .resetVault } label: {
                Label(String(localized: "Reset Encrypted Vault…"), systemImage: "arrow.counterclockwise")
            }
            .disabled(e2ee.isBusy)
        case .migrating:
            Button { activeSheet = .resumeMigration } label: {
                Label(String(localized: "Resume Encryption Migration…"), systemImage: "arrow.clockwise")
            }
            .disabled(e2ee.isBusy)
            Button(role: .destructive) {
                _Concurrency.Task { _ = await e2ee.abortMigration() }
            } label: {
                Label(String(localized: "Abort Migration"), systemImage: "xmark.circle")
            }
            .disabled(e2ee.isBusy)
        case .rotating(_, let hasKey):
            if hasKey {
                Button(role: .destructive) {
                    _Concurrency.Task { _ = await e2ee.abortRotation() }
                } label: {
                    Label(String(localized: "Abort Key Rotation"), systemImage: "xmark.circle")
                }
                .disabled(e2ee.isBusy)
            } else {
                Text(String(localized: "Key rotation is in progress on another device. Sync will resume once it completes."))
                    .font(.footnote)
                    .foregroundStyle(Surface.ink3)
            }
        case .active:
            Button { activeSheet = .changePassphrase } label: {
                Label(String(localized: "Change Encryption Passphrase…"), systemImage: "key")
            }
            .disabled(e2ee.isBusy)
            Button { activeSheet = .forgotPassphrase } label: {
                Label(String(localized: "Forgot Passphrase? (Use Device Auth)"), systemImage: "faceid")
            }
            .disabled(e2ee.isBusy)
            Button {
                _Concurrency.Task { _ = await e2ee.regenerateRecoveryKey() }
            } label: {
                Label(String(localized: "Regenerate Recovery Key"), systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(e2ee.isBusy)
            Button {
                _Concurrency.Task { await e2ee.exportMcpKey() }
            } label: {
                Label(String(localized: "Export Key for MCP Server"), systemImage: "doc.on.doc")
            }
            .disabled(e2ee.isBusy)
            Button { activeSheet = .rotateKey } label: {
                Label(String(localized: "Rotate Encryption Key…"), systemImage: "lock.rotation")
            }
            .disabled(e2ee.isBusy)
        case .vaultChanged:
            Text(String(localized: "Your encryption vault was reset on another device. Unlock the new vault below if you initiated this reset."))
                .font(.footnote)
                .foregroundStyle(Surface.alert)
            Button { activeSheet = .acknowledgeReset } label: {
                Label(String(localized: "Confirm New Vault & Unlock…"), systemImage: "checkmark.shield")
            }
            .disabled(e2ee.isBusy)
        case .vaultMissing, .vaultRollback:
            Text(status.pausedMessage ?? String(localized: "Security warning: sync is paused."))
                .font(.footnote)
                .foregroundStyle(Surface.alert)
        }
    }
}

// MARK: - Operation Input Sheet

private struct E2EEOperationSheet: View {
    let kind: E2EESettingsSection.SheetKind
    let e2ee: E2EEStateStore
    @Environment(\.dismiss) private var dismiss

    @State private var currentPassphrase = ""
    @State private var newPassphrase = ""
    @State private var confirmPassphrase = ""
    @State private var recoveryKey = ""
    @State private var useRecoveryKey = false
    @State private var revokeOtherSessions = true
    @State private var confirmResetText = ""

    var body: some View {
        NavigationStack {
            Form {
                switch kind {
                case .enable:
                    Section {
                        SecureField(String(localized: "New passphrase (12+ chars)"), text: $newPassphrase)
                        SecureField(String(localized: "Confirm passphrase"), text: $confirmPassphrase)
                    } footer: {
                        Text(String(localized: "Your passphrase never leaves this device. You'll receive a 56-character Recovery Key to save after enabling."))
                    }
                case .unlock, .resumeMigration, .acknowledgeReset:
                    Section {
                        Picker(String(localized: "Method"), selection: $useRecoveryKey) {
                            Text(String(localized: "Passphrase")).tag(false)
                            Text(String(localized: "Recovery Key")).tag(true)
                        }
                        .pickerStyle(.segmented)
                        if useRecoveryKey {
                            TextField(String(localized: "GSD1-XXXX-XXXX-…"), text: $recoveryKey)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                        } else {
                            SecureField(String(localized: "Encryption passphrase"), text: $currentPassphrase)
                        }
                    }
                case .changePassphrase:
                    Section {
                        SecureField(String(localized: "Current passphrase"), text: $currentPassphrase)
                        SecureField(String(localized: "New passphrase (12+ chars)"), text: $newPassphrase)
                        SecureField(String(localized: "Confirm new passphrase"), text: $confirmPassphrase)
                    }
                case .forgotPassphrase:
                    Section {
                        SecureField(String(localized: "New passphrase (12+ chars)"), text: $newPassphrase)
                        SecureField(String(localized: "Confirm new passphrase"), text: $confirmPassphrase)
                    } footer: {
                        Text(String(localized: "You'll be asked to verify with Face ID, Touch ID, or your device passcode before updating your passphrase."))
                    }
                case .rotateKey:
                    Section {
                        SecureField(String(localized: "Passphrase for rotated key (12+ chars)"), text: $newPassphrase)
                        SecureField(String(localized: "Confirm passphrase"), text: $confirmPassphrase)
                        Toggle(String(localized: "Sign out other devices after rotation"), isOn: $revokeOtherSessions)
                    } footer: {
                        Text(String(localized: "Generates a brand-new encryption key and re-encrypts every synced task. Other devices will need to unlock once afterward."))
                    }
                case .resetVault:
                    Section {
                        TextField(String(localized: "Type RESET VAULT to confirm"), text: $confirmResetText)
                        SecureField(String(localized: "New passphrase (12+ chars)"), text: $newPassphrase)
                        SecureField(String(localized: "Confirm new passphrase"), text: $confirmPassphrase)
                    } footer: {
                        Text(String(localized: "Replaces the cloud vault and erases unreadable server ciphertext. Tasks on this device remain local and re-upload under the new key."))
                    }
                }
                if let err = e2ee.lastError {
                    Text(err).font(.footnote).foregroundStyle(Surface.alert)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionLabel) { submit() }
                        .disabled(!canSubmit || e2ee.isBusy)
                }
            }
        }
    }

    private var title: String {
        switch kind {
        case .enable: String(localized: "Enable Encryption")
        case .unlock: String(localized: "Unlock Vault")
        case .resumeMigration: String(localized: "Resume Migration")
        case .changePassphrase: String(localized: "Change Passphrase")
        case .forgotPassphrase: String(localized: "Reset Passphrase")
        case .rotateKey: String(localized: "Rotate Encryption Key")
        case .resetVault: String(localized: "Reset Encrypted Vault")
        case .acknowledgeReset: String(localized: "Confirm New Vault")
        }
    }

    private var actionLabel: String {
        switch kind {
        case .enable: String(localized: "Enable")
        case .unlock: String(localized: "Unlock")
        case .resumeMigration: String(localized: "Resume")
        case .changePassphrase, .forgotPassphrase: String(localized: "Save")
        case .rotateKey: String(localized: "Rotate Key")
        case .resetVault: String(localized: "Reset Vault")
        case .acknowledgeReset: String(localized: "Confirm")
        }
    }

    private var canSubmit: Bool {
        switch kind {
        case .enable, .forgotPassphrase, .rotateKey:
            return newPassphrase.count >= 12 && newPassphrase == confirmPassphrase
        case .changePassphrase:
            return !currentPassphrase.isEmpty && newPassphrase.count >= 12 && newPassphrase == confirmPassphrase
        case .unlock, .resumeMigration, .acknowledgeReset:
            return useRecoveryKey ? !recoveryKey.trimmingCharacters(in: .whitespaces).isEmpty : !currentPassphrase.isEmpty
        case .resetVault:
            return confirmResetText == "RESET VAULT" && newPassphrase.count >= 12 && newPassphrase == confirmPassphrase
        }
    }

    private func submit() {
        _Concurrency.Task {
            let ok: Bool
            switch kind {
            case .enable:
                ok = await e2ee.enableAndMigrate(passphrase: newPassphrase)
            case .unlock:
                ok = await e2ee.unlock(
                    passphrase: useRecoveryKey ? nil : currentPassphrase,
                    recoveryKey: useRecoveryKey ? recoveryKey : nil
                )
            case .resumeMigration:
                ok = await e2ee.resumeMigration(
                    passphrase: useRecoveryKey ? nil : currentPassphrase,
                    recoveryKey: useRecoveryKey ? recoveryKey : nil
                )
            case .changePassphrase:
                ok = await e2ee.changePassphrase(currentPassphrase: currentPassphrase, newPassphrase: newPassphrase)
            case .forgotPassphrase:
                ok = await e2ee.forgotPassphraseWithDeviceOwnerAuth(newPassphrase: newPassphrase)
            case .rotateKey:
                ok = await e2ee.rotateDek(newPassphrase: newPassphrase, revokeOtherSessions: revokeOtherSessions)
            case .resetVault:
                ok = await e2ee.resetVault(newPassphrase: newPassphrase)
            case .acknowledgeReset:
                ok = await e2ee.acknowledgeVaultChanged(
                    passphrase: useRecoveryKey ? nil : currentPassphrase,
                    recoveryKey: useRecoveryKey ? recoveryKey : nil
                )
            }
            if ok { dismiss() }
        }
    }
}

// MARK: - Recovery Key & MCP Key Display Sheets

private struct RecoveryKeyDisplaySheet: View {
    let recoveryKey: String
    let onDone: () -> Void
    @State private var copied = false
    @State private var acknowledged = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(recoveryKey)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = recoveryKey
                        copied = true
                    } label: {
                        Label(copied ? String(localized: "Copied") : String(localized: "Copy Recovery Key"),
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } header: {
                    Text(String(localized: "Save Your Recovery Key"))
                } footer: {
                    Text(String(localized: "Store this 56-character key in a password manager or safe place. GSD cannot recover a forgotten passphrase without it."))
                }
                Section {
                    Toggle(String(localized: "I have saved my Recovery Key"), isOn: $acknowledged)
                }
            }
            .navigationTitle(String(localized: "Recovery Key"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { onDone() }
                        .disabled(!acknowledged)
                }
            }
        }
        .interactiveDismissDisabled(!acknowledged)
    }
}

private struct McpKeyExportSheet: View {
    let jsonText: String
    let onDone: () -> Void
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(jsonText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = jsonText
                        copied = true
                    } label: {
                        Label(copied ? String(localized: "Copied") : String(localized: "Copy MCP Key JSON"),
                              systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } header: {
                    Text(String(localized: "MCP Server Encryption Key"))
                } footer: {
                    Text(String(localized: "Save to ~/.config/gsd-mcp-server/e2ee-key.json (chmod 600) or supply to gsd-mcp-server --setup. Keep this file private."))
                }
            }
            .navigationTitle(String(localized: "Export MCP Key"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { onDone() }
                }
            }
        }
    }
}
