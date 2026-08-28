import CLibMTP
import Darwin
import Dispatch
import Foundation

/// The one place USB is touched.
///
/// A device has one MTP session and libmtp's handle is not thread-safe, so
/// every operation in this process runs on one queue, one at a time. That is
/// true whatever the caller does, so the only freedom left is order, and
/// `lane` is how a caller spends it.
///
/// The libmtp handle is opened once per device and deliberately never released:
/// releasing and reopening inside one process yields a handle that accepts
/// commands and fails every request. A failed operation therefore never closes
/// it. See Docs/Measurements.md#libmtp-handle.
final class MTPDeviceSession: @unchecked Sendable {
    private static let scheduler = MTPUSBScheduler(
        queue: DispatchQueue(label: "dev.mac-mtp.usb", qos: .userInitiated)
    )
    private static let initializeLibMTP: Void = LIBMTP_Init()
    /// Only ever read or written from inside a scheduled operation, which is
    /// what serializes it.
    private nonisolated(unsafe) static var handlesByDeviceID:
        [String: UnsafeMutablePointer<LIBMTP_mtpdevice_t>] = [:]

    private let device: MTPDeviceDescriptor

    init(device: MTPDeviceDescriptor) {
        _ = Self.initializeLibMTP
        self.device = device
    }

    /// Runs `operation` on the USB queue with this device's handle.
    ///
    /// A cancelled request must not still claim its turn when the queue reaches
    /// it: one slow transfer can leave interactive work waiting for a long time,
    /// and by then the caller may be gone.
    func perform<Output: Sendable>(
        lane: MTPUSBScheduler.Lane = .interactive,
        _ operation: @escaping @Sendable (UnsafeMutablePointer<LIBMTP_mtpdevice_t>) throws -> Output
    ) async throws -> Output {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.scheduler.enqueue(lane: lane) { [device] in
                    guard !cancellation.isSet else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Swift.Result {
                        try operation(Self.handle(for: device))
                    })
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
