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
    @Published private(set) var resettingRealDeviceIDs: Set<String> = []

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.macmtp.app",
        category: "FileProviderDomain"
    )

    private var attemptedAutomaticRegistration = false
    private var isSynchronizingRealDevices = false
    private var pendingRealDevices: [MTPDeviceDescriptor]?
    private var isTerminating = false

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

    func isResetting(_ device: MTPDeviceDescriptor) -> Bool {
        resettingRealDeviceIDs.contains(device.stableID)
    }

    /// Waits out an in-flight reconciliation. Returns `false` if one is still
    /// running after a few seconds, which means something is wedged and the
    /// caller should report that rather than wait indefinitely.
    private func waitForRealDeviceSynchronization() async -> Bool {
        for _ in 0..<50 {
            guard isSynchronizingRealDevices else { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !isSynchronizingRealDevices
    }

    func synchronizeRealDevices(_ discoveredDevices: [MTPDeviceDescriptor]) async {
        // A quit is already tearing every domain down. Reconciling now would
        // re-add the phone that teardown is in the middle of removing.
        guard !isTerminating else { return }

        // Always retain the newest snapshot. File Provider domain operations
        // suspend this actor, so an unplug can arrive while an earlier add is
        // still running. Dropping that snapshot leaves a stale Finder entry.
        pendingRealDevices = discoveredDevices
        guard !isSynchronizingRealDevices else { return }
        isSynchronizingRealDevices = true
        defer { isSynchronizingRealDevices = false }

        while let devices = pendingRealDevices, !isTerminating {
            pendingRealDevices = nil
            await reconcileRealDevices(devices)
        }
    }

    /// Unregisters every domain this app owns, including the hidden
    /// placeholder, so quitting leaves nothing behind in Finder.
    ///
    /// `NSFileProviderManager.domains()` only reports domains belonging to this
    /// app's provider, so removing all of them cannot touch another app's
    /// Location. `.removeAll` is the only honest mode here: the domain is going
    /// away, so leaving materialized files behind would leave files Finder can
    /// no longer attribute to a device.
    func removeAllDomains() async {
        isTerminating = true
        pendingRealDevices = nil

        // A discovery scan may own the domain operations right now. Its loop
        // checks `isTerminating`, so this waits out at most one reconcile.
        _ = await waitForRealDeviceSynchronization()
        isSynchronizingRealDevices = true
        defer { isSynchronizingRealDevices = false }

        do {
            let domains = try await NSFileProviderManager.domains()
            for domain in domains {
                _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
                Self.logger.info(
                    "Removed domain \(domain.identifier.rawValue, privacy: .public) on quit"
                )
            }
            // A metadata snapshot only exists to answer `enumerator(for:)`
            // synchronously after macOS relaunches the extension, which happens
            // while a domain is alive. With the domains gone nothing can ask
            // for one again, and keeping it means the next launch decodes
            // metadata describing a phone that may have changed while the app
            // was closed. Measured with a Finder window left open on a folder:
            // after the domains are removed and re-added, macOS asks only for
            // the working set and the root, never for the folder's identifier.
            let registry = try? MTPDeviceRegistry.live()
            try? registry?.removeAllMetadata()
            // The saved descriptors carry the phone's serial number, and with
            // every domain gone there is nothing left to resolve one for. The
            // next launch rescans USB and writes whatever is actually there.
            try? registry?.removeAllDevices()

            registeredDeviceIDs = []
            registeredRealDeviceIDs = []
            Self.logger.info("Removed \(domains.count) domain(s) on quit")
        } catch {
            // Nothing can be surfaced during termination, so the log is the
            // only record that a Location may have survived the quit.
            Self.logger.error(
                "Could not remove domains on quit: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Deletes saved data that outlived the events meant to clear it.
    ///
    /// Runs at launch because that is the first moment after a crash or a force
    /// quit — the cases where neither the unplug nor the quit path ran — at
    /// which anything is in a position to notice.
    func discardExpiredData() {
        do {
            let registry = try MTPDeviceRegistry.live()
            let removed = try registry.removeExpiredMetadata()
            if removed > 0 {
                Self.logger.info(
                    "Discarded \(removed, privacy: .public) expired metadata snapshot(s) at launch"
                )
            }
            if try registry.removeExpiredDevices() {
                Self.logger.info("Discarded expired device descriptors at launch")
            }
        } catch {
            // Anything not swept is retried at the next launch, and nothing a
            // person is doing depends on this having run.
            Self.logger.error(
                "Could not sweep expired data: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Forgets what was learned about the phone a domain belonged to.
    private static func discardMetadata(forDomainIdentifierRawValue rawValue: String) {
        guard let stableID = MTPDeviceDescriptor.stableID(
            forDomainIdentifierRawValue: rawValue
        ) else { return }
        do {
            try MTPDeviceRegistry.live().removeMetadata(forStableID: stableID)
        } catch {
            // The launch sweep is the backstop, so this is worth recording
            // rather than surfacing.
            logger.error(
                "Could not discard metadata for \(rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func reconcileRealDevices(_ discoveredDevices: [MTPDeviceDescriptor]) async {
        let readyDevices = discoveredDevices.filter { $0.availability == .ready }
        do {
            let registry = try MTPDeviceRegistry.live()
            if try registry.loadDevices() != readyDevices {
                try registry.saveDevices(readyDevices)
            } else if !readyDevices.isEmpty {
                // Unchanged, so nothing needs writing — but the launch sweep
                // dates this file to decide whether it has outlived its
                // purpose, and a phone left plugged in for days changes
                // nothing about the list. Without this the sweep would expire
                // the descriptor of a device that is connected right now.
                try? registry.touchDevices()
            }

            let domains = try await NSFileProviderManager.domains()
            let expectedIdentifiers = Set(readyDevices.map(\.domainIdentifierRawValue))
            for domain in domains where MTPDeviceDescriptor.matches(
                domainIdentifierRawValue: domain.identifier.rawValue
            ) && !expectedIdentifiers.contains(domain.identifier.rawValue) {
                _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
                // The phone is gone, so its metadata snapshot describes
                // something that is no longer here to be browsed. Holding an
                // index of a disconnected phone's file tree buys nothing: the
                // next connection recreates the domain, and File Provider asks
                // only for the working set and the root when it does.
                Self.discardMetadata(forDomainIdentifierRawValue: domain.identifier.rawValue)
                Self.logger.info(
                    "Removed disconnected real-device domain \(domain.identifier.rawValue, privacy: .public)"
                )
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

    /// Keeps the hidden placeholder registered so a single connected phone still
    /// gets its name into Finder's sidebar. Adding an identifier that already
    /// exists updates it rather than duplicating it, so this is safe on every
    /// launch. A failure here costs the device name, not the mount, so it is
    /// logged rather than surfaced.
    func ensurePlaceholderDomain() async {
        guard !isTerminating else { return }
        do {
            try await NSFileProviderManager.add(Self.makePlaceholderDomain())
        } catch {
            Self.logger.error(
                "Could not register the placeholder domain: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func registerAutomatically() async {
        guard !attemptedAutomaticRegistration else { return }
        attemptedAutomaticRegistration = true
        do {
            let removedCount = try await removeManagedDomains()
            try await refreshRegisteredDevices()
            statusMessage = removedCount == 0
                ? "Development fixtures are available but disconnected."
                : "Removed persistent development fixture domains."
        } catch {
            recordFailure("Could not prepare development fixtures", error: error)
        }
    }

    func resetFinderDomain(for device: MTPDeviceDescriptor) async {
        guard !resettingRealDeviceIDs.contains(device.stableID) else { return }
        resettingRealDeviceIDs.insert(device.stableID)
        defer { resettingRealDeviceIDs.remove(device.stableID) }

        // A discovery scan reconciles on every USB hotplug event and may own
        // the domain operations right now. Waiting keeps the button honest
        // instead of dropping the click.
        guard await waitForRealDeviceSynchronization() else {
            realDeviceErrorMessage =
                "Finder domains are busy syncing. Try Reset Finder again in a moment."
            return
        }
        isSynchronizingRealDevices = true
        defer { isSynchronizingRealDevices = false }

        do {
            let registry = try MTPDeviceRegistry.live()
            var devices = try registry.loadDevices()
            if let index = devices.firstIndex(where: { $0.stableID == device.stableID }) {
                devices[index] = device
            } else {
                devices.append(device)
            }
            try registry.saveDevices(devices.filter { $0.availability == .ready })

            let domains = try await NSFileProviderManager.domains()
            for domain in domains where domain.identifier.rawValue == device.domainIdentifierRawValue {
                _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
            }
            // Reset Finder already discards the replica with `.removeAll`.
            // Keeping the metadata snapshot across that would make the reset
            // partial in the one way a person asking for it would not expect.
            try? registry.removeMetadata(forStableID: device.stableID)
            try await addDomain(for: device)
            try await refreshRegisteredRealDevices()
            realDeviceErrorMessage = nil
            Self.logger.info("Reset Finder domain for \(device.displayName, privacy: .public)")
        } catch {
            realDeviceErrorMessage = error.localizedDescription
            Self.logger.error(
                "Could not reset Finder domain: \(error.localizedDescription, privacy: .public)"
            )
        }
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

    private static func makePlaceholderDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(PlaceholderDomain.identifierRawValue),
            displayName: PlaceholderDomain.displayName
        )
        domain.isHidden = true
        domain.supportsSyncingTrash = false
        return domain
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
