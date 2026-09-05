import AppKit
import Combine
import Darwin
import DiskArbitration
import FSKit
import Foundation
import ServiceManagement

enum FileSystemExtensionState: Equatable, Sendable {
    case checking
    case enabled
    case disabled
    case notInstalled
    case failed(String)

    var message: String {
        switch self {
        case .checking:
            "Checking the File System extension…"
        case .enabled:
            "The File System extension is installed and enabled."
        case .disabled:
            "The File System extension is installed but disabled in System Settings."
        case .notInstalled:
            "The File System extension is not registered with macOS."
        case .failed(let message):
            "Could not check the File System extension: \(message)"
        }
    }

    var needsAttention: Bool {
        self != .enabled && self != .checking
    }
}

enum DeviceMountState: Equatable, Sendable {
    case unmounted
    case mounting
    case mounted(URL)
    case unmounting(URL)
    case failed(String)

    var reservesUSB: Bool {
        switch self {
        case .mounting, .mounted, .unmounting:
            true
        case .unmounted, .failed:
            false
        }
    }
}

/// Owns the host side of the FSKit lifecycle.
///
/// macOS 26.5 exposes extension discovery through `FSClient`, but its public
/// app-facing mount API arrives later. Until that API is available, a narrowly
/// scoped root launch daemon installed by the signed package prepares the mount
/// directory and invokes the system mount tool as the authenticated caller.
/// Mount state itself always comes from the kernel's mounted-volume list, never
/// from whether a command happened to exit zero.
@MainActor
final class FileSystemController: ObservableObject {
    @Published private(set) var extensionState: FileSystemExtensionState = .checking
    @Published private(set) var mountStates: [String: DeviceMountState] = [:]
    @Published private(set) var operationErrors: [String: String] = [:]

    var onUSBReservationChanged: ((Bool) -> Void)?

    private let workspace: NSWorkspace
    private let helper: PrivilegedMountHelperClient
    private var knownDevices: [String: MTPDeviceDescriptor] = [:]
    private var connectedDeviceIDs: Set<String> = []
    private var autoMountEligibleDeviceIDs: Set<String> = []
    /// Records the one automatic mount attempt made for each physical
    /// connection. A user-requested unmount therefore stays unmounted until
    /// the cable is reconnected, while a new connection always mounts once.
    private var autoMountAttemptedDeviceIDs: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private var refreshTimer: Timer?
    private var lastUSBReservation = false

