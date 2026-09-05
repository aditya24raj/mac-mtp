import AppKit
import SwiftUI

/// Owns the process lifetime, monitoring, and every lazily-created window.
///
/// The app has no background mode: it starts monitoring when launched and
/// stops when the last window closes, at which point the process quits.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let discoveryController = MTPDeviceDiscoveryController()
    private lazy var fileBrowserController = FileBrowserController(discoveryController: discoveryController)

    private var mainWindow: NSWindow?
    private var diagnosticsWindow: NSWindow?
    private var acknowledgementsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        startMonitoring()
        showMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        fileBrowserController.closeActiveSession()
        discoveryController.stopMonitoring()
        return .terminateNow
    }

    func windowWillClose(_ notification: Notification) {
        // Closing the one window closes the device handle it was browsing.
        if let window = notification.object as? NSWindow, window === mainWindow {
            fileBrowserController.closeActiveSession()
        }
    }

    func showMainWindow() {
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
        discoveryController.onDevicesChanged = { [weak self] devices in
            self?.fileBrowserController.handleDevicesChanged(devices)
        }
        discoveryController.startMonitoring()
    }

    private func makeMainWindow() -> NSWindow {
        let rootView = ContentView(
            discoveryController: discoveryController,
            fileBrowserController: fileBrowserController
        )
        let hosting = NSHostingController(rootView: rootView)
        let window = MainWindow(contentViewController: hosting)
        window.title = "Mac MTP"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        // The Journal/Mail layout: one unified titlebar row that the sidebar
        // runs up behind, so the traffic lights sit on the sidebar's material
        // instead of on a separate strip above it. The toolbar itself is left
        // for SwiftUI to install from the views' `.toolbar` content — assigning
        // an NSToolbar here instead leaves the window with a toolbar that
        // renders none of those items.
        window.toolbarStyle = .unified
        // No toolbar material and no hairline beneath it: the content runs
        // straight up to the top of the window on both sides of the divider.
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(NSSize(width: 900, height: 600))
        window.contentMinSize = NSSize(width: 720, height: 420)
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
}

/// The main window keeps a title for the Window menu but never draws one:
/// `NavigationSplitView` sets the window's title and title visibility from its
/// navigation title on every update, so hiding it once at creation does not
/// stick.
private final class MainWindow: NSWindow {
    override var titleVisibility: NSWindow.TitleVisibility {
        get { .hidden }
        set { _ = newValue }
    }
}
