import CLibMTP
import Darwin
import Foundation

// Reading the phone's own change notifications off the interrupt endpoint.
// Split out of LibMTPBackend because the lifetime rules here are not the
// backend's: a reader outlives any one backend instance on purpose, and the
// comments below say why that is not optional.

/// The C callback libmtp runs when an event transfer completes.
///
/// It runs on whichever thread is inside libusb's event loop at the time. That
/// is usually this backend's pump, but a blocking bulk transfer pumps libusb
/// too, so during a download it is the scheduler thread part-way through
/// moving a file. It therefore records what arrived and returns, touching
/// neither the device nor anything that could wait on the queue it is standing
/// in.
private func libMTPEventArrived(
    _ result: Int32,
    _ event: LIBMTP_event_t,
    _ parameter: UInt32,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    Unmanaged<LibMTPEventReader>.fromOpaque(context)
        .takeUnretainedValue()
        .record(result: result, event: event, parameter: parameter)
}

/// Keeps one event reader per device for the lifetime of the process.
///
/// This exists for the same reason `MTPDeviceHandleRegistry` does, and it is
/// not optional. `LIBMTP_Read_Event_Async` takes a bare pointer and holds it
/// until the transfer completes, and libmtp offers no way to cancel one that is
/// outstanding. macOS builds more than one extension instance per process —
/// observed here, two backends for the same device inside one PID — so a reader
/// owned by a backend is a reader that can be deallocated while its transfer is
/// still armed. The next instance's pump then completes that transfer into
/// freed memory, which is a `SIGSEGV` in `objc_retain` inside the callback.
///
/// Readers are never removed. One per device for the life of the process is a
/// few bytes, and it is what makes the pointer handed to libmtp permanently
/// valid.
final class LibMTPEventReaderRegistry: @unchecked Sendable {
    static let shared = LibMTPEventReaderRegistry()

    private let lock = NSLock()
    private var readersByDeviceID: [String: LibMTPEventReader] = [:]

    private init() {}

    func reader(for deviceID: String) -> LibMTPEventReader {
        lock.withLock {
            if let existing = readersByDeviceID[deviceID] {
                return existing
            }
            let reader = LibMTPEventReader()
            readersByDeviceID[deviceID] = reader
            return reader
        }
    }
}

/// Reads the phone's own change notifications off the interrupt endpoint.
///
/// Measured on a Pixel 6a: a camera capture sends `ObjectAdded`, then
/// `ObjectInfoChanged`, then `ObjectRemoved` and `ObjectAdded` again as the
/// pending file is republished under a new handle. A phone charging over USB
/// also sends a battery-level `DevicePropChanged` every half minute or so,
/// which is dropped here rather than waking anything.
///
/// The async API is used rather than `LIBMTP_Read_Event`, which blocks until an
/// event arrives and would hold the one serialized queue open indefinitely.
/// `LIBMTP_Read_Event_Async` submits an interrupt transfer and returns, and the
/// pump below collects it. Measured with a standalone harness against the same
/// phone: `LIBMTP_Get_Children` returned in 2–4 ms with an event read in
/// flight, against 4–19 ms warm without one, so an armed read costs the queue
/// nothing.
final class LibMTPEventReader: @unchecked Sendable {
    private let events = MTPDeviceEventQueue()
    private let lock = NSLock()
    private var isArmed = false
    private var armFailures = 0
    private var lastArmResult: Int32 = 0
    private var eventsSeen = 0

    /// Enough to tell an idle phone apart from a channel that never opened.
    /// This feature fails silently by nature — no events looks exactly like no
    /// changes — so the state behind the silence has to be reportable.
    struct Health: Sendable {
        let isArmed: Bool
        let armFailures: Int
        let lastArmResult: Int32
        let eventsSeen: Int
    }

    var health: Health {
        lock.withLock {
            Health(
                isArmed: isArmed,
                armFailures: armFailures,
                lastArmResult: lastArmResult,
                eventsSeen: eventsSeen
            )
        }
    }

    /// Arms a read if none is outstanding. Must run on the USB queue.
    func arm(_ device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>) {
        guard !lock.withLock({ isArmed }) else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = LIBMTP_Read_Event_Async(device, libMTPEventArrived, context)
        guard result == 0 else {
            LIBMTP_Clear_Errorstack(device)
            lock.withLock {
                armFailures += 1
                lastArmResult = result
            }
            return
        }
        lock.withLock {
            isArmed = true
            lastArmResult = 0
        }
    }

    /// Lets libusb deliver anything that has completed.
    ///
    /// One millisecond rather than zero: a non-blocking poll depends on libusb
    /// having already processed the transfer, and the cost of being wrong about
    /// that is an event that waits for the next tick. One millisecond of a
    /// second-long cycle is not worth reasoning about.
    func pump() {
        var timeout = timeval(tv_sec: 0, tv_usec: 1000)
        var completed: Int32 = 0
        _ = LIBMTP_Handle_Events_Timeout_Completed(&timeout, &completed)
    }

    func record(result: Int32, event: LIBMTP_event_t, parameter: UInt32) {
        lock.withLock {
            isArmed = false
            eventsSeen += 1
        }
        guard result == 0, let translated = Self.translate(event, parameter: parameter) else {
            return
        }
        events.append(translated)
    }

    func drain() -> MTPDeviceEventQueue.Batch {
        events.drain()
    }

    private static func translate(
        _ event: LIBMTP_event_t,
        parameter: UInt32
    ) -> MTPDeviceEvent? {
        switch event {
        case LIBMTP_EVENT_OBJECT_ADDED:
            return .objectAdded(handle: parameter)
        case LIBMTP_EVENT_OBJECT_REMOVED:
            return .objectRemoved(handle: parameter)
        case LIBMTP_EVENT_STORE_ADDED, LIBMTP_EVENT_STORE_REMOVED:
            return .storageChanged
        default:
            // Includes LIBMTP_EVENT_NONE, which is what `ObjectInfoChanged`
            // becomes: libmtp does not translate it and drops its parameter, so
            // there is no subject to act on.
            return nil
        }
    }
}
