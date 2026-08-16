import AppKit

/// Holds the quit open long enough to unregister every File Provider domain.
///
/// Domains are persistent system state owned by `fileproviderd`, not by this
/// process, so without this the phone's Location stays in Finder after the app
/// is gone — and a later unplug has no running scan loop to remove it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var domainController: DeviceDomainController?
    private var discoveryController: MTPDeviceDiscoveryController?

    func configure(
        domainController: DeviceDomainController,
        discoveryController: MTPDeviceDiscoveryController
    ) {
        self.domainController = domainController
        self.discoveryController = discoveryController
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        guard let domainController else { return .terminateNow }

        // Stop the three-second scan before teardown so a scan in flight cannot
        // re-add the domain that is being removed.
        discoveryController?.stopMonitoring()

        Task {
            await domainController.removeAllDomains()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
