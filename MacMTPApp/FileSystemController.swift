import AppKit
import Combine
import Darwin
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
    /// What the kernel currently reports, independent of mount-call progress.
    var kernelMount: URL?
    /// Last mount path returned by `FSClient.mountSingleVolume` for this device.
    var knownMount: URL?
    var pendingOperation: PendingDeviceOperation?
    /// The USB session a dead volume was last cleared for, so a clear that
    /// fails is reported instead of being repeated on every refresh.
    var clearAttemptedForSession: UInt64?
    var error: String?

    var mountState: DeviceMountState {
        switch pendingOperation {
        case .mounting: return .mounting
        case .unmounting:
            return .unmounting(kernelMount ?? knownMount ?? URL(fileURLWithPath: "/Volumes", isDirectory: true))
        case nil:
            if let kernelMount { return .mounted(kernelMount) }
            if let error { return .failed(error) }
            return .unmounted
        }
    }

    var reservesUSB: Bool { kernelMount != nil || pendingOperation != nil }
}

private struct MountedMacMTPVolume: Sendable {
    let mountURL: URL
    let mountedFrom: String
}

/// Owns the host side of the FSKit lifecycle.
///
/// On macOS 27, `FSClient.shared.mountSingleVolume` mounts a per-device
/// `FSPathURLResource` directly under `/Volumes/` as a local volume, so Finder
/// lists the phone under Locations without a privileged helper or carrier disk.
/// Mount state always comes from the kernel's mounted-volume list, never from
/// whether a call happened to succeed.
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
    private var cancellables: Set<AnyCancellable> = []
    private var refreshTimer: Timer?
    private var isDiscovering = false
    private var deferredMounts: Set<String> = []
    private var lastUSBReservation: [MTPDeviceDescriptor] = []
    private var usbSessions = USBMountSessions()

    init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace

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
                let markerURL = try Self.pathResourceURL(for: device.stableID)
                let resource = FSPathURLResource(url: markerURL, writable: false)
                let mountedURL = try await Self.mountSingleVolume(
                    resource: resource,
                    bundleID: MTPMountContract.extensionBundleIdentifier,
                    options: []
                )
                AppLog.mount.info(
                    "FSClient mounted \(device.stableID, privacy: .public) at \(mountedURL.path, privacy: .public)"
                )
                deviceRecords[device.stableID]?.knownMount = mountedURL.standardizedFileURL
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates()
                // A cable can be removed while FSKit is still mounting.
                // Refresh has already started teardown in that case; do not
                // turn the intentional absence into a mount failure.
                guard deviceRecords[device.stableID]?.isConnected == true else { return }
                guard deviceRecords[device.stableID]?.kernelMount != nil else {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(ENOENT),
                        userInfo: [NSLocalizedDescriptionKey: "macOS did not report the new volume."]
                    )
                }
            } catch {
                AppLog.mount.error(
                    "FSClient mount failed for \(device.stableID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates()
                if deviceRecords[device.stableID]?.isConnected != true { return }
                deviceRecords[device.stableID]?.error = error.localizedDescription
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
              let mountURL = record.kernelMount,
              record.pendingOperation == nil else { return }
        record.pendingOperation = .unmounting
        record.error = nil
        deviceRecords[device.stableID] = record
        publishUSBReservation()

        Task {
            do {
                try await Self.unmountVolume(at: mountURL)
                AppLog.mount.info(
                    "Unmounted \(device.stableID, privacy: .public) from \(mountURL.path, privacy: .public)"
                )
                deviceRecords[device.stableID]?.pendingOperation = nil
                deviceRecords[device.stableID]?.knownMount = nil
                refreshMountStates()
                if thenRemount {
                    deviceRecords[device.stableID]?.automaticMountAttempted = false
                    reconcileAutomaticMounts()
                }
            } catch {
                AppLog.mount.error(
                    "Unmount failed for \(device.stableID, privacy: .public) at \(mountURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                deviceRecords[device.stableID]?.pendingOperation = nil
                refreshMountStates(reconcileDevices: false)
                deviceRecords[device.stableID]?.error = error.localizedDescription
                publishUSBReservation()
            }
        }
    }

    private static func pathResourceURL(for stableID: String) throws -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = caches
            .appendingPathComponent(MTPMountContract.appBundleIdentifier, isDirectory: true)
            .appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = try MTPMountContract.pathResourceURL(for: stableID, in: directory)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        }
        return fileURL
    }

    private static func mountSingleVolume(
        resource: FSResource,
        bundleID: String,
        options: [String]
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            FSClient.shared.mountSingleVolume(
                resource: resource,
                bundleID: bundleID,
                options: options
            ) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(
                        throwing: NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(EIO),
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "macOS did not return a mount path for the volume."
                            ]
                        )
                    )
                }
            }
        }
    }

    private static func unmountVolume(at mountURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            FileManager.default.unmountVolume(at: mountURL, options: [.withoutUI]) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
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

    func openFileSystemExtensionSettings() {
        if FSClient.shared.openFileSystemExtensionsSettings() {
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
        var mountBuffer: UnsafeMutablePointer<statfs>?
        let mountCount = getmntinfo(&mountBuffer, MNT_NOWAIT)
        let mounted: [MountedMacMTPVolume]
        if mountCount > 0, let mountBuffer {
            mounted = (0..<Int(mountCount)).compactMap { index in
                let entry = mountBuffer[index]
                let fsType = Self.fileSystemString(entry.f_fstypename)
                guard fsType == MTPMountContract.fileSystemShortName else { return nil }
                return MountedMacMTPVolume(
                    mountURL: URL(
                        fileURLWithPath: Self.fileSystemString(entry.f_mntonname),
                        isDirectory: true
                    ).standardizedFileURL,
                    mountedFrom: Self.fileSystemString(entry.f_mntfromname)
                )
            }
        } else {
            mounted = []
        }

        for id in Array(deviceRecords.keys) {
            guard var record = deviceRecords[id] else { continue }
            let matched = Self.matchingMount(for: record, in: mounted)
            if let matched {
                record.kernelMount = matched.mountURL
                record.knownMount = matched.mountURL
                if record.pendingOperation == .mounting {
                    record.pendingOperation = nil
                    record.error = nil
                }
            } else {
                record.kernelMount = nil
                if record.pendingOperation == nil {
                    record.knownMount = nil
                    usbSessions.record(nil, for: id)
                }
            }
            deviceRecords[id] = record
        }
        if reconcileDevices {
            reconcileDisconnectedDevices()
            replaceDeadMounts()
        }
        publishUSBReservation()
    }

    private static func matchingMount(
        for record: DeviceLifecycleRecord,
        in mounted: [MountedMacMTPVolume]
    ) -> MountedMacMTPVolume? {
        let stableID = record.descriptor.stableID
        if let bySource = mounted.first(where: { $0.mountedFrom.contains(stableID) }) {
            return bySource
        }
        if let knownMount = record.knownMount,
           let byKnownPath = mounted.first(where: { $0.mountURL == knownMount }) {
            return byKnownPath
        }
        return nil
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
}
