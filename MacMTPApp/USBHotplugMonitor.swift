import CLibMTP
import Foundation

struct USBDeviceLocation: Hashable, Sendable {
    let vendorID: UInt16
    let productID: UInt16
    let deviceNumber: UInt8
}

enum USBDevicePresence {
    /// Enumerates USB identity only; it never opens an MTP session or claims an
    /// interface, so this remains safe while FSKit owns the phone.
    static func connectedLocations() -> Set<USBDeviceLocation>? {
        var context: OpaquePointer?
        guard libusb_init(&context) == 0, let context else { return nil }
        defer { libusb_exit(context) }

        var devices: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &devices)
        guard count >= 0, let devices else { return nil }
        defer { libusb_free_device_list(devices, 1) }

        var result: Set<USBDeviceLocation> = []
        for index in 0..<Int(count) {
            guard let device = devices[index] else { continue }
            var descriptor = libusb_device_descriptor()
            guard libusb_get_device_descriptor(device, &descriptor) == 0 else { continue }
            result.insert(
                USBDeviceLocation(
                    vendorID: descriptor.idVendor,
                    productID: descriptor.idProduct,
                    deviceNumber: libusb_get_device_address(device)
                )
            )
        }
        return result
    }
}

enum USBHotplugEvent: Sendable {
    case deviceArrived(USBDeviceLocation?)
    case deviceLeft(USBDeviceLocation?)
}

private let hotplugLogger = AppLog.usb

/// Boxes the stream continuation so it can travel through libusb's
/// `void *user_data` and be resurrected inside the C callback, which is a plain
/// function pointer and can capture nothing.
private final class HotplugCallbackBox: Sendable {
    let events: AsyncStream<USBHotplugEvent>.Continuation

    init(events: AsyncStream<USBHotplugEvent>.Continuation) {
        self.events = events
    }
}

/// Runs on libusb's event thread, so it does the least possible work: hand the
/// event to the stream, and stay armed by returning 0.
private func macmtpHotplugCallback(
    context: OpaquePointer?,
    device: OpaquePointer?,
    event: libusb_hotplug_event,
    userData: UnsafeMutableRawPointer?
) -> Int32 {
    guard let userData else { return 0 }
    let box = Unmanaged<HotplugCallbackBox>.fromOpaque(userData).takeUnretainedValue()
    let location: USBDeviceLocation?
    if let device {
        var descriptor = libusb_device_descriptor()
        if libusb_get_device_descriptor(device, &descriptor) == 0 {
            location = USBDeviceLocation(
                vendorID: descriptor.idVendor,
                productID: descriptor.idProduct,
                deviceNumber: libusb_get_device_address(device)
            )
        } else {
            location = nil
        }
    } else {
        location = nil
    }
    box.events.yield(
        event == LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED
            ? .deviceArrived(location)
            : .deviceLeft(location)
    )
    return 0
}

/// Reports USB attach and detach the moment libusb sees them, so discovery no
/// longer has to rediscover an unchanged device list on a timer.
///
/// libusb dispatches hotplug callbacks only from inside `libusb_handle_events`,
/// so this parks a dedicated thread in that call for as long as it runs.
///
/// It uses a private libusb context rather than the default one: the scan path
/// pairs `libusb_init(nil)`/`libusb_exit(nil)` around each presence check, and
/// an event thread must not sit on a session whose lifetime it does not own.
@MainActor
final class USBHotplugMonitor {
    /// The event thread needs the raw libusb handles, which carry no Sendable
    /// conformance of their own. They are read only on that thread, and the
    /// thread is joined before either one is torn down.
    private struct EventLoopHandles: @unchecked Sendable {
        let context: OpaquePointer
        let stopRequested: UnsafeMutablePointer<Int32>
    }

    /// How long `stop()` waits for the event thread to leave
    /// `libusb_handle_events_completed`. The interrupt normally wakes it inside
    /// a millisecond; this bound exists only so a wedged thread degrades into a
    /// leak instead of hanging app quit on the main thread.
    private static let eventThreadStopTimeout = DispatchTimeInterval.milliseconds(500)

    private var context: OpaquePointer?
    private var callbackHandle: libusb_hotplug_callback_handle = 0
    private var callbackBox: Unmanaged<HotplugCallbackBox>?
    private var stopRequested: UnsafeMutablePointer<Int32>?
    private var eventThreadFinished: DispatchSemaphore?

    var isRunning: Bool { context != nil }

