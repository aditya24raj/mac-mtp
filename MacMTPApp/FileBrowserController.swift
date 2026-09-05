import Foundation

/// Owns at most one open `FileBrowserSession`, since only one libmtp handle
/// can be open in this process at a time.
@MainActor
final class FileBrowserController: ObservableObject {
    @Published private(set) var activeSession: FileBrowserSession?
    /// The device a connection is being opened for, if any. The sidebar shows
    /// a spinner on that row while it lasts.
    @Published private(set) var connectingDeviceID: String?
    @Published var errorMessage: String?

    private let discoveryController: MTPDeviceDiscoveryController

    init(discoveryController: MTPDeviceDiscoveryController) {
        self.discoveryController = discoveryController
    }

    /// Opens `device`, closing whatever session is open first — the handle is
    /// exclusive, so switching devices in the sidebar means handing it over.
    func browse(_ device: MTPDeviceDescriptor) {
        if let active = activeSession {
            guard active.device.stableID != device.stableID else { return }
            closeActiveSession()
        }
        guard connectingDeviceID != device.stableID else { return }
        errorMessage = nil
        connectingDeviceID = device.stableID
        Task {
            do {
                let session = try await FileBrowserSession.start(
                    for: device,
                    discoveryController: discoveryController
                )
                // The user may have moved on while the device was opening.
                guard connectingDeviceID == device.stableID else {
                    session.teardown()
                    return
                }
                activeSession = session
            } catch {
                guard connectingDeviceID == device.stableID else { return }
                errorMessage = error.localizedDescription
            }
            if connectingDeviceID == device.stableID {
                connectingDeviceID = nil
            }
        }
    }

    /// Closes the session out from under the user if its device disappears
    /// from the discovered list, since there is nothing left to browse.
    func handleDevicesChanged(_ devices: [MTPDeviceDescriptor]) {
        if let connectingDeviceID,
           !devices.contains(where: { $0.stableID == connectingDeviceID }) {
            self.connectingDeviceID = nil
        }
        guard let active = activeSession,
              !devices.contains(where: { $0.stableID == active.device.stableID }) else { return }
        closeActiveSession()
    }

    func closeActiveSession() {
        connectingDeviceID = nil
        guard let session = activeSession else { return }
        session.teardown()
        activeSession = nil
    }
}
