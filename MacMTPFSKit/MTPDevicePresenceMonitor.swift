import CLibMTP
import Foundation

/// Watches only physical USB presence while the extension owns MTP.
///
/// A generic FSKit URL is not itself a detachable resource, so FSKit cannot
/// infer that its backing cable disappeared. This small, private libusb poll
/// gives the volume that missing termination signal without opening another
/// MTP session or claiming an interface.
final class MTPDevicePresenceMonitor: MTPDevicePresenceMonitoring, @unchecked Sendable {
    private let descriptor: MTPDeviceDescriptor
    private let onDisconnect: @Sendable () -> Void
    private let queue = DispatchQueue(label: "dev.mac-mtp.fskit.usb-presence")
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var didReportDisconnect = false

    init(descriptor: MTPDeviceDescriptor, onDisconnect: @escaping @Sendable () -> Void) {
        self.descriptor = descriptor
        self.onDisconnect = onDisconnect
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.poll() }
        let shouldStart = lock.withLock {
            guard self.timer == nil else { return false }
            self.timer = timer
            return true
        }
        if shouldStart { timer.resume() }
    }

    func stop() {
        let timer = lock.withLock {
            let timer = self.timer
            self.timer = nil
            return timer
        }
        timer?.cancel()
    }

    private func poll() {
        guard !isPresent() else { return }
        let shouldReport = lock.withLock {
            guard !didReportDisconnect else { return false }
            didReportDisconnect = true
            timer?.cancel()
            timer = nil
            return true
        }
        if shouldReport { onDisconnect() }
    }

    private func isPresent() -> Bool {
        var context: OpaquePointer?
        guard libusb_init(&context) == 0, let context else { return true }
        defer { libusb_exit(context) }

        var devices: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &devices)
        guard count >= 0, let devices else { return true }
        defer { libusb_free_device_list(devices, 1) }

        for index in 0..<Int(count) {
            guard let device = devices[index] else { continue }
            var usb = libusb_device_descriptor()
            guard libusb_get_device_descriptor(device, &usb) == 0 else { continue }
            if usb.idVendor == descriptor.vendorID,
               usb.idProduct == descriptor.productID,
               libusb_get_device_address(device) == descriptor.deviceNumber {
                return true
            }
        }
        return false
    }
}
