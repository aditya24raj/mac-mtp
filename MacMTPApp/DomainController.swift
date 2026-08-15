import Combine
import FileProvider
import Foundation
import OSLog

@MainActor
final class DeviceDomainController: ObservableObject {
    private static let legacyPixelIdentifier = NSFileProviderDomainIdentifier("com.macmtp.pixel")

    let devices = FakeDeviceDescriptor.fixtures

    @Published private(set) var statusMessage = "Preparing fake devices…"
    @Published private(set) var registeredDeviceIDs: Set<String> = []
    @Published private(set) var isWorking = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var registeredRealDeviceIDs: Set<String> = []
    @Published private(set) var realDeviceErrorMessage: String?

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.macmtp.app",
        category: "FileProviderDomain"
    )

    private var attemptedAutomaticRegistration = false
    private var isSynchronizingRealDevices = false

    var hasRegisteredDevices: Bool {
        !registeredDeviceIDs.isEmpty
    }

    private var fixtureNames: String {
        devices.map(\.displayName).joined(separator: " and ")
    }

    func isRegistered(_ device: FakeDeviceDescriptor) -> Bool {
        registeredDeviceIDs.contains(device.stableID)
    }

    func isRegistered(_ device: MTPDeviceDescriptor) -> Bool {
        registeredRealDeviceIDs.contains(device.stableID)
    }

    func synchronizeRealDevices(_ discoveredDevices: [MTPDeviceDescriptor]) async {
        guard !isSynchronizingRealDevices else { return }
        isSynchronizingRealDevices = true
        defer { isSynchronizingRealDevices = false }

        let readyDevices = discoveredDevices.filter { $0.availability == .ready }
        do {
            let registry = try MTPDeviceRegistry.live()
            if try registry.loadDevices() != readyDevices {
                try registry.saveDevices(readyDevices)
            }

            let domains = try await NSFileProviderManager.domains()
            let expectedIdentifiers = Set(readyDevices.map(\.domainIdentifierRawValue))
            for domain in domains where MTPDeviceDescriptor.matches(
                domainIdentifierRawValue: domain.identifier.rawValue
            ) && !expectedIdentifiers.contains(domain.identifier.rawValue) {
                _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
            }

            let existingDomains = Dictionary(
                uniqueKeysWithValues: domains.map { ($0.identifier.rawValue, $0) }
            )
            for device in readyDevices {
                let existing = existingDomains[device.domainIdentifierRawValue]
                if existing == nil || existing?.displayName != device.displayName {
                    try await addDomain(for: device)
                }
            }
            try await refreshRegisteredRealDevices()
            realDeviceErrorMessage = nil
        } catch {
            realDeviceErrorMessage = error.localizedDescription
            Self.logger.error(
                "Could not synchronize real device domains: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func registerAutomatically() async {
        guard !attemptedAutomaticRegistration else { return }
        attemptedAutomaticRegistration = true
        await connectAll()
    }

    func connectAll() async {
        guard beginOperation(status: "Connecting fake devices…") else { return }
        defer { isWorking = false }

        do {
            try await removeLegacyPixelDomainIfNeeded()
            for device in devices {
                try await addDomain(for: device)
            }
            try await refreshRegisteredDevices()
            statusMessage = "\(fixtureNames) are registered."
        } catch {
            recordFailure("Could not connect all fake devices", error: error)
        }
    }

    func setConnected(_ connected: Bool, for device: FakeDeviceDescriptor) async {
        let action = connected ? "Connecting" : "Disconnecting"
        guard beginOperation(status: "\(action) \(device.displayName)…") else { return }
        defer { isWorking = false }

        do {
            if connected {
                try await addDomain(for: device)
            } else {
                try await removeDomain(for: device)
            }
            try await refreshRegisteredDevices()
            statusMessage = "\(device.displayName) is \(connected ? "connected" : "disconnected")."
        } catch {
            recordFailure("Could not \(connected ? "connect" : "disconnect") \(device.displayName)", error: error)
        }
    }

    func removeAll() async {
        guard beginOperation(status: "Removing fake devices…") else { return }
        defer { isWorking = false }

        do {
            let removedCount = try await removeManagedDomains()
            try await refreshRegisteredDevices()
            statusMessage = removedCount == 0
                ? "No fake devices are currently registered."
                : "Removed \(removedCount) fake device domain\(removedCount == 1 ? "" : "s")."
        } catch {
            recordFailure("Could not remove fake devices", error: error)
        }
    }

    func resetAll() async {
        guard beginOperation(status: "Resetting fake devices…") else { return }
        defer { isWorking = false }

        do {
            _ = try await removeManagedDomains()
            for device in devices {
                try await addDomain(for: device)
            }
            try await refreshRegisteredDevices()
            statusMessage = "Reset \(fixtureNames)."
        } catch {
            recordFailure("Could not reset fake devices", error: error)
        }
    }

    private func beginOperation(status: String) -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        errorMessage = nil
        statusMessage = status
        return true
    }

    private func addDomain(for device: FakeDeviceDescriptor) async throws {
        let domain = Self.makeDomain(for: device)
        Self.logger.info(
            "Registering \(device.displayName, privacy: .public) as \(domain.identifier.rawValue, privacy: .public)"
        )
        // Re-adding the same stable identifier updates its display name and
        // hidden state without creating a duplicate domain.
        try await NSFileProviderManager.add(domain)
    }

    private func addDomain(for device: MTPDeviceDescriptor) async throws {
        let domain = Self.makeDomain(for: device)
        Self.logger.info(
            "Registering real device \(device.displayName, privacy: .public) as \(domain.identifier.rawValue, privacy: .public)"
        )
        try await NSFileProviderManager.add(domain)
    }

    private func removeDomain(for device: FakeDeviceDescriptor) async throws {
        let domains = try await NSFileProviderManager.domains()
        for domain in domains where domain.identifier.rawValue == device.domainIdentifierRawValue {
            _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
            Self.logger.info("Removed domain for \(device.displayName, privacy: .public)")
        }
    }

    private func removeLegacyPixelDomainIfNeeded() async throws {
        let domains = try await NSFileProviderManager.domains()
        for domain in domains where domain.identifier == Self.legacyPixelIdentifier {
            _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
            Self.logger.info("Removed the legacy single-device Pixel domain")
        }
    }

    private func removeManagedDomains() async throws -> Int {
        let domains = try await NSFileProviderManager.domains()
        let managed = domains.filter {
            $0.identifier == Self.legacyPixelIdentifier
                || FakeDeviceDescriptor.matching(
                    domainIdentifierRawValue: $0.identifier.rawValue
                ) != nil
        }

        for domain in managed {
            _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
        }
        return managed.count
    }

    private func refreshRegisteredDevices() async throws {
        let domains = try await NSFileProviderManager.domains()
        registeredDeviceIDs = Set(domains.compactMap {
            FakeDeviceDescriptor.matching(
                domainIdentifierRawValue: $0.identifier.rawValue
            )?.stableID
        })
    }

    private func refreshRegisteredRealDevices() async throws {
        let domains = try await NSFileProviderManager.domains()
        let registeredIdentifiers = Set(domains.map { $0.identifier.rawValue })
        let registry = try MTPDeviceRegistry.live()
        registeredRealDeviceIDs = Set(
            try registry.loadDevices()
                .filter { registeredIdentifiers.contains($0.domainIdentifierRawValue) }
                .map(\.stableID)
        )
    }

    private func recordFailure(_ summary: String, error: Error) {
        statusMessage = summary + "."
        errorMessage = error.localizedDescription
        Self.logger.error(
            "\(summary, privacy: .public): \(error.localizedDescription, privacy: .public)"
        )
    }

    private static func makeDomain(for device: FakeDeviceDescriptor) -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(device.domainIdentifierRawValue),
            displayName: device.displayName
        )
        domain.supportsSyncingTrash = false
        return domain
    }

    private static func makeDomain(for device: MTPDeviceDescriptor) -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(device.domainIdentifierRawValue),
            displayName: device.displayName
        )
        domain.supportsSyncingTrash = false
        return domain
    }
}
