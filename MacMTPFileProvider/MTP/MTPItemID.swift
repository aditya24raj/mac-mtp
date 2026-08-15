import Foundation

/// Stable, path-independent identity for an MTP storage or object.
struct MTPItemID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    enum Kind: String, Codable, Sendable {
        case storage
        case object
    }

    let kind: Kind
    let numericID: UInt32

    init(storageID: UInt32) {
        kind = .storage
        numericID = storageID
    }

    init(objectID: UInt32) {
        kind = .object
        numericID = objectID
    }

    init?(rawValue: String) {
        let components = rawValue.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 2,
              let kind = Kind(rawValue: String(components[0])),
              !components[1].isEmpty,
              components[1].count <= 8,
              components[1].allSatisfy(\.isHexDigit),
              let numericID = UInt32(components[1], radix: 16)
        else {
            return nil
        }

        self.kind = kind
        self.numericID = numericID
    }

    init?(fileProviderIdentifier: String) {
        guard let parsed = Self(rawValue: fileProviderIdentifier),
              parsed.rawValue == fileProviderIdentifier
        else {
            return nil
        }
        self = parsed
    }

    var rawValue: String {
        "\(kind.rawValue):\(String(format: "%08x", numericID))"
    }

    var fileProviderIdentifier: String {
        rawValue
    }

    var storageID: UInt32? {
        kind == .storage ? numericID : nil
    }

    var objectID: UInt32? {
        kind == .object ? numericID : nil
    }

    var description: String {
        rawValue
    }
}
