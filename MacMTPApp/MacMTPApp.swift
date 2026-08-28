import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    static let mainWindowIdentifier = "mac-mtp-main"
    static let diagnosticsWindowIdentifier = "mac-mtp-diagnostics"
    static let acknowledgementsWindowIdentifier = "mac-mtp-acknowledgements"

    @StateObject private var domainController = DeviceDomainController()
    @StateObject private var discoveryController = MTPDeviceDiscoveryController()
    @StateObject private var transferMonitor = TransferActivityMonitor()
    @StateObject private var transferWindow = TransferWindowController()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // A single `Window` rather than a `WindowGroup`: this app has one main
        // window, and reopening it should not stack up new copies.
        Window("Mac MTP", id: Self.mainWindowIdentifier) {
            ContentView(
                domainController: domainController,
                discoveryController: discoveryController
            )
                .task {
                    appDelegate.configure(
                        domainController: domainController,
                        discoveryController: discoveryController
                    )
                    transferMonitor.start()
                    transferWindow.attach(to: transferMonitor)
                    // Before monitoring, so a scan cannot refresh the dates
                    // the sweep is about to read.
                    domainController.discardExpiredData()
                    discoveryController.startMonitoring()
                    await domainController.ensurePlaceholderDomain()
                    await domainController.removeStaleDomains()
                }
                .onChange(of: discoveryController.lastScanDate, initial: true) { _, _ in
                    // Reconcile after every successful scan, even when the
                    // resulting device list is unchanged. This retries a
                    // domain removal that macOS may have temporarily rejected.
                    let devices = discoveryController.devices
                    Task { await domainController.synchronizeRealDevices(devices) }
                }
                // Monitoring intentionally outlives this window. macOS keeps
                // the app process running after its last window closes, and a
                // later USB detach must still remove the Finder domain.
        }
        .commands {
            CommandGroup(after: .windowArrangement) {
                Button("Transfers") {
                    transferWindow.showOnRequest()
                }
            }

            // Beside About, where macOS users look for this. Nothing here
            // depends on the main window, so the item works with every window
            // closed — which is the normal state for this app once a phone is
            // mounted and Finder has taken over.
            CommandGroup(after: .appInfo) {
                CollectDiagnosticsCommand()
                AcknowledgementsCommand()
            }
        }

        Window("Diagnostics", id: Self.diagnosticsWindowIdentifier) {
            DiagnosticsView()
        }
        .windowResizability(.contentSize)

        // The LGPL obliges us to ship libmtp's and libusb's notices, and our
        // own license agreement has to stay readable long after the page it
        // was accepted on. A window is where a user can actually find either.
        // It is a separate scene rather than a sheet so it can be opened
        // without the main window, and read beside it.
        Window("Acknowledgements", id: Self.acknowledgementsWindowIdentifier) {
            AcknowledgementsView()
        }
        .windowResizability(.contentMinSize)
    }
}

/// A command is a view so it can read `openWindow` from the environment.
private struct CollectDiagnosticsCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Collect Diagnostics…") {
            openWindow(id: MacMTPApp.diagnosticsWindowIdentifier)
        }
    }
}

/// The menu item, as a view so it can reach `openWindow`.
///
/// That environment value is only available to a view, and a `Button` closure
/// written inline in the command builder has no view to read it from.
private struct AcknowledgementsCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Acknowledgements…") {
            openWindow(id: MacMTPApp.acknowledgementsWindowIdentifier)
        }
    }
}
