import AppKit
import Combine
import ServiceManagement

/// Registers the app for login once, then leaves the decision to System
/// Settings. In particular, a user disabling the item there must not have that
/// decision undone by the next manual app launch.
@MainActor
final class LaunchAtLoginController: ObservableObject {
    private static let didAttemptRegistrationKey =
        "didAttemptAutomaticLaunchAtLoginRegistration"

    @Published private(set) var status: SMAppService.Status
    @Published private(set) var isChanging = false
    @Published private(set) var errorMessage: String?

    private let service: SMAppService
    private let defaults: UserDefaults
    private var activationCancellable: AnyCancellable?

    init(
        service: SMAppService = .mainApp,
        defaults: UserDefaults = .standard
    ) {
        self.service = service
        self.defaults = defaults
        status = service.status

        // ContentView is hosted by AppKit rather than a SwiftUI Window scene,
        // so observe application activation directly. This catches a change
        // made in System Settings before the user returns to Mac MTP.
        activationCancellable = NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refresh()
        }
    }

    var statusMessage: String {
        switch status {
        case .enabled:
            "Mac MTP starts automatically at login so device detection remains available."
        case .requiresApproval:
            "Automatic startup is disabled or awaiting approval in System Settings."
        case .notRegistered:
            "Mac MTP does not start automatically at login."
        case .notFound:
            // Also what macOS reports once the user turns the login item off
            // in System Settings, so this reads as that far more likely case.
            "Mac MTP is turned off in Login Items and will not start at login."
        @unknown default:
            "Automatic startup status is unavailable."
        }
    }

    /// True when registration is the app's to make. A `requiresApproval`
    /// state is the user's to resolve in System Settings, and calling
    /// `register()` again cannot clear it.
    var canEnable: Bool {
        status == .notRegistered || status == .notFound
    }

    var needsAttention: Bool {
        status == .requiresApproval
            || status == .notRegistered
            || status == .notFound
    }

    /// Called for every process launch, but performs at most one automatic
    /// registration attempt across the installation's lifetime.
    func registerAutomaticallyIfNeeded() {
        guard !defaults.bool(forKey: Self.didAttemptRegistrationKey) else {
            refresh()
            return
        }

        // Commit the one-shot decision before calling Service Management. A
        // failure is surfaced with an explicit retry; silently retrying at the
        // next launch could reverse a choice made in System Settings.
        defaults.set(true, forKey: Self.didAttemptRegistrationKey)

        guard status != .enabled, status != .requiresApproval else { return }
        requestRegistration()
    }

    /// A visible recovery action for an actual first-attempt failure. Unlike an
    /// automatic retry, this has fresh user intent behind it.
    func retryRegistration() {
        requestRegistration()
    }

    /// Re-registers after the user turned the login item off in System
    /// Settings. Only ever reached by pressing the button, which is the fresh
    /// intent the one-shot automatic attempt deliberately lacks.
    func enableAtLogin() {
        requestRegistration()
    }

    private func requestRegistration() {
        guard !isChanging else { return }

        isChanging = true
        errorMessage = nil

        do {
            try service.register()
        } catch {
            // Registration can be recorded successfully while macOS still
            // denies launch permission. That is an approval state with a clear
            // recovery path below, not a failed toggle operation.
            if service.status != .requiresApproval {
                errorMessage = "Could not update Launch at Login: \(error.localizedDescription)"
            }
        }

        refresh()
        isChanging = false
    }

    /// The user can change Login Items directly in System Settings while this
    /// app is open, so the service is the source of truth whenever we activate.
    func refresh() {
        status = service.status
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
