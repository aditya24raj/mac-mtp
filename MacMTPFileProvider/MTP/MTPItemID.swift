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

    // Parsed over substrings and UTF-8 rather than over `Character`s and fresh
    // `String`s. This is the snapshot decoder's inner loop — two identifiers for
    // every item, before the extension can answer anything — and grapheme
    // breaking a path that is ASCII in practice was most of its cost.
    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let body = parts[1]

        switch parts[0] {
        case "storage":
            guard let storageID = Self.storageID(from: body) else { return nil }
            self.storageID = storageID
            components = []
        case "path":
            let segments = body.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count >= 2,
                  let storageID = Self.storageID(from: segments[0])
            else {
                return nil
            }
            var decoded: [String] = []
            decoded.reserveCapacity(segments.count - 1)
            for segment in segments.dropFirst() {
                guard let component = Self.decode(segment), !component.isEmpty else {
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

    /// Reads the eight-hex-digit storage prefix, rejecting anything else.
    ///
    /// `Character.isHexDigit` also accepts forms like fullwidth digits that the
    /// integer parser behind it then refuses, so restricting this to ASCII
    /// rejects exactly what the pair already rejected together.
    private static func storageID(from text: Substring) -> UInt32? {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= 8 else { return nil }
        var value: UInt32 = 0
        for byte in bytes {
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                digit = UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                digit = UInt32(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"):
                digit = UInt32(byte - UInt8(ascii: "A")) + 10
            default:
                return nil
            }
            value = value << 4 | digit
        }
        return value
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

    /// Whether this item sits anywhere below `ancestor`.
    func isDescendant(of ancestor: MTPItemID) -> Bool {
        guard storageID == ancestor.storageID,
              components.count > ancestor.components.count
        else {
            return false
        }
        return components.starts(with: ancestor.components)
    }

    /// This identifier with `oldAncestor` replaced by `newAncestor`, for
    /// rewriting the paths below a folder that was renamed or moved. Returns
    /// `nil` when this item is not below `oldAncestor`.
    func reparented(from oldAncestor: MTPItemID, to newAncestor: MTPItemID) -> MTPItemID? {
        guard isDescendant(of: oldAncestor) else { return nil }
        return MTPItemID(
            storageID: newAncestor.storageID,
            components: newAncestor.components + components.dropFirst(oldAncestor.components.count)
        )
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
    //
    // Both directions scan for an escape before doing any work, because almost
    // no filename has one and these are hotter than they look: every item in
    // the durable snapshot carries two identifiers, and decoding that snapshot
    // is the first thing the extension does when macOS builds it for a folder
    // someone just opened. Rebuilding each component character by character
    // made that cost proportional to the length of every path rather than to
    // the number of items.
    //
    // What that is worth is bounded by JSONDecoder, which dominates this path.
    // Measured in a standalone release harness over a 20,000-item snapshot of
    // camera-folder paths: parsing the 40,000 identifiers alone went from 54 ms
    // to 29 ms, while decoding and indexing the whole snapshot went from 160 ms
    // to 127 ms. The same comparison in a debug build, which is how the test
    // target runs it, is 267 ms against 256 ms — so do not expect this to show
    // up in an XCTest measure block.
    private static func encode(_ component: String) -> String {
        guard component.utf8.contains(where: {
            $0 == UInt8(ascii: "%") || $0 == UInt8(ascii: "/")
        }) else {
            return component
        }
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

    private static func decode(_ component: Substring) -> String? {
        guard component.utf8.contains(UInt8(ascii: "%")) else { return String(component) }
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
