import CLibMTP
import Darwin
import Dispatch
import Foundation

/// The one place USB is touched.
///
/// A device has one MTP session and libmtp's handle is not thread-safe, so
/// every operation in this process runs on one shared serial queue, including
/// connection and handle invalidation for every device.
///
/// The libmtp handle is opened once per device and deliberately never released:
/// releasing and reopening inside one process yields a handle that accepts
/// commands and fails every request. A failed operation therefore never closes
/// it. See Docs/Measurements.md#libmtp-handle.
final class MTPDeviceSession: @unchecked Sendable {
    private static let usbQueue = MTPWorkQueue(label: "dev.mac-mtp.usb")
    private static let initializeLibMTP: Void = LIBMTP_Init()
    /// Only ever read or written from inside a scheduled operation, which is
    /// what serializes it.
    private nonisolated(unsafe) static var handlesByDeviceID:
        [String: UnsafeMutablePointer<LIBMTP_mtpdevice_t>] = [:]

    private nonisolated(unsafe) static var connectedDevicesByID: [String: MTPDeviceDescriptor] = [:]

    private let device: MTPDeviceDescriptor
    private let stateLock = NSLock()
    private var isInvalidated = false

    init(device: MTPDeviceDescriptor) {
        _ = Self.initializeLibMTP
        self.device = device
    }

    /// Stops this volume's queued work without disturbing the process-wide
    /// libmtp handle, which a later mount may safely reuse.
    func invalidate(discardingHandle: Bool = false) {
        stateLock.withLock { isInvalidated = true }
        guard discardingHandle else { return }
        let stableID = device.stableID
        Self.usbQueue.async(.folder) {
            // The device is physically gone. Do not release through libmtp —
            // that can block on the dead transport — but never give a future
            // mount this session-local pointer for a newly attached device.
            Self.handlesByDeviceID.removeValue(forKey: stableID)
            Self.connectedDevicesByID.removeValue(forKey: stableID)
        }
    }

    /// Opens the device named by an FSKit generic-resource selector and keeps
    /// that handle for the lifetime of the extension process. `nil` selects
    /// the first ready MTP device and is intended for development mounts.
    static func connect(selector: String?) async throws -> MTPDeviceDescriptor {
        _ = initializeLibMTP
        return try await withCheckedThrowingContinuation { continuation in
            usbQueue.async(.folder) {
                continuation.resume(with: Result {
                    try connectSynchronously(selector: selector)
                })
            }
        }
    }

    /// Runs on `usbQueue` and therefore owns all libmtp access in this
    /// process, just like `handle(for:)`.
    private static func connectSynchronously(selector: String?) throws -> MTPDeviceDescriptor {
        var rawDevices: UnsafeMutablePointer<LIBMTP_raw_device_t>?
        var count: Int32 = 0
        let result = LIBMTP_Detect_Raw_Devices(&rawDevices, &count)
        guard result == LIBMTP_ERROR_NONE, let rawDevices, count > 0 else {
            throw MTPBackendError.deviceUnavailable("No MTP device is connected.")
        }
        defer { LIBMTP_FreeMemory(rawDevices) }

        for index in 0..<Int(count) {
            let rawDevice = rawDevices.advanced(by: index)
            let raw = rawDevice.pointee
            // Never reopen another mounted phone merely to read its serial.
            // Retained handles also let a remount reuse the original session.
            if let connected = connectedDevicesByID.values.first(where: {
                $0.vendorID == raw.device_entry.vendor_id
                    && $0.productID == raw.device_entry.product_id
                    && $0.busLocation == raw.bus_location
                    && $0.deviceNumber == raw.devnum
            }), handlesByDeviceID[connected.stableID] != nil {
                if selector == nil || selector == "default" || selector == connected.stableID {
                    return connected
                }
                continue
            }
            guard let handle = LIBMTP_Open_Raw_Device_Uncached(rawDevice) else { continue }

            let serialNumber = takeOwnedString(LIBMTP_Get_Serialnumber(handle))
            let stableID = MTPDeviceDescriptor.makeStableID(
                serialNumber: serialNumber,
                vendorID: raw.device_entry.vendor_id,
                productID: raw.device_entry.product_id,
                busLocation: raw.bus_location,
                deviceNumber: raw.devnum
            )
            guard selector == nil || selector == "default" || selector == stableID else {
                LIBMTP_Release_Device(handle)
                continue
            }

            guard LIBMTP_Get_Storage(handle, LIBMTP_STORAGE_SORTBY_NOTSORTED) == 0 else {
                LIBMTP_Release_Device(handle)
                continue
            }
            let storages = storageDescriptors(from: handle.pointee.storage)
            guard !storages.isEmpty else {
                LIBMTP_Release_Device(handle)
                continue
            }

            let manufacturer = takeOwnedString(LIBMTP_Get_Manufacturername(handle))
                ?? copyString(raw.device_entry.vendor)
                ?? ""
            let model = takeOwnedString(LIBMTP_Get_Modelname(handle))
                ?? copyString(raw.device_entry.product)
                ?? "MTP device"
            let friendlyName = takeOwnedString(LIBMTP_Get_Friendlyname(handle))
            LIBMTP_Clear_Errorstack(handle)
            let descriptor = MTPDeviceDescriptor(
                stableID: stableID,
                manufacturer: manufacturer,
                model: model,
                serialNumber: serialNumber,
                vendorID: raw.device_entry.vendor_id,
                productID: raw.device_entry.product_id,
                busLocation: raw.bus_location,
                deviceNumber: raw.devnum,
                storages: storages,
                availability: .ready,
                statusDetail: nil,
                friendlyName: friendlyName
            )
            handlesByDeviceID[stableID] = handle
            connectedDevicesByID[stableID] = descriptor
            warmStorageRoots(handle, storages: storages)
            return descriptor
        }

        throw MTPBackendError.deviceUnavailable(
            selector.map { "No ready MTP device matches \($0)." }
                ?? "No connected MTP device is ready. Unlock it and select File Transfer."
        )
    }

