import Foundation
import OSLog

@MainActor
final class MTPDeviceDiscoveryController: ObservableObject {
    @Published private(set) var devices: [MTPDeviceDescriptor] = []
    @Published private(set) var isScanning = false
    @Published private(set) var lastScanDate: Date?
    @Published private(set) var errorMessage: String?

    private let discovery: any MTPDeviceDiscovering
    private var monitoringTask: Task<Void, Never>?
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.macmtp.app",
        category: "MTPDiscovery"
    )

    init(discovery: (any MTPDeviceDiscovering)? = nil) {
        let cachedDevices = (try? MTPDeviceRegistry.live().loadDevices()) ?? []
        self.discovery = discovery ?? LibMTPDeviceDiscovery(cachedDevices: cachedDevices)
        devices = cachedDevices
    }

    deinit {
        monitoringTask?.cancel()
    }

    func startMonitoring() {
        guard monitoringTask == nil else { return }
        monitoringTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do {
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    return
                }
            }
        }
    }

    func stopMonitoring() {
        monitoringTask?.cancel()
        monitoringTask = nil
    }

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        do {
            let discovered = try await discovery.scan()
            devices = discovered
            lastScanDate = Date()
            errorMessage = nil
            Self.logger.info("Discovered \(discovered.count) MTP device(s)")
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
            Self.logger.error("MTP discovery failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
