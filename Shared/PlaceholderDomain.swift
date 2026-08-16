import Foundation

/// A permanently hidden domain that exists only to be counted.
///
/// Finder labels a provider's Location with the containing app's name alone
/// while that provider owns a single domain, and only composes
/// `Mac MTP - Pixel 6a` once it owns two or more. The phone's name is the
/// useful half of that label, so one hidden domain is kept registered to hold
/// the count above one. It never appears in the sidebar and serves an empty
/// root.
///
/// Measured on macOS 15: with one visible domain Finder shows `Mac MTP`, and
/// adding this domain changes the same entry to `Mac MTP - Pixel`. The rule is
/// not documented, so if a future macOS stops honouring it the Location falls
/// back to the app's name rather than breaking.
enum PlaceholderDomain {
    /// Deliberately outside `FakeDeviceDescriptor` and `MTPDeviceDescriptor`'s
    /// identifier prefixes, which is what keeps every existing domain removal
    /// path from treating this as a device that went away.
    static let identifierRawValue = "dev.mac-mtp.placeholder"

    static let displayName = "Placeholder"

    static func matches(domainIdentifierRawValue: String) -> Bool {
        domainIdentifierRawValue == identifierRawValue
    }
}
