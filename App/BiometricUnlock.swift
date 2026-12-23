import Foundation
import LocalAuthentication

/// An optional shortcut for the Password Lock. It is chosen per device, never
/// syncs or enters a backup, and the password always remains available.
@MainActor
final class BiometricUnlock: ObservableObject {
    enum Failure: Error, Equatable { case canceled, unavailable, enrollmentChanged }

    /// The system prompt, injectable so tests never present one.
    struct Authenticator {
        /// "Face ID", "Touch ID" or "Optic ID"; nil when the device cannot use it now.
        var name: @MainActor () -> String?
        /// Returns the enrollment state that authenticated the user.
        var authenticate: @MainActor (_ reason: String) async throws -> Data?

        static let live = Self(name: {
            let context = LAContext()
            guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
            switch context.biometryType {
            case .faceID: return "Face ID"
            case .touchID: return "Touch ID"
            case .opticID: return "Optic ID"
            default: return nil
            }
        }, authenticate: { reason in
            let context = LAContext()
            // The lock screen has its own password field.
            context.localizedFallbackTitle = ""
            guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { throw Failure.unavailable }
            do {
                guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) else { throw Failure.canceled }
            } catch { throw Failure.canceled }
            return context.evaluatedPolicyDomainState
        })
    }

    static let shared = BiometricUnlock()
    private static let enabledKey = "biometric-unlock-enabled-v1"
    private static let enrollmentKey = "biometric-unlock-enrollment-v1"
    private let defaults: UserDefaults
    private let authenticator: Authenticator
    @Published private(set) var isEnabled: Bool
    @Published private(set) var isAuthenticating = false

    init(defaults: UserDefaults = MobileDisplayPreferences.defaults, authenticator: Authenticator = .live) {
        self.defaults = defaults
        self.authenticator = authenticator
        isEnabled = defaults.bool(forKey: Self.enabledKey)
    }

    var name: String? { authenticator.name() }

    func enable() async throws {
        let enrollment = try await authenticate("Unlock Finances without typing your password.")
        defaults.set(true, forKey: Self.enabledKey)
        defaults.set(enrollment, forKey: Self.enrollmentKey)
        isEnabled = true
    }

    func disable() {
        defaults.removeObject(forKey: Self.enabledKey)
        defaults.removeObject(forKey: Self.enrollmentKey)
        isEnabled = false
    }

    /// Turns itself off when a face or fingerprint was added or removed since
    /// it was enabled, so a new enrollment has to know the password first.
    func unlock(_ store: MobileLedgerStore) async throws {
        guard isEnabled, store.requiresUnlock else { return }
        let enrollment = try await authenticate("Unlock your journals.")
        guard enrollment == defaults.data(forKey: Self.enrollmentKey) else {
            disable()
            throw Failure.enrollmentChanged
        }
        store.unlockAfterDeviceAuthentication()
    }

    private func authenticate(_ reason: String) async throws -> Data? {
        guard !isAuthenticating else { throw Failure.canceled }
        isAuthenticating = true
        defer { isAuthenticating = false }
        return try await authenticator.authenticate(reason)
    }
}
