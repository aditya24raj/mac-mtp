import Foundation

@MainActor
final class MTPDeviceDiscoveryController: ObservableObject {
    private enum WakeReason: Equatable, Sendable {
        case hotplug
        case periodic
    }

    /// A phone attaching fires one hotplug event per USB interface, and libmtp
    /// cannot open the device until that burst has settled.
    private static let hotplugSettleDelay = Duration.milliseconds(400)

    /// A device that is attached but not `.ready` is usually waiting on the
    /// user to unlock the phone and pick File Transfer. No USB event marks that
    /// moment, so keep the old cadence until the device answers.
    private static let unavailableDeviceRetryInterval = Duration.seconds(3)

    /// Nothing is pending, so rescan rarely: only to pick up storage figures
    /// that changed under a connected phone.
    private static let idleReconcileInterval = Duration.seconds(30)

    /// libusb could not arm hotplug callbacks on this system. Fall back to the
    /// poll this class used before they existed.
    private static let fallbackPollInterval = Duration.seconds(3)

    /// Keep disconnect detection prompt while a device is mounted. Scans reuse
    /// its descriptor and only open devices whose sessions are not reserved.
    private static let mountedPresencePollInterval = Duration.seconds(1)

    @Published private(set) var devices: [MTPDeviceDescriptor] = []
    @Published private(set) var isScanning = false
    @Published private(set) var errorMessage: String?
    private var isWatchingUSBEvents = false

    var onScanningChanged: ((Bool) -> Void)?
    var onDevicesChanged: (([MTPDeviceDescriptor]) -> Void)?

    private let discovery: any MTPDeviceDiscovering
    private let hotplugMonitor = USBHotplugMonitor()
    private var wakeContinuation: AsyncStream<WakeReason>.Continuation?
    private var wakeLoopTask: Task<Void, Never>?
    private var hotplugTask: Task<Void, Never>?
    private var reconcileTask: Task<Void, Never>?
    private var reconcileInterval: Duration?
    private var isMonitoring = false
    /// Set when a wake lands while a scan is already in flight, so the result
    /// the caller is about to publish is not the stale one it started with.
    private var hasPendingRescan = false
    private var reservedDevices: [MTPDeviceDescriptor] = []

    private static let logger = AppLog.discovery

    init(discovery: (any MTPDeviceDiscovering)? = nil) {
        let cachedDevices = (try? MTPDeviceRegistry.live().loadDevices()) ?? []
        self.discovery = discovery ?? LibMTPDeviceDiscovery(cachedDevices: cachedDevices)
        devices = cachedDevices
    }

    deinit {
        wakeLoopTask?.cancel()
        hotplugTask?.cancel()
        reconcileTask?.cancel()
        wakeContinuation?.finish()
    }

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        // Only the fact that a rescan is owed matters, never how many are owed,
        // so overlapping wakes collapse into one. The stream is per-run because
        // cancelling its consumer retires it for good.
        let (wakeStream, wakeContinuation) = AsyncStream<WakeReason>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        self.wakeContinuation = wakeContinuation

        if let hotplugEvents = hotplugMonitor.start() {
            isWatchingUSBEvents = true
            hotplugTask = Task { [weak self] in
                for await event in hotplugEvents {
                    Self.logger.info("USB \(String(describing: event), privacy: .public)")
                    if case .deviceLeft(let location) = event {
                        self?.removeDisconnectedDevice(at: location)
                    }
                    wakeContinuation.yield(.hotplug)
                }
                // A stream that ends on its own means libusb stopped
                // delivering, so the timed reconcile has to widen back into a
                // real poll. A cancelled one means teardown, which must not
                // start anything.
                guard !Task.isCancelled, let self else { return }
                isWatchingUSBEvents = false
                scheduleReconcile()
            }
        }

