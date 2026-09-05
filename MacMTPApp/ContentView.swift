import AppKit
import SwiftUI

/// The window's shared geometry. Every leading icon sits on one vertical rail;
/// `iconWidth` keeps the *text* aligned too, since SF Symbols of the same
/// point size are not the same width.
enum Metrics {
    /// One inset for every edge of the window.
    static let windowInset: CGFloat = 20
    static let rowSpacing: CGFloat = 8
    /// The fixed cell every leading icon is centred in. No glyph on the rail
    /// may be drawn larger than this, or it overflows the cell and eats into
    /// `iconGap`.
    static let iconWidth: CGFloat = 20
    static let iconGap: CGFloat = 10
    static let sidebarWidth: CGFloat = 240
}

/// One leading icon and whatever it labels, on the shared icon rail.
struct IconRow<Content: View>: View {
    let systemImage: String
    var iconColor: Color = .secondary
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.iconGap) {
            Image(systemName: systemImage)
                .foregroundStyle(iconColor)
                .frame(width: Metrics.iconWidth)
            content
            Spacer(minLength: 0)
        }
    }
}

/// The one window: connected devices on the left, the selected device's files
/// on the right. Selecting a ready device opens a browser session for it, and
/// since only one libmtp handle may be open at a time, selecting another
/// closes the first.
struct ContentView: View {
    @ObservedObject var discoveryController: MTPDeviceDiscoveryController
    @ObservedObject var fileBrowserController: FileBrowserController

    @State private var selectedDeviceID: String?

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(
                    min: Metrics.sidebarWidth,
                    ideal: Metrics.sidebarWidth,
                    max: 340
                )
        } detail: {
            detail
                .frame(minWidth: 480, minHeight: 360)
        }
        .toolbar(removing: .sidebarToggle)
        .onChange(of: selectedDeviceID) { _, _ in
            openSelectedDevice()
        }
        .onChange(of: discoveryController.devices) { _, devices in
            // A device the user was looking at can be unplugged; drop the
            // selection rather than leave it pointing at nothing.
            if let selectedDeviceID,
               !devices.contains(where: { $0.stableID == selectedDeviceID }) {
                self.selectedDeviceID = nil
            }
            // With one device connected there is nothing to choose, so choose
            // it — the common case is a single phone on a single cable.
            if selectedDeviceID == nil, let only = devices.first, devices.count == 1 {
                selectedDeviceID = only.stableID
            }
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selectedDeviceID) {
            Section("Devices") {
                if discoveryController.devices.isEmpty {
                    Text("No device connected")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ForEach(discoveryController.devices) { device in
                        deviceRow(device)
                            .tag(device.stableID)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func deviceRow(_ device: MTPDeviceDescriptor) -> some View {
        HStack(spacing: Metrics.iconGap) {
            Image(systemName: "iphone.gen3")
                .foregroundStyle(device.availability == .ready ? Color.accentColor : .secondary)
                .frame(width: Metrics.iconWidth)

            VStack(alignment: .leading, spacing: 1) {
                Text(device.displayName)
                    .lineLimit(1)
                Text(deviceSubtitle(device))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if fileBrowserController.connectingDeviceID == device.stableID {
                ProgressView().controlSize(.small)
            } else if device.availability != .ready {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .help(device.statusDetail ?? "This device isn't ready to browse.")
            }
        }
        .padding(.vertical, 2)
    }

    /// The second line of a device row. Free space is what the user is
    /// actually here for, so it wins over the manufacturer once the device has
    /// reported its storages; the manufacturer is the fallback that
    /// distinguishes two phones of the same name.
    private func deviceSubtitle(_ device: MTPDeviceDescriptor) -> String {
        if let storage = device.storages.first, storage.capacityBytes > 0 {
            return "\(bytes(storage.freeBytes)) free"
        }
        let manufacturer = device.manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        return manufacturer.isEmpty ? "Unknown manufacturer" : manufacturer
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let session = fileBrowserController.activeSession,
           session.device.stableID == selectedDeviceID {
            FileBrowserView(session: session)
        } else if let device = selectedDevice {
            deviceStatus(device)
        } else {
            emptySelection
        }
    }

    private var selectedDevice: MTPDeviceDescriptor? {
        discoveryController.devices.first { $0.stableID == selectedDeviceID }
    }

    @ViewBuilder
    private func deviceStatus(_ device: MTPDeviceDescriptor) -> some View {
        VStack(spacing: Metrics.rowSpacing) {
            if fileBrowserController.connectingDeviceID == device.stableID {
                ProgressView()
                Text("Opening \(device.displayName)…")
                    .foregroundStyle(.secondary)
            } else if let errorMessage = fileBrowserController.errorMessage {
                ContentUnavailableView(
                    "Couldn't open this device",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
                Button("Try Again") {
                    fileBrowserController.browse(device)
                }
            } else if device.availability == .ready {
                ContentUnavailableView(
                    device.displayName,
                    systemImage: "iphone.gen3",
                    description: Text(device.statusDetail ?? "Ready to browse.")
                )
                Button("Browse Files") {
                    fileBrowserController.browse(device)
                }
            } else {
                ContentUnavailableView(
                    "\(device.displayName) isn't ready",
                    systemImage: "exclamationmark.circle",
                    description: Text(device.statusDetail
                        ?? "Unlock the device and select MTP or File Transfer in its USB settings.")
                )
            }

            if !device.storages.isEmpty {
                VStack(spacing: Metrics.rowSpacing) {
                    ForEach(device.storages, id: \.id) { storage in
                        storageRow(storage)
                    }
                }
                .frame(maxWidth: 320)
                .padding(.top, Metrics.rowSpacing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Metrics.windowInset)
    }

    /// One storage's capacity, drawn rather than spelled out: how full a
    /// phone is reads faster as a bar than as two byte counts.
    private func storageRow(_ storage: MTPStorageDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(storage.name)
                    .lineLimit(1)
                Spacer(minLength: Metrics.iconGap)
                Text("\(bytes(storage.freeBytes)) free")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.caption)

            if storage.capacityBytes > 0 {
                ProgressView(
                    value: Double(storage.capacityBytes - min(storage.freeBytes, storage.capacityBytes)),
                    total: Double(storage.capacityBytes)
                )
                .progressViewStyle(.linear)
                .controlSize(.small)
                Text("of \(bytes(storage.capacityBytes))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    @ViewBuilder
    private var emptySelection: some View {
        if let errorMessage = discoveryController.errorMessage {
            ContentUnavailableView(
                "Can't scan for devices",
                systemImage: "exclamationmark.triangle",
                description: Text(errorMessage)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if discoveryController.devices.isEmpty {
            ContentUnavailableView(
                "No MTP device detected",
                systemImage: "cable.connector",
                description: Text("Connect an MTP device. If necessary, unlock it and select MTP or File Transfer in its USB settings.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Select a device",
                systemImage: "sidebar.left",
                description: Text("Choose a connected device to browse its files.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func openSelectedDevice() {
        guard let device = selectedDevice else {
            fileBrowserController.closeActiveSession()
            return
        }
        guard device.availability == .ready else {
            fileBrowserController.closeActiveSession()
            return
        }
        fileBrowserController.browse(device)
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}
