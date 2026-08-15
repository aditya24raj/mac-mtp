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
                .onChange(of: discoveryController.devices, initial: true) { _, devices in
                    Task { await domainController.synchronizeRealDevices(devices) }
                }
                .onDisappear {
                    discoveryController.stopMonitoring()
                }
        }
    }
}
