import Foundation

struct MTPStorageDescriptor: Codable, Hashable, Sendable {
    let id: UInt32
    let name: String
    let volumeIdentifier: String?
    let capacityBytes: UInt64
    let freeBytes: UInt64
}

struct MTPDeviceDescriptor: Codable, Hashable, Identifiable, Sendable {
    static let domainIdentifierPrefix = "dev.mac-mtp.device.mtp-"
    static let domainUserInfoKey = "dev.mac-mtp.device-descriptor"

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

    var id: String { stableID }

    var domainIdentifierRawValue: String {
        Self.domainIdentifierPrefix + stableID.removingPrefix("mtp-")
    }

    static func matches(domainIdentifierRawValue: String) -> Bool {
        domainIdentifierRawValue.hasPrefix(domainIdentifierPrefix)
    }

    /// The `stableID` a domain identifier was built from, or `nil` if the
    /// identifier does not belong to this provider.
    ///
    /// The inverse of `domainIdentifierRawValue`, and it is only an inverse
    /// because `makeStableID` always returns an `mtp-` prefixed string: the
    /// forward direction strips that prefix and the domain prefix puts it back.
    /// Needed when a device has already been dropped from the registry — an
    /// unplug saves the shortened device list before the domains are
    /// reconciled — so the domain identifier is all that is left to name the
    /// files that device owns.
    static func stableID(forDomainIdentifierRawValue rawValue: String) -> String? {
        guard matches(domainIdentifierRawValue: rawValue) else { return nil }
        return "mtp-" + rawValue.removingPrefix(domainIdentifierPrefix)
    }

    var displayName: String {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty { return trimmedModel }

        let trimmedManufacturer = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedManufacturer.isEmpty ? "MTP device" : trimmedManufacturer
    }

    /// File Provider persists this value with the domain and gives the same
    /// domain to the extension at launch. That makes the system the bootstrap
    /// channel instead of cross-process shared-file state.
    var domainUserInfo: [AnyHashable: Any] {
        get throws {
            [Self.domainUserInfoKey: try JSONEncoder().encode(self)]
        }
    }

    static func fromDomainUserInfo(_ userInfo: [AnyHashable: Any]?) throws -> Self? {
        guard let data = userInfo?[domainUserInfoKey] as? Data else { return nil }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func makeStableID(
        serialNumber: String?,
        vendorID: UInt16,
        productID: UInt16,
        busLocation: UInt32
    ) -> String {
        let normalizedSerial = serialNumber?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let identity: String
        if let normalizedSerial, !normalizedSerial.isEmpty {
            identity = "serial:\(normalizedSerial)"
        } else {
            identity = String(
                format: "usb:%04x:%04x:%08x",
                vendorID,
                productID,
                busLocation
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

private extension String {
    func removingPrefix(_ prefix: String) -> String {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self
    }
}
