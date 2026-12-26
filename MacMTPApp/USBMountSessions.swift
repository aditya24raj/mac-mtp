import Foundation
import IOKit

/// Remembers which USB connection each volume was mounted over.
///
/// An unplugged volume shuts itself down but can stay in the kernel's mount
/// table if the unmount fails, for example while an update is replacing the
/// app. When the phone returns, the table alone makes that volume look
/// healthy. macOS gives each USB connection a new session ID, so a volume
/// mounted over an earlier one is known to be dead without touching it.
struct USBMountSessions {
    private static let defaultsKey = "USBMountSessions"

    private let defaults: UserDefaults
    private var sessions: [String: String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sessions = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }

    /// Persisted, because the app that finds a dead volume is often not the
    /// one that mounted it. A nil session forgets the volume.
    mutating func record(_ session: UInt64?, for stableID: String) {
        let value = session.map(String.init)
        guard sessions[stableID] != value else { return }
        sessions[stableID] = value
        defaults.set(sessions, forKey: Self.defaultsKey)
    }

    /// False whenever either session is unknown: the answer leads to a forced
    /// unmount, so a volume mounted some other way must be left alone.
    func isLeftover(_ stableID: String, currentSession: UInt64?) -> Bool {
        guard let currentSession, let mounted = sessions[stableID] else { return false }
        return mounted != String(currentSession)
    }

    /// The connected device's current session, or nil if it is absent or
    /// cannot be told apart from another device.
    static func currentSession(of device: MTPDeviceDescriptor) -> UInt64? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator
        ) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        var matches: [UInt64] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func number(_ key: String) -> UInt64? {
                (IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSNumber)?.uint64Value
            }
            // libusb reports the top byte of the location as the bus number.
            guard number("idVendor") == UInt64(device.vendorID),
                  number("idProduct") == UInt64(device.productID),
                  number("USB Address") == UInt64(device.deviceNumber),
                  number("locationID").map({ $0 >> 24 }) == UInt64(device.busLocation),
                  let session = number("sessionID")
            else { continue }
            matches.append(session)
        }
        return matches.count == 1 ? matches[0] : nil
    }
}