    init(
        workspace: NSWorkspace = .shared,
        helper: PrivilegedMountHelperClient = PrivilegedMountHelperClient()
    ) {
        self.workspace = workspace
        self.helper = helper

        let center = workspace.notificationCenter
        center.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMountStates() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { await self?.refresh() }
            }
            .store(in: &cancellables)

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.refreshMountStates() }
        }
    }

    func setDevices(_ devices: [MTPDeviceDescriptor], autoMount: Bool = true) {
        let incoming = Dictionary(uniqueKeysWithValues: devices.map { ($0.stableID, $0) })
        let incomingIDs = Set(incoming.keys)
        let disconnectedIDs = connectedDeviceIDs.subtracting(incomingIDs)

        // Retain a disconnected descriptor until its mount has gone away: the
        // helper needs its display name to derive and validate the mount point.
        knownDevices.merge(incoming) { _, latest in latest }
        connectedDeviceIDs = incomingIDs
        if autoMount {
            autoMountEligibleDeviceIDs.formUnion(incomingIDs)
        }
        autoMountEligibleDeviceIDs.subtract(disconnectedIDs)
        autoMountAttemptedDeviceIDs.subtract(disconnectedIDs)

        refreshMountStates()
        for id in disconnectedIDs {
            guard let device = knownDevices[id] else { continue }
            unmountIfNeeded(device)
        }
        if autoMount { reconcileAutomaticMounts() }
    }

    func refresh() async {
        await refreshExtensionState()
        refreshMountStates()
        reconcileAutomaticMounts()
    }

    func mount(_ device: MTPDeviceDescriptor) {
        guard extensionState == .enabled else {
            mountStates[device.stableID] = .failed(
                "Enable the Mac MTP File System extension before mounting."
            )
            publishUSBReservation()
            return
        }
        guard !mountStates[device.stableID, default: .unmounted].reservesUSB else { return }

        mountStates[device.stableID] = .mounting
        operationErrors[device.stableID] = nil
        publishUSBReservation()

        Task {
            do {
                try await helper.mount(
                    stableID: device.stableID,
                    displayName: device.displayName
                )
                refreshMountStates()
                // A cable can be removed while the helper is still mounting.
                // Refresh has already started teardown in that case; do not
                // turn the intentional absence into a mount failure.
                guard connectedDeviceIDs.contains(device.stableID) else { return }
                guard case .mounted(let mountURL) = mountStates[device.stableID] else {
                    throw PrivilegedMountHelperError.operationFailed(
                        "macOS did not report the new volume."
                    )
                }
                nudgeDiskArbitration(for: mountURL)
            } catch {
                refreshMountStates()
                if !connectedDeviceIDs.contains(device.stableID) { return }
                if case .mounted(let mountURL) = mountStates[device.stableID] {
                    // The mount landed even though its wrapper reported a
                    // late error; keep the kernel-observed truth.
                    operationErrors[device.stableID] = Self.friendlyMessage(for: error)
                    nudgeDiskArbitration(for: mountURL)
                } else {
                    mountStates[device.stableID] = .failed(Self.friendlyMessage(for: error))
                }
                publishUSBReservation()
            }
        }
    }

    func unmount(_ device: MTPDeviceDescriptor) {
        autoMountAttemptedDeviceIDs.insert(device.stableID)
        unmountIfNeeded(device)
    }

    private func unmountIfNeeded(_ device: MTPDeviceDescriptor) {
        guard case .mounted(let url) = mountStates[device.stableID] else { return }
        mountStates[device.stableID] = .unmounting(url)
        operationErrors[device.stableID] = nil
        publishUSBReservation()

        Task {
            do {
                try await helper.unmount(
                    stableID: device.stableID,
                    displayName: device.displayName
                )
                refreshMountStates()
            } catch {
                // A failed helper call must reveal whether the kernel mount is
                // still present. Periodic refreshes preserve `.unmounting` to
                // prevent duplicates, but this operation has now finished.
                refreshMountStates(preservingUnmounting: false, reconcileDevices: false)
                if case .mounted = mountStates[device.stableID] {
                    // Keep the kernel-observed truth and USB reservation.
                    operationErrors[device.stableID] = Self.friendlyMessage(for: error)
                } else {
                    mountStates[device.stableID] = .failed(Self.friendlyMessage(for: error))
                }
                publishUSBReservation()
            }
        }
    }

    func openInFinder(_ device: MTPDeviceDescriptor) {
        guard case .mounted(let mountURL) = mountStates[device.stableID] else { return }

        // Opening the mount URL directly asks the sandboxed app to access the
        // volume and macOS denies it. Finder does have access, so ask Finder to
        // reveal a known child instead. Its containing window is then the MTP
        // volume itself, rather than the mount's hidden /Volumes parent.
        let target = device.storages.first.map {
            mountURL.appendingPathComponent($0.name, isDirectory: true)
        } ?? mountURL
        workspace.activateFileViewerSelecting([target])
    }

    /// The mount helper mounts through `mount(8)` directly (see
    /// `MacMTPMountHelper`), bypassing `diskutil`'s own mount path. Without a
    /// nudge, DiskArbitration never notices the new volume on its own, so it
    /// never gets a desktop icon or a Computer sidebar entry until something
    /// happens to resolve the mount path — such as "Open in Finder". Asking
    /// DiskArbitration to describe the volume forces that resolution without
    /// asking Finder to activate or open a window.
    private func nudgeDiskArbitration(for mountURL: URL) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            AppLog.mount.error("Could not create a DiskArbitration session.")
            return
        }
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, mountURL as CFURL)
        else {
            AppLog.mount.error(
                "DiskArbitration could not resolve \(mountURL.path, privacy: .public)."
            )
            return
        }
        guard DADiskCopyDescription(disk) != nil else {
            AppLog.mount.error(
                "DiskArbitration returned no description for \(mountURL.path, privacy: .public)."
            )
            return
        }
    }

    func openFileSystemExtensionSettings() {
        // FSClient gains a direct settings method in the next SDK. Keep this
        // runtime path so the same binary adopts it when present, while 26.5
        // opens the enclosing Login Items & Extensions pane.
        let selector = Selector(("openFileSystemExtensionsSettings"))
        if FSClient.shared.responds(to: selector) {
            FSClient.shared.perform(selector)
        } else {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func refreshExtensionState() async {
        do {
            let modules = try await FSClient.shared.installedExtensions
            guard let module = modules.first(where: {
                $0.bundleIdentifier == Self.extensionBundleIdentifier
            }) else {
                extensionState = .notInstalled
                return
            }
            extensionState = module.isEnabled ? .enabled : .disabled
        } catch {
            extensionState = .failed(error.localizedDescription)
        }
    }

    private func refreshMountStates(
        preservingUnmounting: Bool = true,
        reconcileDevices: Bool = true
    ) {
        // FileManager's mounted-volume list can briefly retain an FSKit volume
        // after umount(8) has completed. Read the kernel mount table directly
        // so an app-initiated unmount is reflected immediately and USB access
        // is released for discovery again.
        var mountBuffer: UnsafeMutablePointer<statfs>?
        let mountCount = getmntinfo(&mountBuffer, MNT_NOWAIT)
        let mounted: Set<URL>
        if mountCount > 0, let mountBuffer {
            mounted = Set((0..<Int(mountCount)).map { index in
                URL(
                    fileURLWithPath: Self.fileSystemString(mountBuffer[index].f_mntonname),
                    isDirectory: true
                ).standardizedFileURL
            })
        } else {
            mounted = []
        }

        for device in knownDevices.values {
            let expected = Self.mountPoint(for: device).standardizedFileURL
            if let actual = mounted.first(where: { $0.standardizedFileURL == expected }) {
                // Keep an in-flight teardown reserved until the kernel mount
                // actually disappears. Resetting it to `.mounted` on every
                // timer tick could launch duplicate helper operations.
                if preservingUnmounting,
                   case .unmounting = mountStates[device.stableID] {
                    continue
                }
                mountStates[device.stableID] = .mounted(actual)
            } else {
                switch mountStates[device.stableID] {
                case .mounting, .failed:
                    break
                default:
                    mountStates[device.stableID] = .unmounted
                }
            }
        }
        if reconcileDevices { reconcileDisconnectedDevices() }
        publishUSBReservation()
    }

    private func reconcileAutomaticMounts() {
        guard extensionState == .enabled else { return }
        let pending = connectedDeviceIDs
            .intersection(autoMountEligibleDeviceIDs)
            .subtracting(autoMountAttemptedDeviceIDs)
        for id in pending {
            guard let device = knownDevices[id], device.availability == .ready else { continue }
            let state = mountStates[id, default: .unmounted]
            guard !state.reservesUSB else {
                // A volume already present at launch satisfies auto-mount.
                autoMountAttemptedDeviceIDs.insert(id)
                continue
            }
            autoMountAttemptedDeviceIDs.insert(id)
            mount(device)
        }
    }

    private func reconcileDisconnectedDevices() {
        for id in Set(knownDevices.keys).subtracting(connectedDeviceIDs) {
            guard let device = knownDevices[id] else { continue }
            switch mountStates[id, default: .unmounted] {
            case .mounted:
                unmountIfNeeded(device)
            case .mounting, .unmounting:
                break
            case .unmounted, .failed:
                knownDevices[id] = nil
                mountStates[id] = nil
                operationErrors[id] = nil
            }
        }
    }

    private static func fileSystemString<T>(_ value: T) -> String {
        withUnsafePointer(to: value) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
                String(cString: $0)
            }
        }
    }

    private func publishUSBReservation() {
        let reserved = mountStates.values.contains(where: \.reservesUSB)
        guard reserved != lastUSBReservation else { return }
        lastUSBReservation = reserved
        onUSBReservationChanged?(reserved)
    }

    static var extensionBundleIdentifier: String {
        (Bundle.main.bundleIdentifier ?? "dev.mac-mtp.app") + ".fskit"
    }

    static func mountPoint(for device: MTPDeviceDescriptor) -> URL {
        let safeName = device.displayName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return URL(fileURLWithPath: "/Volumes/Mac MTP - \(safeName)", isDirectory: true)
    }

    private static func friendlyMessage(for error: any Error) -> String {
        return error.localizedDescription
    }
}
