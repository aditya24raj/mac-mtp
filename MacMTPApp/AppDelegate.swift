import AppKit
import Combine
import SwiftUI

/// Owns the process lifetime, monitoring, and every lazily-created window.
///
/// File Provider domains and USB monitoring must exist independently of a
/// window. Keeping them here means a login launch can start with no window at
/// all, while a manual launch or Dock click creates the ordinary app window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let domainController = DeviceDomainController()
    private let discoveryController = MTPDeviceDiscoveryController()
    private let transferMonitor = TransferActivityMonitor()
    private let transferWindow = TransferWindowController()
    private let launchAtLoginController = LaunchAtLoginController()

    private var discoveryCancellable: AnyCancellable?
    private var startupTask: Task<Void, Never>?
    private var mainWindow: NSWindow?
    private var diagnosticsWindow: NSWindow?
    private var acknowledgementsWindow: NSWindow?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchAtLoginController.registerAutomaticallyIfNeeded()
        startMonitoring()

        if !Self.wasLaunchedAsLoginItem {
            showMainWindow()
        }
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        guard !flag else { return true }
        showMainWindow()
        return false
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        isTerminating = true

        // Disarm every source of new state before teardown, so neither a scan
        // nor a transfer-report wake can race with domain removal.
        discoveryCancellable = nil
        discoveryController.stopMonitoring()
        transferMonitor.stop()
        startupTask?.cancel()
        startupTask = nil

        Task {
            await domainController.removeAllDomains()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func windowWillClose(_ notification: Notification) {
        // NSWindow posts this before its visible state changes. Check on the
        // next run-loop turn, after the close has actually completed.
        DispatchQueue.main.async { [weak self] in
            self?.returnToBackgroundIfNoWindowsAreVisible()
        }
    }

    func showMainWindow() {
        // LSUIElement keeps a login launch entirely out of the Dock. Once the
        // user explicitly asks for the app, behave like an ordinary windowed
        // application for the rest of this run.
        NSApplication.shared.setActivationPolicy(.regular)
        let window = mainWindow ?? makeMainWindow()
        mainWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func showTransfers() {
        transferWindow.showOnRequest()
    }

    func showDiagnostics() {
        let window = diagnosticsWindow ?? makeDiagnosticsWindow()
        diagnosticsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func showAcknowledgements() {
        let window = acknowledgementsWindow ?? makeAcknowledgementsWindow()
        acknowledgementsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func startMonitoring() {
        transferMonitor.start()
        transferWindow.attach(to: transferMonitor)

        // Before monitoring, so a scan cannot refresh the dates the sweep is
        // about to read.
        domainController.discardExpiredData()

        // Published emits its current value on subscription, preserving the
        // old scene's initial reconciliation of cached descriptors. Every
        // later successful scan retries reconciliation even when the device
        // array itself did not change.
        discoveryCancellable = discoveryController.$lastScanDate
            .sink { [weak self] _ in
                guard let self else { return }
                let devices = discoveryController.devices
                Task { await domainController.synchronizeRealDevices(devices) }
            }

        discoveryController.startMonitoring()
        startupTask = Task { [domainController] in
            await domainController.ensurePlaceholderDomain()
            await domainController.removeStaleDomains()
        }
    }

    private func makeMainWindow() -> NSWindow {
        let rootView = ContentView(
            domainController: domainController,
            discoveryController: discoveryController,
            launchAtLoginController: launchAtLoginController,
            showDiagnostics: { [weak self] in self?.showDiagnostics() }
        )
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Mac MTP"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 680, height: 520))
        window.contentMinSize = NSSize(width: 680, height: 430)
        window.center()
        window.setFrameAutosaveName("MacMTPMainWindow")
        return window
    }

    private func makeDiagnosticsWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: DiagnosticsView())
        let window = NSWindow(contentViewController: hosting)
        window.title = "Diagnostics"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 520, height: 220))
        window.center()
        return window
    }

    private func makeAcknowledgementsWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: AcknowledgementsView())
        let window = NSWindow(contentViewController: hosting)
        window.title = "Acknowledgements"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 680, height: 600))
        window.contentMinSize = NSSize(width: 560, height: 480)
        window.center()
        window.setFrameAutosaveName("MacMTPAcknowledgementsWindow")
        return window
    }

    private func returnToBackgroundIfNoWindowsAreVisible() {
        guard !isTerminating else { return }

        // The transfer panel is intentionally excluded. It is a transient,
        // nonactivating progress surface and does not make the app a workspace
        // application. Only the three ordinary user-opened windows keep a Dock
        // presence alive.
        let hasVisibleWindow = [mainWindow, diagnosticsWindow, acknowledgementsWindow]
            .contains { $0?.isVisible == true }
        guard !hasVisibleWindow else { return }

        NSApplication.shared.setActivationPolicy(.accessory)
    }

    /// This value is only available while handling the initial open-app event.
    private static var wasLaunchedAsLoginItem: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
                == keyAELaunchedAsLogInItem
    }
}