        scheduleReconcile()
        wakeLoopTask = Task { [weak self] in await self?.runWakeLoop(wakeStream) }
    }

    /// Publish physical disconnects immediately without opening an MTP session.
    private func removeDisconnectedDevice(at location: USBDeviceLocation?) {
        guard let location else { return }
        let remaining = devices.filter {
            $0.vendorID != location.vendorID
                || $0.productID != location.productID
                || $0.deviceNumber != location.deviceNumber
        }
        guard remaining != devices else { return }
        devices = remaining
        onDevicesChanged?(remaining)
        scheduleReconcile()
    }

    func stopMonitoring() {
        isMonitoring = false
        wakeLoopTask?.cancel()
        wakeLoopTask = nil
        hotplugTask?.cancel()
        hotplugTask = nil
        reconcileTask?.cancel()
        reconcileTask = nil
        reconcileInterval = nil
        wakeContinuation?.finish()
        wakeContinuation = nil
        hotplugMonitor.stop()
        isWatchingUSBEvents = false
    }

    func refresh() async {
        removeDevicesNoLongerPresentOnUSB()
        guard !isScanning else {
            hasPendingRescan = true
            return
        }
        isScanning = true
        onScanningChanged?(true)
        defer {
            isScanning = false
            onScanningChanged?(false)
        }

        repeat {
            hasPendingRescan = false
            do {
                let discovered = try await discovery.scan(reserving: reservedDevices)
                devices = discovered
                onDevicesChanged?(discovered)
                persistReadyDevices(discovered)
                errorMessage = nil
                Self.logger.info("Discovered \(discovered.count) MTP device(s)")
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
                Self.logger.error(
                    "MTP discovery failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        } while hasPendingRescan

        scheduleReconcile()
    }

    /// Reserve only the devices FSKit is mounting, using, or unmounting.
    /// Other phones must remain discoverable while those sessions are owned.
    func setReservedDevices(_ devices: [MTPDeviceDescriptor]) {
        guard devices != reservedDevices else { return }
        reservedDevices = devices
        if isScanning { hasPendingRescan = true }
        wakeContinuation?.yield(.periodic)
        scheduleReconcile()
    }

    private func persistReadyDevices(_ devices: [MTPDeviceDescriptor]) {
        do {
            let registry = try MTPDeviceRegistry.live()
            let readyDevices = devices.filter { $0.availability == .ready }
            if try registry.loadDevices() == readyDevices {
                if !readyDevices.isEmpty { try registry.touchDevices() }
            } else {
                try registry.saveDevices(readyDevices)
            }
        } catch {
            Self.logger.error(
                "Could not persist device discovery: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func runWakeLoop(_ wakeStream: AsyncStream<WakeReason>) async {
        await refresh()
        for await reason in wakeStream {
            if Task.isCancelled { return }
            if reason == .hotplug {
                do {
                    try await Task.sleep(for: Self.hotplugSettleDelay)
                } catch {
                    return
                }
            }
            await refresh()
        }
    }

    /// The interval between unprompted rescans, which depends on what the last
    /// scan found rather than on a fixed cadence.
    private var desiredReconcileInterval: Duration {
        if !reservedDevices.isEmpty { return Self.mountedPresencePollInterval }
        guard isWatchingUSBEvents else { return Self.fallbackPollInterval }
        let awaitingDevice = devices.contains { $0.availability == .unavailable }
        return awaitingDevice ? Self.unavailableDeviceRetryInterval : Self.idleReconcileInterval
    }

    private func scheduleReconcile() {
        guard isMonitoring else { return }
        let interval = desiredReconcileInterval
        guard interval != reconcileInterval || reconcileTask == nil else { return }

        reconcileInterval = interval
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                self?.wakeContinuation?.yield(.periodic)
            }
        }
    }

    private func removeDevicesNoLongerPresentOnUSB() {
        guard let connected = USBDevicePresence.connectedLocations() else { return }
        let remaining = devices.filter {
            connected.contains(USBDeviceLocation(vendorID: $0.vendorID,
                                                 productID: $0.productID,
                                                 deviceNumber: $0.deviceNumber))
        }
        guard remaining != devices else { return }
        devices = remaining
        onDevicesChanged?(remaining)
    }

}
