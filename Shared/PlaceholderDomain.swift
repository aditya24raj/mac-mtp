import Foundation

/// A permanently hidden domain that exists only to be counted.
///
/// Finder labels a provider's Location with the containing app's name alone
/// while that provider owns a single domain, and only composes
/// `Mac MTP - Pixel 6a` once it owns two or more. The phone's name is the useful
/// half of that label, so one hidden domain is kept registered to hold the count
/// above one. It never appears in the sidebar and serves an empty root.
/// See Docs/Measurements.md#finder-location-name.
enum PlaceholderDomain {
    /// Deliberately outside `MTPDeviceDescriptor`'s identifier prefix, which
    /// is what keeps every domain removal path from treating this as a device
    /// that went away.
    static let identifierRawValue = "dev.mac-mtp.placeholder"

    static let displayName = "Placeholder"

    static func matches(domainIdentifierRawValue: String) -> Bool {
        domainIdentifierRawValue == identifierRawValue
    }
}
