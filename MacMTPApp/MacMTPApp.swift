import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    @StateObject private var domainController = DeviceDomainController()
    @StateObject private var discoveryController = MTPDeviceDiscoveryController()

    var body: some Scene {
        WindowGroup {
            ContentView(
                domainController: domainController,
                discoveryController: discoveryController
            )
                .task {
                    discoveryController.startMonitoring()
                    await domainController.registerAutomatically()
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
    }
}
