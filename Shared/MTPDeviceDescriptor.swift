import Foundation

struct MTPStorageDescriptor: Codable, Hashable, Sendable {
    let id: UInt32
    let name: String
    let volumeIdentifier: String?
    let capacityBytes: UInt64
    let freeBytes: UInt64
}

struct MTPDeviceDescriptor: Codable, Hashable, Identifiable, Sendable {
    enum Availability: String, Codable, Hashable, Sendable {
        case ready
        case unavailable
    }

    let stableID: String
    let manufacturer: String
    let model: String
    let serialNumber: String?
    let vendorID: UInt16
    let productID: UInt16
    let busLocation: UInt32
    let deviceNumber: UInt8
    let storages: [MTPStorageDescriptor]
    let availability: Availability
    let statusDetail: String?
    /// Optional so discovery snapshots from older versions still decode.
    var friendlyName: String? = nil

    var id: String { stableID }

    var displayName: String {
        if let name = friendlyName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty { return name }

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty { return trimmedModel }

        let trimmedManufacturer = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedManufacturer.isEmpty ? "MTP device" : trimmedManufacturer
    }

    static func makeStableID(
        serialNumber: String?,
        vendorID: UInt16,
        productID: UInt16,
        busLocation: UInt32,
        deviceNumber: UInt8
    ) -> String {
        let normalizedSerial = serialNumber?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let identity: String
        if let normalizedSerial, !normalizedSerial.isEmpty {
            identity = "serial:\(normalizedSerial)"
        } else {
            identity = String(
                format: "usb:%04x:%04x:%08x:%02x",
                vendorID,
                productID,
                busLocation,
                deviceNumber
            )
        }

        return "mtp-" + fnv1a64(identity.utf8)
    }

    private static func fnv1a64<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
