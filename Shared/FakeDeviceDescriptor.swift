import Foundation

/// Device metadata shared by the containing app and File Provider extension.
/// A real USB discovery layer will eventually produce the same shape.
struct FakeDeviceDescriptor: Hashable, Identifiable, Sendable {
    static let domainIdentifierPrefix = "dev.mac-mtp.device."

    static let pixel = FakeDeviceDescriptor(
        stableID: "fake-pixel-001",
        displayName: "Pixel",
        fixtureSeed: 0
    )

    static let samsung = FakeDeviceDescriptor(
        stableID: "fake-samsung-001",
        displayName: "Samsung Galaxy S24",
        fixtureSeed: 2
    )

    static let fixtures = [pixel, samsung]

    let stableID: String
    let displayName: String
    let fixtureSeed: Int

    var id: String {
        stableID
    }

    var domainIdentifierRawValue: String {
        Self.domainIdentifierPrefix + stableID
    }

    static func matching(domainIdentifierRawValue: String) -> FakeDeviceDescriptor? {
        fixtures.first { $0.domainIdentifierRawValue == domainIdentifierRawValue }
    }
}
