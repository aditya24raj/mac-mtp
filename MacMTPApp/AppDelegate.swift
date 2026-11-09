import AppKit
import SwiftUI

/// Owns the process lifetime, monitoring, and every lazily-created window.
///
/// USB monitoring must exist independently of a
/// window. Keeping them here means a login launch can start with no window at
/// all, while a manual launch or Dock click creates the ordinary app window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    // Not private: the Settings scene in `MacMTPApp` observes these directly,
    // since startup and extension preferences no longer live in the main window.
    let discoveryController = MTPDeviceDiscoveryController()
    let launchAtLoginController = LaunchAtLoginController()
    let fileSystemController = FileSystemController()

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

        discoveryController.stopMonitoring()
        return .terminateNow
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
        fileSystemController.onUSBReservationChanged = { [weak self] reserved in
            self?.discoveryController.setReservedDevices(reserved)
        }
        discoveryController.onScanningChanged = { [weak self] scanning in
            self?.fileSystemController.setDiscoveryActive(scanning)
        }
        discoveryController.onDevicesChanged = { [weak self] devices in
            self?.fileSystemController.setDevices(devices)
        }
        // Cached descriptors make an already-mounted volume visible at launch,
        // but only a live discovery result is proof that a phone is connected
        // and should trigger an automatic mount.
        fileSystemController.setDevices(discoveryController.devices, autoMount: false)
        discoveryController.startMonitoring()
        Task { await fileSystemController.refresh() }
    }

    private func makeMainWindow() -> NSWindow {
        let rootView = ContentView(
            discoveryController: discoveryController,
            fileSystemController: fileSystemController,
            showDiagnostics: { [weak self] in self?.showDiagnostics() }
        )
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Mac MTP"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        // The sidebar runs the full height of the window, so the toolbar has to
        // span both columns rather than sit in a separate title bar.
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 760, height: 480))
        window.contentMinSize = NSSize(width: 660, height: 420)
        window.center()
        window.setFrameAutosaveName("MacMTPMainWindow")

        // SwiftUI installs the NSToolbar after this run-loop turn. Toolbar
        // actions read better with their labels, as they do in Disk Utility.
        DispatchQueue.main.async { [weak window] in
            window?.toolbar?.displayMode = .iconAndLabel
        }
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
