import Foundation
import LocalAuthentication

/// Verifies device ownership via Face ID, Touch ID, or device passcode (`LAContext`) before
/// allowing unlocked-device passphrase recovery. App-target ONLY — never imported into `GSDKit`
/// or extensions. Fails closed if no device passcode is set (`passcodeNotSet`), and disables
/// Touch ID/Face ID reuse (`touchIDAuthenticationAllowableReuseDuration = 0`) so a prior unlock
/// cannot satisfy this check.
enum DeviceOwnerAuthorizer {
    enum AuthError: Error, LocalizedError {
        case passcodeNotSet
        case cancelled
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .passcodeNotSet:
                return String(localized: "A device passcode is required for on-device passphrase recovery. Set a device passcode in system settings or use your 56-character Recovery Key.")
            case .cancelled:
                return String(localized: "Verification was cancelled.")
            case .failed(let msg):
                return msg
            }
        }
    }

    @MainActor
    static func authorize(reason: String) async throws {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var evalError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &evalError) else {
            if let laErr = evalError as? LAError, laErr.code == .passcodeNotSet {
                throw AuthError.passcodeNotSet
            }
            throw AuthError.failed(evalError?.localizedDescription ?? String(localized: "Device verification is unavailable. Use your Recovery Key instead."))
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            guard ok else { throw AuthError.failed(String(localized: "Device verification failed.")) }
        } catch let laErr as LAError {
            switch laErr.code {
            case .userCancel, .appCancel, .systemCancel:
                throw AuthError.cancelled
            case .passcodeNotSet:
                throw AuthError.passcodeNotSet
            default:
                throw AuthError.failed(laErr.localizedDescription)
            }
        }
    }
}
