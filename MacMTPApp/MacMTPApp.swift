import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    static let mainWindowIdentifier = "mac-mtp-main"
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
                discoveryController: discoveryController,
                transferWindow: transferWindow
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
                    if CommandLine.arguments.contains("--reset-fixtures") {
                        // Measuring what File Provider costs per item needs a
                        // cold folder on demand. Recreating the fixture domains
                        // discards their replica, which is the only way to get
                        // one without unplugging a phone.
                        await domainController.resetAll()
                    } else {
                        await domainController.registerAutomatically()
                    }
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
            // Beside About, where macOS users look for this. Nothing here
            // depends on the main window, so the item works with every window
            // closed — which is the normal state for this app once a phone is
            // mounted and Finder has taken over.
            CommandGroup(after: .appInfo) {
                AcknowledgementsCommand()
            }
        }

        // The LGPL obliges us to ship libmtp's and libusb's notices, and a
        // window is where a user can actually find them. It is a separate
        // scene rather than a sheet so it can be opened without the main
        // window, and read beside it.
        Window("Acknowledgements", id: Self.acknowledgementsWindowIdentifier) {
            AcknowledgementsView()
        }
        .windowResizability(.contentMinSize)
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
