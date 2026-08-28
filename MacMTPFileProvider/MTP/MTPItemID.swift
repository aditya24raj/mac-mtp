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
/// storage root.
///
/// The wire form is `storage:0001000a` or `path:0001000a/DCIM/Camera/IMG.jpg`,
/// with `%` and `/` percent-escaped inside each component. It is both the File
/// Provider item identifier and how the durable snapshot stores an item.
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
        let body = parts[1]

        switch parts[0] {
        case "storage":
            guard let storageID = Self.storageID(from: body) else { return nil }
            self.init(storageID: storageID)
        case "path":
            let segments = body.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count >= 2, let storageID = Self.storageID(from: segments[0]) else {
                return nil
            }
            let components = segments.dropFirst().compactMap { Self.decode($0) }
            guard components.count == segments.count - 1,
                  !components.contains(where: { $0.isEmpty })
            else {
                return nil
            }
            self.init(storageID: storageID, components: components)
        default:
            return nil
        }
    }

    /// Parses the eight-hex-digit storage prefix. `UInt32(_:radix:)` accepts
    /// only ASCII digits, so nothing else has to be rejected by hand.
    ///
    /// Counted over UTF-8 rather than characters: this runs once per item while
    /// the durable snapshot is decoded, and grapheme-breaking a string that is
    /// eight hex digits or nothing is pure overhead.
    private static func storageID(from text: Substring) -> UInt32? {
        guard text.utf8.count == 8 else { return nil }
        return UInt32(text, radix: 16)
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

    /// Whether this item is `ancestor` itself or sits below it.
    ///
    /// The test every subtree operation wants: deleting a folder takes the
    /// folder with it, and so does moving one. Spelled out at each call site as
    /// `$0 == id || $0.isDescendant(of: id)` it is one `==` away from a cache
    /// that keeps a listing filed under a path nothing occupies any more.
    func isAtOrBelow(_ ancestor: MTPItemID) -> Bool {
        self == ancestor || isDescendant(of: ancestor)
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
    // character itself is escaped first for the encoding to round-trip.
    //
    // The bail-out is not decoration: this runs once per path component every
    // time the durable snapshot is written, and `replacingOccurrences` bridges
    // through NSString whether or not it finds anything. Scanning UTF-8 for the
    // two bytes that matter is what keeps a 20,000-item write cheap.
    private static func encode(_ component: String) -> String {
        guard component.utf8.contains(where: {
            $0 == UInt8(ascii: "%") || $0 == UInt8(ascii: "/")
        }) else {
            return component
        }
        return component
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "/", with: "%2F")
    }

    /// Reverses `encode`, or returns `nil` for a truncated or non-hex escape.
    /// Guessing at a malformed identifier would name a different object.
    private static func decode(_ component: Substring) -> String? {
        // Scanned over UTF-8 for the same reason `storageID(from:)` is, and
        // because almost no filename contains an escape at all.
        guard component.utf8.contains(UInt8(ascii: "%")) else { return String(component) }
        var decoded = ""
        var rest = component
        while let escape = rest.firstIndex(of: "%") {
            decoded += rest[..<escape]
            guard let end = rest.index(escape, offsetBy: 3, limitedBy: rest.endIndex),
                  let value = UInt8(rest[rest.index(after: escape)..<end], radix: 16),
                  let scalar = Unicode.Scalar(UInt32(value))
            else {
                return nil
            }
            decoded.unicodeScalars.append(scalar)
            rest = rest[end...]
        }
        return decoded + String(rest)
    }
}
