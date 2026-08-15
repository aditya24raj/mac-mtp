import Foundation

/// Durable identity for an MTP storage or object.
///
/// Identity is the storage plus the object's path, not its MTP object handle.
/// Handles were the obvious choice — MTP is object-oriented and the spec treats
/// handles as the identity — but this responder renumbers them. Observed on a
/// Pixel 6a within one connection: `DCIM/Camera` moved from handle 27 to 4804,
/// and handle 27 was reassigned to a different folder. A cached handle can
/// therefore resolve to the wrong object, not merely a missing one.
///
/// File Provider also requires item identifiers to stay stable across extension
/// relaunches, which handle-derived identifiers cannot promise. Handles remain
/// in use, but only as a per-session cache resolved by walking down from the
/// storage root; see `MTPHandleResolver`.
struct MTPItemID: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    enum Kind: String, Codable, Sendable {
        case storage
        case object
    }

    /// The storage this item lives on.
    let storageID: UInt32
    /// Path components below the storage root. Empty identifies the root.
    let components: [String]

    init(storageID: UInt32) {
        self.storageID = storageID
        components = []
    }

    init(storageID: UInt32, components: [String]) {
        self.storageID = storageID
        self.components = components
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let kindText = String(parts[0])
        let body = String(parts[1])

        switch kindText {
        case "storage":
            guard !body.isEmpty, body.count <= 8, body.allSatisfy(\.isHexDigit),
                  let storageID = UInt32(body, radix: 16)
            else {
                return nil
            }
            self.storageID = storageID
            components = []
        case "path":
            let segments = body.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count >= 2 else { return nil }
            let storageText = String(segments[0])
            guard !storageText.isEmpty, storageText.count <= 8,
                  storageText.allSatisfy(\.isHexDigit),
                  let storageID = UInt32(storageText, radix: 16)
            else {
                return nil
            }
            var decoded: [String] = []
            for segment in segments.dropFirst() {
                guard let component = Self.decode(String(segment)), !component.isEmpty else {
                    return nil
                }
                decoded.append(component)
            }
            self.storageID = storageID
            components = decoded
        default:
            return nil
        }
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
        let storageText = String(format: "%08x", storageID)
        guard !components.isEmpty else { return "storage:\(storageText)" }
        return "path:" + ([storageText] + components.map(Self.encode)).joined(separator: "/")
    }

    var fileProviderIdentifier: String {
        rawValue
    }

    var kind: Kind {
        components.isEmpty ? .storage : .object
    }

    /// The containing item, or `nil` for a storage root.
    var parent: MTPItemID? {
        guard !components.isEmpty else { return nil }
        return MTPItemID(storageID: storageID, components: components.dropLast())
    }

    func appending(_ component: String) -> MTPItemID {
        MTPItemID(storageID: storageID, components: components + [component])
    }

    var name: String? {
        components.last
    }

    var description: String {
        rawValue
    }

    // A filename cannot contain "/", but it can contain "%", so the escape
    // character itself has to be escaped for the encoding to round-trip.
    private static func encode(_ component: String) -> String {
        var encoded = ""
        for character in component.unicodeScalars {
            switch character {
            case "%": encoded += "%25"
            case "/": encoded += "%2F"
            default: encoded.unicodeScalars.append(character)
            }
        }
        return encoded
    }

    private static func decode(_ component: String) -> String? {
        var decoded = ""
        var index = component.startIndex
        while index < component.endIndex {
            guard component[index] == "%" else {
                decoded.append(component[index])
                index = component.index(after: index)
                continue
            }
            guard let end = component.index(index, offsetBy: 3, limitedBy: component.endIndex),
                  let value = UInt8(component[component.index(after: index)..<end], radix: 16),
                  let scalar = Unicode.Scalar(UInt32(value))
            else {
                return nil
            }
            decoded.unicodeScalars.append(scalar)
            index = end
        }
        return decoded
    }
}
