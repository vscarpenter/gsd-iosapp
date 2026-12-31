import Foundation
import Observation
import GSDSync
import GSDWire

/// App-facing `@MainActor @Observable` facade over `E2EEVaultManager` so Settings views stay
/// thin and reactive. Coordinates post-unlock / post-rotation sync refreshes with `SyncCoordinator`.
@MainActor
@Observable
final class E2EEStateStore {
    private(set) var status: E2EEStatus?
    private(set) var isBusy = false
    private(set) var progress: E2EEProgress?
    private(set) var lastError: String?
    private(set) var statusNotice: String?
    /// Shown once in a dedicated copy/confirm sheet immediately after enable, regenerate, rotate, or reset.
    var freshRecoveryKey: String?
    var exportedMcpJson: String?

    private let manager: E2EEVaultManager
    private let coordinator: SyncCoordinator

    init(manager: E2EEVaultManager, coordinator: SyncCoordinator) {
        self.manager = manager
        self.coordinator = coordinator
    }

    func refresh() async {
        lastError = nil
        do {
            let next = try await manager.refreshStatus()
            status = next
            await coordinator.updateObservedE2EEStatus(next)
        } catch {
            // Leave previous status intact on transient network failure.
        }
    }

    func enableAndMigrate(passphrase: String) async -> Bool {
        await runOperation {
            let (_, recoveryKey) = try await self.manager.enableAndMigrate(
                passphrase: passphrase,
                onProgress: { [weak self] p in
                    await MainActor.run { self?.progress = p }
                }
            )
            self.freshRecoveryKey = recoveryKey
            self.statusNotice = String(localized: "End-to-end encryption enabled. Save your Recovery Key now.")
        }
    }

    func resumeMigration(passphrase: String?, recoveryKey: String?) async -> Bool {
        await runOperation {
            _ = try await self.manager.resumeMigration(
                passphrase: passphrase,
                recoveryKey: recoveryKey,
                onProgress: { [weak self] p in
                    await MainActor.run { self?.progress = p }
                }
            )
            self.statusNotice = String(localized: "Encryption migration completed.")
        }
    }

    func abortMigration() async -> Bool {
        await runOperation {
            try await self.manager.abortMigration()
            self.statusNotice = String(localized: "Migration cancelled. Sync returned to plaintext.")
        }
    }

    func unlock(passphrase: String?, recoveryKey: String?) async -> Bool {
        await runOperation {
            _ = try await self.manager.unlock(passphrase: passphrase, recoveryKey: recoveryKey)
            self.statusNotice = String(localized: "Vault unlocked. Syncing encrypted tasks…")
        }
    }

    func changePassphrase(currentPassphrase: String, newPassphrase: String) async -> Bool {
        await runOperation {
            _ = try await self.manager.changePassphrase(currentPassphrase: currentPassphrase, newPassphrase: newPassphrase)
            self.statusNotice = String(localized: "Encryption passphrase updated.")
        }
    }

    func forgotPassphraseWithDeviceOwnerAuth(newPassphrase: String) async -> Bool {
        lastError = nil; statusNotice = nil
        do {
            try await DeviceOwnerAuthorizer.authorize(
                reason: String(localized: "Verify your identity before resetting your sync encryption passphrase.")
            )
        } catch DeviceOwnerAuthorizer.AuthError.cancelled {
            return false
        } catch {
            lastError = error.localizedDescription
            return false
        }
        return await runOperation {
            _ = try await self.manager.resetPassphraseFromUnlockedDevice(newPassphrase: newPassphrase)
            self.statusNotice = String(localized: "Encryption passphrase reset.")
        }
    }

    func regenerateRecoveryKey() async -> Bool {
        await runOperation {
            let (_, recoveryKey) = try await self.manager.regenerateRecoveryKey()
            self.freshRecoveryKey = recoveryKey
            self.statusNotice = String(localized: "New Recovery Key generated. Save it now.")
        }
    }

    func exportMcpKey() async {
        lastError = nil
        do {
            exportedMcpJson = try await manager.exportMcpKeyJSON()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func rotateDek(newPassphrase: String, revokeOtherSessions: Bool) async -> Bool {
        await runOperation {
            let (_, recoveryKey) = try await self.manager.rotateDek(
                newPassphrase: newPassphrase,
                revokeOtherSessions: revokeOtherSessions,
                onProgress: { [weak self] p in
                    await MainActor.run { self?.progress = p }
                }
            )
            self.freshRecoveryKey = recoveryKey
            self.statusNotice = String(localized: "Encryption key rotated. Save your new Recovery Key.")
        }
    }

    func abortRotation() async -> Bool {
        await runOperation {
            _ = try await self.manager.abortRotation()
            self.statusNotice = String(localized: "Key rotation aborted losslessly. Your existing key remains active.")
        }
    }

    func resetVault(newPassphrase: String) async -> Bool {
        await runOperation {
            let (_, recoveryKey) = try await self.manager.resetVault(newPassphrase: newPassphrase)
            self.freshRecoveryKey = recoveryKey
            self.statusNotice = String(localized: "Vault reset. Save your new Recovery Key.")
        }
    }

    func acknowledgeVaultChanged(passphrase: String?, recoveryKey: String?) async -> Bool {
        await runOperation {
            _ = try await self.manager.acknowledgeVaultChanged(passphrase: passphrase, recoveryKey: recoveryKey)
            self.statusNotice = String(localized: "New vault confirmed and unlocked.")
        }
    }

    func signOutCleanup() {
        status = nil; lastError = nil; statusNotice = nil; freshRecoveryKey = nil; exportedMcpJson = nil
        _Concurrency.Task { await manager.signOutCleanup() }
    }

    func eraseLocalCleanup() {
        status = nil; lastError = nil; statusNotice = nil; freshRecoveryKey = nil; exportedMcpJson = nil
        _Concurrency.Task { await manager.eraseLocalCleanup() }
    }

    private func runOperation(_ body: @escaping @MainActor () async throws -> Void) async -> Bool {
        isBusy = true; progress = nil; lastError = nil; statusNotice = nil
        do {
            try await body()
            let next = try await manager.refreshStatus()
            status = next
            await coordinator.updateObservedE2EEStatus(next)
            if next.isEncryptedActive || !next.isSyncPaused {
                await coordinator.syncNow()
            }
            isBusy = false; progress = nil
            return true
        } catch {
            lastError = error.localizedDescription
            isBusy = false; progress = nil
            return false
        }
    }
}