    private static func warmStorageRoots(
        _ handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        storages: [MTPStorageDescriptor]
    ) {
        for storage in storages {
            var children: UnsafeMutablePointer<UInt32>?
            let count = LIBMTP_Get_Children(handle, storage.id, UInt32.max, &children)
            if count > 0, let children { free(children) }
            LIBMTP_Clear_Errorstack(handle)
        }
    }

    private static func storageDescriptors(
        from first: UnsafeMutablePointer<LIBMTP_devicestorage_t>?
    ) -> [MTPStorageDescriptor] {
        var result: [MTPStorageDescriptor] = []
        var current = first
        while let storage = current {
            let value = storage.pointee
            let name = copyString(value.StorageDescription).flatMap { $0.isEmpty ? nil : $0 }
                ?? "Storage"
            result.append(
                MTPStorageDescriptor(
                    id: value.id,
                    name: name,
                    volumeIdentifier: copyString(value.VolumeIdentifier),
                    capacityBytes: value.MaxCapacity,
                    freeBytes: value.FreeSpaceInBytes
                )
            )
            current = value.next
        }
        return result
    }

    private static func copyString(_ pointer: UnsafePointer<CChar>?) -> String? {
        pointer.map { String(cString: $0) }
    }

    /// Runs `operation` on the USB queue with this device's handle.
    ///
    /// A cancelled request must not still claim its turn when the queue reaches
    /// it: one slow transfer can leave interactive work waiting for a long time,
    /// and by then the caller may be gone.
    func perform<Output: Sendable>(
        in lane: MTPWorkQueue.Lane = .folder,
        _ operation: @escaping @Sendable (UnsafeMutablePointer<LIBMTP_mtpdevice_t>) throws -> Output
    ) async throws -> Output {
        guard stateLock.withLock({ !isInvalidated }) else {
            throw CancellationError()
        }
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.usbQueue.async(lane) { [device] in
                    guard !cancellation.isSet,
                          self.stateLock.withLock({ !self.isInvalidated }) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let output = try operation(Self.handle(for: device))
                        guard self.stateLock.withLock({ !self.isInvalidated }) else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        continuation.resume(returning: output)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.set()
        }
    }

    /// Must be called from inside a scheduled operation.
    private static func handle(
        for device: MTPDeviceDescriptor
    ) throws -> UnsafeMutablePointer<LIBMTP_mtpdevice_t> {
        if let existing = handlesByDeviceID[device.stableID] {
            return existing
        }
        let handle = try openDevice(matching: device)
        handlesByDeviceID[device.stableID] = handle
        // Some Android responders reject a nested GetObjectHandles request as
        // the first operation of a fresh uncached session.
        for storage in device.storages {
            var children: UnsafeMutablePointer<UInt32>?
            let count = LIBMTP_Get_Children(handle, storage.id, UInt32.max, &children)
            if count > 0, let children {
                free(children)
            }
            LIBMTP_Clear_Errorstack(handle)
        }
        return handle
    }

    private static func openDevice(
        matching expected: MTPDeviceDescriptor
    ) throws -> UnsafeMutablePointer<LIBMTP_mtpdevice_t> {
        var rawDevices: UnsafeMutablePointer<LIBMTP_raw_device_t>?
        var count: Int32 = 0
        let detectionResult = LIBMTP_Detect_Raw_Devices(&rawDevices, &count)
        guard detectionResult == LIBMTP_ERROR_NONE, let rawDevices, count > 0 else {
            throw MTPBackendError.deviceUnavailable("No matching MTP device is connected.")
        }
        defer { LIBMTP_FreeMemory(rawDevices) }

        let candidates = (0..<Int(count))
            .map { rawDevices.advanced(by: $0) }
            .filter {
                $0.pointee.device_entry.vendor_id == expected.vendorID
                    && $0.pointee.device_entry.product_id == expected.productID
                    && (normalized(expected.serialNumber) != nil
                        || ($0.pointee.bus_location == expected.busLocation
                            && $0.pointee.devnum == expected.deviceNumber))
            }
            .sorted {
                ($0.pointee.bus_location == expected.busLocation ? 0 : 1)
                    < ($1.pointee.bus_location == expected.busLocation ? 0 : 1)
            }

        for rawDevice in candidates {
            guard let handle = LIBMTP_Open_Raw_Device_Uncached(rawDevice) else { continue }

            if let expectedSerial = normalized(expected.serialNumber) {
                let actualSerial = takeOwnedString(LIBMTP_Get_Serialnumber(handle))
                    .flatMap(normalized)
                guard actualSerial == expectedSerial else {
                    LIBMTP_Release_Device(handle)
                    continue
                }
            }
            return handle
        }

        throw MTPBackendError.deviceUnavailable(
            "The device may be locked or another application may own its MTP session."
        )
    }

    /// Drains libmtp's error stack into one message, or `nil` when it is empty.
    static func errorDetail(
        from device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> String? {
        var messages: [String] = []
        var current = LIBMTP_Get_Errorstack(device)
        while let error = current {
            if let text = error.pointee.error_text {
                messages.append(String(cString: text))
            }
            current = error.pointee.next
        }
        LIBMTP_Clear_Errorstack(device)
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    private static func takeOwnedString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { LIBMTP_FreeMemory(pointer) }
        return String(cString: pointer)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}
