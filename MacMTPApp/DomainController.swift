import Combine
import FileProvider
import Foundation

/// Keeps Finder's list of Locations matching the phones that are plugged in.
///
/// One domain per ready device, plus one hidden placeholder. Everything else
/// this app ever registered — earlier builds' single Pixel domain, the
/// development fixture domains — is swept at launch.
@MainActor
final class DeviceDomainController: ObservableObject {
    @Published private(set) var registeredRealDeviceIDs: Set<String> = []
    @Published private(set) var realDeviceErrorMessage: String?
    @Published private(set) var resettingRealDeviceIDs: Set<String> = []

    private static let logger = AppLog.domains

    /// Everything that touches a File Provider domain goes through this, in
    /// the order it was asked for. See SerialGate for why it is not a flag.
    private let domainOperations = SerialGate()
    private var pendingRealDevices: [MTPDeviceDescriptor]?
    private var isTerminating = false

    func isRegistered(_ device: MTPDeviceDescriptor) -> Bool {
        registeredRealDeviceIDs.contains(device.stableID)
    }

    func isResetting(_ device: MTPDeviceDescriptor) -> Bool {
        resettingRealDeviceIDs.contains(device.stableID)
    }

    func synchronizeRealDevices(_ discoveredDevices: [MTPDeviceDescriptor]) async {
        // A quit is already tearing every domain down. Reconciling now would
        // re-add the phone that teardown is in the middle of removing.
        guard !isTerminating else { return }

        // Always retain the newest snapshot. File Provider domain operations
        // suspend this actor, so an unplug can arrive while an earlier add is
        // still running. Dropping that snapshot leaves a stale Finder entry.
        pendingRealDevices = discoveredDevices

        // The loop is what makes repeated scans collapse: a turn that starts
        // after several have queued reconciles once, against the newest list,
        // and the turns behind it find the slot empty and do nothing.
        await domainOperations.run { [self] in
            while let devices = pendingRealDevices, !isTerminating {
                pendingRealDevices = nil
                await reconcileRealDevices(devices)
            }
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

        // A discovery scan may be reconciling right now. Its loop checks
        // `isTerminating`, which is already set, so this waits out at most one
        // reconcile before taking its turn.
        await domainOperations.run { [self] in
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
    }

    /// Removes any domain this app owns that is not a phone and not the
    /// placeholder.
    ///
    /// One rule covers every domain earlier builds left behind: the single
    /// `com.macmtp.pixel` domain, and the development fixture domains that used
    /// to be connectable from the app window. A real device's domain is
    /// recognisable from its identifier alone, so this is safe to run before
    /// the first USB scan.
    func removeStaleDomains() async {
        await domainOperations.run { [self] in
            do {
                for domain in try await NSFileProviderManager.domains()
                where !Self.isCurrent(domain) {
                    _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
                    Self.logger.info(
                        "Removed stale domain \(domain.identifier.rawValue, privacy: .public)"
                    )
                }
            } catch {
                // A leftover Location is cosmetic, and the next launch tries again.
                Self.logger.error(
                    "Could not sweep stale domains: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private static func isCurrent(_ domain: NSFileProviderDomain) -> Bool {
        let rawValue = domain.identifier.rawValue
        return MTPDeviceDescriptor.matches(domainIdentifierRawValue: rawValue)
            || PlaceholderDomain.matches(domainIdentifierRawValue: rawValue)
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
                let embeddedDevice = existing.flatMap {
                    try? MTPDeviceDescriptor.fromDomainUserInfo($0.userInfo)
                }
                if existing == nil
                    || existing?.displayName != device.displayName
                    || embeddedDevice != device
                {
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
        await domainOperations.run { [self] in
            do {
                try await NSFileProviderManager.add(Self.makePlaceholderDomain())
            } catch {
                Self.logger.error(
                    "Could not register the placeholder domain: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    func resetFinderDomain(for device: MTPDeviceDescriptor) async {
        guard !resettingRealDeviceIDs.contains(device.stableID) else { return }
        resettingRealDeviceIDs.insert(device.stableID)
        defer { resettingRealDeviceIDs.remove(device.stableID) }

        // A discovery scan reconciles on every USB hotplug event and may be
        // running right now. Taking a turn behind it keeps the button honest
        // instead of dropping the click; the row shows "Resetting…" meanwhile.
        await domainOperations.run { [self] in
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
    }

    private func addDomain(for device: MTPDeviceDescriptor) async throws {
        let domain = try Self.makeDomain(for: device)
        Self.logger.info(
            "Registering real device \(device.displayName, privacy: .public) as \(domain.identifier.rawValue, privacy: .public)"
        )
        // Re-adding the same stable identifier updates its display name and
        // hidden state without creating a duplicate domain.
        try await NSFileProviderManager.add(domain)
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

    private static func makePlaceholderDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(PlaceholderDomain.identifierRawValue),
            displayName: PlaceholderDomain.displayName
        )
        domain.isHidden = true
        domain.supportsSyncingTrash = false
        return domain
    }

    private static func makeDomain(for device: MTPDeviceDescriptor) throws -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(device.domainIdentifierRawValue),
            displayName: device.displayName
        )
        domain.userInfo = try device.domainUserInfo
        domain.supportsSyncingTrash = false
        return domain
    }
}
