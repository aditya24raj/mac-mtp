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

    /// The one thing the user does not already know.
    ///
    /// Deliberately short: the headline says the extension is off, and "Open
    /// System Settings" lands on the File System Extensions pane itself, so
    /// spelling out the route there was telling them what they could already
    /// see. What is left is which switch to flip — the name is the
    /// extension's `CFBundleDisplayName`, the string System Settings shows.
    var recoverySuggestion: String? {
        switch self {
        case .disabled:
            "Turn on “Mac MTP File System”."
        case .notInstalled:
            "Reinstall Mac MTP to register “Mac MTP File System”."
        case .checking, .enabled, .failed:
            nil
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
}

private enum PendingDeviceOperation: Equatable, Sendable {
    case mounting
    case unmounting
}

private struct DeviceLifecycleRecord: Sendable {
    var descriptor: MTPDeviceDescriptor
    var isConnected: Bool
    var automaticMountEligible = false
    var automaticMountAttempted = false
    /// What the kernel currently reports, independent of helper progress.
    var kernelMount: URL?
    var pendingOperation: PendingDeviceOperation?
    /// The USB session a dead volume was last cleared for, so a clear that
    /// fails is reported instead of being repeated on every refresh.
    var clearAttemptedForSession: UInt64?
    var error: String?

    var mountState: DeviceMountState {
        switch pendingOperation {
        case .mounting: return .mounting
        case .unmounting: return .unmounting(kernelMount ?? Self.expectedMount(for: descriptor))
        case nil:
            if let kernelMount { return .mounted(kernelMount) }
            if let error { return .failed(error) }
            return .unmounted
        }
    }

    var reservesUSB: Bool { kernelMount != nil || pendingOperation != nil }

    private static func expectedMount(for descriptor: MTPDeviceDescriptor) -> URL {
        try! MTPMountContract.mountPoint(stableID: descriptor.stableID, displayName: descriptor.displayName)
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
    @Published private var deviceRecords: [String: DeviceLifecycleRecord] = [:]

    var mountStates: [String: DeviceMountState] {
        deviceRecords.mapValues(\.mountState)
    }

    var operationErrors: [String: String] {
        deviceRecords.compactMapValues { record in
            record.kernelMount == nil ? nil : record.error
        }
    }

    var onUSBReservationChanged: (([MTPDeviceDescriptor]) -> Void)?

    private let workspace: NSWorkspace
    private let helper: PrivilegedMountHelperClient
    private var cancellables: Set<AnyCancellable> = []
    private var refreshTimer: Timer?
    private var isDiscovering = false
    private var deferredMounts: Set<String> = []
    private var lastUSBReservation: [MTPDeviceDescriptor] = []
    private var usbSessions = USBMountSessions()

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
        let disconnectedIDs = Set(deviceRecords.keys).subtracting(incomingIDs)

        for (id, descriptor) in incoming {
            if var record = deviceRecords[id] {
                record.descriptor = descriptor
                record.isConnected = true
                if autoMount { record.automaticMountEligible = true }
                deviceRecords[id] = record
            } else {
                deviceRecords[id] = DeviceLifecycleRecord(
                    descriptor: descriptor,
                    isConnected: true,
                    automaticMountEligible: autoMount
                )
            }
        }
        for id in disconnectedIDs {
            deviceRecords[id]?.isConnected = false
            deviceRecords[id]?.automaticMountEligible = false
            deviceRecords[id]?.automaticMountAttempted = false
        }

        refreshMountStates()
        for id in disconnectedIDs {
            guard let device = deviceRecords[id]?.descriptor else { continue }
            unmountIfNeeded(device)
        }
        if autoMount { reconcileAutomaticMounts() }
    }

    func refresh() async {
        await refreshExtensionState()
        refreshMountStates()
        reconcileAutomaticMounts()
    }

    /// Discovery closes its temporary handles before a mount may claim USB.
    func setDiscoveryActive(_ active: Bool) {
        isDiscovering = active
        guard !active else { return }
        let pending = deferredMounts
        deferredMounts.removeAll()
        for id in pending {
            guard let record = deviceRecords[id], record.isConnected,
                  record.descriptor.availability == .ready else { continue }
            mount(record.descriptor)
        }
    }

    func mount(_ device: MTPDeviceDescriptor) {
        guard !isDiscovering else {
            deferredMounts.insert(device.stableID)
            return
        }
        guard extensionState == .enabled else {
            deviceRecords[device.stableID]?.error =
                "Enable the Mac MTP File System extension before mounting."
            publishUSBReservation()
            return
        }
        guard var record = deviceRecords[device.stableID], !record.reservesUSB else { return }

        record.pendingOperation = .mounting
        record.error = nil
        deviceRecords[device.stableID] = record
        usbSessions.record(USBMountSessions.currentSession(of: device), for: device.stableID)
        publishUSBReservation()

        Task {
            do {
                try await helper.mount(
                    stableID: device.stableID,
                    displayName: device.displayName
                )
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates()
                // A cable can be removed while the helper is still mounting.
                // Refresh has already started teardown in that case; do not
                // turn the intentional absence into a mount failure.
                guard deviceRecords[device.stableID]?.isConnected == true else { return }
                guard let mountURL = deviceRecords[device.stableID]?.kernelMount else {
                    throw PrivilegedMountHelperError.operationFailed(
                        "macOS did not report the new volume."
                    )
                }
                nudgeDiskArbitration(for: mountURL)
            } catch {
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates()
                if deviceRecords[device.stableID]?.isConnected != true { return }
                if let mountURL = deviceRecords[device.stableID]?.kernelMount {
                    // The mount landed even though its wrapper reported a
                    // late error; keep the kernel-observed truth.
                    deviceRecords[device.stableID]?.error = error.localizedDescription
                    nudgeDiskArbitration(for: mountURL)
                } else {
                    deviceRecords[device.stableID]?.error = error.localizedDescription
                }
                publishUSBReservation()
            }
        }
    }

    func unmount(_ device: MTPDeviceDescriptor) {
        deviceRecords[device.stableID]?.automaticMountAttempted = true
        unmountIfNeeded(device)
    }

    private func unmountIfNeeded(_ device: MTPDeviceDescriptor, thenRemount: Bool = false) {
        guard var record = deviceRecords[device.stableID],
              record.kernelMount != nil, record.pendingOperation == nil else { return }
        record.pendingOperation = .unmounting
        record.error = nil
        deviceRecords[device.stableID] = record
        publishUSBReservation()

        Task {
            do {
                try await helper.unmount(
                    stableID: device.stableID,
                    displayName: device.displayName
                )
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates()
                if thenRemount {
                    deviceRecords[device.stableID]?.automaticMountAttempted = false
                    reconcileAutomaticMounts()
                }
            } catch {
                // A failed helper call must reveal whether the kernel mount is
                // still present. Periodic refreshes preserve `.unmounting` to
                // prevent duplicates, but this operation has now finished.
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates(reconcileDevices: false)
                deviceRecords[device.stableID]?.error = error.localizedDescription
                publishUSBReservation()
            }
        }
    }

    /// Brings Finder forward without navigating to a device. With no window
    /// open, Finder answers the reopen event with its default one, where the
    /// phone is listed under Locations.
    func openFinder() {
        guard let finderURL = workspace.urlForApplication(
            withBundleIdentifier: "com.apple.finder"
        ) else {
            AppLog.mount.error("Could not locate Finder.")
            return
        }
        workspace.openApplication(at: finderURL, configuration: .init()) { _, error in
            if let error {
                AppLog.mount.error(
                    "Could not open Finder: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    /// The mount helper mounts through `mount(8)` directly (see
    /// `MacMTPMountHelper`), bypassing `diskutil`'s own mount path. Without a
    /// nudge, DiskArbitration never notices the new volume on its own, so it
    /// never gets a desktop icon or a Computer sidebar entry until something
    /// happens to resolve the mount path. Asking DiskArbitration to describe the
    /// volume forces that resolution without asking Finder to activate or open a
    /// window.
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
        // macOS 27 can open the File System Extensions pane directly. Earlier
        // versions, or a failed attempt, get the enclosing Login Items &
        // Extensions pane.
        if #available(macOS 27.0, *), FSClient.shared.openFileSystemExtensionsSettings() {
            return
        }
        SMAppService.openSystemSettingsLoginItems()
    }

    private func refreshExtensionState() async {
        do {
            let modules = try await FSClient.shared.installedExtensions
            guard let module = modules.first(where: {
                $0.bundleIdentifier == MTPMountContract.extensionBundleIdentifier
            }) else {
                extensionState = .notInstalled
                return
            }
            extensionState = module.isEnabled ? .enabled : .disabled
        } catch {
            extensionState = .failed(error.localizedDescription)
        }
    }

    private func refreshMountStates(reconcileDevices: Bool = true) {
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

        for id in Array(deviceRecords.keys) {
            guard var record = deviceRecords[id] else { continue }
            let expected = Self.mountPoint(for: record.descriptor).standardizedFileURL
            if let actual = mounted.first(where: { $0.standardizedFileURL == expected }) {
                record.kernelMount = actual
                if record.pendingOperation == .mounting {
                    record.pendingOperation = nil
                    record.error = nil
                }
            } else {
                record.kernelMount = nil
                if record.pendingOperation == nil { usbSessions.record(nil, for: id) }
            }
            deviceRecords[id] = record
        }
        if reconcileDevices {
            reconcileDisconnectedDevices()
            replaceDeadMounts()
        }
        publishUSBReservation()
    }

    private func reconcileAutomaticMounts() {
        guard extensionState == .enabled else { return }
        for id in Array(deviceRecords.keys) {
            guard var record = deviceRecords[id],
                  record.isConnected,
                  record.automaticMountEligible,
                  !record.automaticMountAttempted,
                  record.descriptor.availability == .ready else { continue }
            guard !record.reservesUSB else {
                // A volume already present at launch satisfies auto-mount.
                record.automaticMountAttempted = true
                deviceRecords[id] = record
                continue
            }
            record.automaticMountAttempted = true
            deviceRecords[id] = record
            mount(record.descriptor)
        }
    }

    /// Clears volumes left over from an earlier USB connection and mounts the
    /// phone again. See `USBMountSessions`.
    private func replaceDeadMounts() {
        for (id, record) in deviceRecords {
            guard record.isConnected, record.kernelMount != nil, record.pendingOperation == nil,
                  let session = USBMountSessions.currentSession(of: record.descriptor),
                  record.clearAttemptedForSession != session,
                  usbSessions.isLeftover(id, currentSession: session) else { continue }
            AppLog.mount.notice(
                "Replacing a volume left over from an earlier USB connection: \(id, privacy: .public)"
            )
            deviceRecords[id]?.clearAttemptedForSession = session
            unmountIfNeeded(record.descriptor, thenRemount: true)
        }
    }

    private func reconcileDisconnectedDevices() {
        for id in Array(deviceRecords.keys) {
            guard let record = deviceRecords[id], !record.isConnected else { continue }
            if record.kernelMount != nil {
                unmountIfNeeded(record.descriptor)
            } else if record.pendingOperation == nil {
                deviceRecords[id] = nil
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
        let reserved = deviceRecords.values.filter(\.reservesUSB)
            .map(\.descriptor).sorted { $0.stableID < $1.stableID }
        guard reserved != lastUSBReservation else { return }
        lastUSBReservation = reserved
        onUSBReservationChanged?(reserved)
    }

    static func mountPoint(for device: MTPDeviceDescriptor) -> URL {
        // Discovery already supplies a non-empty model/manufacturer fallback.
        try! MTPMountContract.mountPoint(stableID: device.stableID, displayName: device.displayName)
    }
}