    /// Starts delivering hotplug events, or returns `nil` when this system
    /// cannot provide them. `nil` is not an error — callers are expected to
    /// keep a timed scan as their fallback.
    func start() -> AsyncStream<USBHotplugEvent>? {
        guard context == nil else { return nil }

        var context: OpaquePointer?
        let initResult = libusb_init(&context)
        guard initResult == 0, let context else {
            hotplugLogger.error(
                "libusb_init failed for hotplug (\(initResult, privacy: .public))"
            )
            return nil
        }

        guard libusb_has_capability(LIBUSB_CAP_HAS_HOTPLUG.rawValue) != 0 else {
            hotplugLogger.notice("libusb reports no hotplug support; falling back to polling")
            libusb_exit(context)
            return nil
        }

        let (stream, continuation) = AsyncStream<USBHotplugEvent>.makeStream(
            // Only the fact that something changed matters, never how many
            // times, so the burst of interface-level events a phone produces
            // collapses into one pending wake instead of one scan each.
            bufferingPolicy: .bufferingNewest(1)
        )
        let box = Unmanaged.passRetained(HotplugCallbackBox(events: continuation))

        var callbackHandle: libusb_hotplug_callback_handle = 0
        let registerResult = libusb_hotplug_register_callback(
            context,
            Int32(
                LIBUSB_HOTPLUG_EVENT_DEVICE_ARRIVED.rawValue
                    | LIBUSB_HOTPLUG_EVENT_DEVICE_LEFT.rawValue
            ),
            // Deliberately not LIBUSB_HOTPLUG_ENUMERATE: the caller scans once
            // by itself at startup, so enumerating here would only queue a
            // duplicate wake for every device already attached.
            0,
            LIBUSB_HOTPLUG_MATCH_ANY,
            LIBUSB_HOTPLUG_MATCH_ANY,
            LIBUSB_HOTPLUG_MATCH_ANY,
            macmtpHotplugCallback,
            box.toOpaque(),
            &callbackHandle
        )
        guard registerResult == 0 else {
            hotplugLogger.error(
                "libusb_hotplug_register_callback failed (\(registerResult, privacy: .public))"
            )
            continuation.finish()
            box.release()
            libusb_exit(context)
            return nil
        }

        let stopRequested = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        stopRequested.initialize(to: 0)
        let finished = DispatchSemaphore(value: 0)
        let handles = EventLoopHandles(context: context, stopRequested: stopRequested)

        let thread = Thread {
            while handles.stopRequested.pointee == 0 {
                let result = libusb_handle_events_completed(
                    handles.context,
                    handles.stopRequested
                )
                // The wake `stop()` sends reports as interrupted; any other
                // failure means the loop cannot make progress, and retrying it
                // would spin a core forever. Ending the stream tells the caller
                // its fallback poll has to take over again.
                if result != 0, result != LIBUSB_ERROR_INTERRUPTED.rawValue {
                    hotplugLogger.error(
                        "libusb event loop stopped (\(result, privacy: .public))"
                    )
                    continuation.finish()
                    break
                }
            }
            finished.signal()
        }
        thread.name = "dev.mac-mtp.usb-hotplug"
        thread.start()

        self.context = context
        self.callbackHandle = callbackHandle
        self.callbackBox = box
        self.stopRequested = stopRequested
        eventThreadFinished = finished

        hotplugLogger.info("USB hotplug callbacks armed")
        return stream
    }

    func stop() {
        guard let context, let stopRequested, let eventThreadFinished else { return }

        libusb_hotplug_deregister_callback(context, callbackHandle)
        // Raise the flag before the wake, so the thread cannot re-enter
        // `libusb_handle_events_completed` and park again after being nudged.
        stopRequested.pointee = 1
        libusb_interrupt_event_handler(context)
        let threadStopped = eventThreadFinished.wait(
            timeout: .now() + Self.eventThreadStopTimeout
        ) == .success

        // Safe either way: ending a stream is thread-safe, and a `yield` from a
        // callback that is still in flight becomes a no-op rather than a crash.
        // Take it unretained so the box outlives this call if the thread did.
        callbackBox?.takeUnretainedValue().events.finish()

        if threadStopped {
            callbackBox?.release()
            stopRequested.deinitialize(count: 1)
            stopRequested.deallocate()
            libusb_exit(context)
        } else {
            // The thread is still inside libusb and still reads the context,
            // the stop flag, and the callback box. Freeing them here would
            // trade a hung quit for a use-after-free crash, so leak all three
            // deliberately and let process exit reclaim them. The orphaned
            // thread cannot reach this object: its libusb context is private to
            // the run that created it, so a later `start()` gets a fresh one.
            hotplugLogger.error("libusb event thread did not stop; leaking its context")
        }

        callbackBox = nil
        self.context = nil
        self.stopRequested = nil
        self.eventThreadFinished = nil
        callbackHandle = 0

        hotplugLogger.info("USB hotplug callbacks disarmed")
    }
}
