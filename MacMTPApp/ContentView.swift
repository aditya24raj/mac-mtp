import AppKit
import SwiftUI

/// The main window: a source list of connected devices beside a detail pane
/// for the selected one.
///
/// Startup and extension preferences are not sections here. They belong to the
/// app rather than to any device, so they live in the Settings window, and only
/// a condition that actually blocks mounting is promoted into the detail pane.
struct ContentView: View {
    @ObservedObject var discoveryController: MTPDeviceDiscoveryController
    @ObservedObject var fileSystemController: FileSystemController
    let showDiagnostics: () -> Void

    /// The `stableID` of the device the detail pane is showing.
    @State private var selection: String?

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 280)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar {
            // Trailing, not `.navigation`: leading items land over the sidebar
            // column, where they read as acting on the list rather than on the
            // device the detail pane is showing.
            ToolbarItemGroup(placement: .primaryAction) {
                deviceActions

                Button {
                    Task { await discoveryController.refresh() }
                } label: {
                    Label("Scan", systemImage: "arrow.clockwise")
                }
                .disabled(discoveryController.isScanning)
                .help("Scan for connected MTP devices")
            }
        }
        .onAppear(perform: reconcileSelection)
        .onChange(of: discoveryController.devices) { _, _ in reconcileSelection() }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Devices") {
                ForEach(discoveryController.devices) { device in
                    deviceRow(device)
                        .tag(device.stableID)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            extensionStatusBar
        }
    }

    @ViewBuilder
    private func deviceRow(_ device: MTPDeviceDescriptor) -> some View {
        let state = mountState(for: device)

        HStack(spacing: 6) {
            // An accent-tinted glyph vanishes against the accent-filled
            // selection, so a selected row draws its icon in the same colour
            // the selected label already uses.
            Image(systemName: "iphone")
                .foregroundStyle(iconTint(for: device))

            Text(device.displayName)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 0)

            if state.isBusy {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            } else if state.isMounted {
                // Finder puts the eject affordance on the volume's own row.
                Button {
                    fileSystemController.unmount(device)
                } label: {
                    Image(systemName: "eject.fill")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Eject \(device.displayName)")
            }
        }
    }

    private func iconTint(for device: MTPDeviceDescriptor) -> Color {
        if selection == device.stableID { return .white }
        return device.availability == .ready ? .accentColor : .orange
    }

    private var extensionStatusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(extensionStatus.tint)
                .frame(width: 7, height: 7)

            Text(extensionStatus.label)
                .font(.caption)
                .foregroundStyle(extensionStatus.isHealthy ? AnyShapeStyle(.secondary)
                                                           : AnyShapeStyle(Color.orange))
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if fileSystemController.extensionState.needsAttention {
            extensionSetupView
        } else if let errorMessage = discoveryController.errorMessage {
            discoveryFailureView(errorMessage)
        } else if discoveryController.devices.isEmpty {
            noDeviceView
        } else if let device = selectedDevice {
            DeviceDetailView(
                device: device,
                mountState: mountState(for: device),
                operationError: fileSystemController.operationErrors[device.stableID]
            )
        } else {
            ContentUnavailableView(
                "No Device Selected",
                systemImage: "iphone",
                description: Text("Choose a device in the sidebar.")
            )
        }
    }

    private var noDeviceView: some View {
        ContentUnavailableView {
            Label("No Device Connected", systemImage: "cable.connector")
        } description: {
            Text("Connect a device over USB, unlock it, then choose File Transfer in its USB settings.")
        } actions: {
            Button("Scan Again") {
                Task { await discoveryController.refresh() }
            }
            .disabled(discoveryController.isScanning)
        }
    }

    private var extensionSetupView: some View {
        ContentUnavailableView {
            Label {
                Text(extensionHeadline)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } description: {
            Text(fileSystemController.extensionState.message)
        } actions: {
            // Without `fixedSize`, ContentUnavailableView squeezes the row to
            // its description width and truncates the longer button's title.
            HStack(spacing: 8) {
                Button("Open System Settings") {
                    fileSystemController.openFileSystemExtensionSettings()
                }
                .buttonStyle(.borderedProminent)

                Button("Check Again") {
                    Task { await fileSystemController.refresh() }
                }
            }
            .fixedSize()
        }
    }

    private func discoveryFailureView(_ message: String) -> some View {
        ContentUnavailableView {
            Label {
                Text("Could Not Scan for Devices")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } description: {
            Text(message)
                .textSelection(.enabled)
        } actions: {
            HStack(spacing: 8) {
                Button("Try Again") {
                    Task { await discoveryController.refresh() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(discoveryController.isScanning)

                Button("Report a Problem…", action: showDiagnostics)
            }
            .fixedSize()
        }
    }

    // MARK: - Toolbar actions

    @ViewBuilder
    private var deviceActions: some View {
        let device = selectedDevice
        let state = device.map(mountState(for:)) ?? .unmounted

        Button {
            if let device { fileSystemController.openInFinder(device) }
        } label: {
            Label("Open", systemImage: "folder")
        }
        .disabled(!state.isMounted)
        .help("Open this device in Finder")

        Button {
            guard let device else { return }
            if state.isMounted {
                fileSystemController.unmount(device)
            } else {
                fileSystemController.mount(device)
            }
        } label: {
            if state.isMounted {
                Label("Eject", systemImage: "eject")
            } else {
                Label("Mount", systemImage: "arrow.down.to.line")
            }
        }
        .disabled(!canMountOrEject(device, state: state))
        .help(state.isMounted ? "Eject this device" : "Mount this device read-only")
    }

    private func canMountOrEject(_ device: MTPDeviceDescriptor?, state: DeviceMountState) -> Bool {
        guard let device else { return false }
        if state.isBusy { return false }
        if state.isMounted { return true }
        return device.availability == .ready
            && fileSystemController.extensionState == .enabled
            && !discoveryController.isScanning
    }

    // MARK: - Selection and state

    private var selectedDevice: MTPDeviceDescriptor? {
        guard let selection else { return nil }
        return discoveryController.devices.first { $0.stableID == selection }
    }

    private func mountState(for device: MTPDeviceDescriptor) -> DeviceMountState {
        fileSystemController.mountStates[device.stableID] ?? .unmounted
    }

    /// Keeps the selection on a device that is still connected, and selects the
    /// first one as soon as any device appears.
    private func reconcileSelection() {
        let devices = discoveryController.devices
        if let selection, devices.contains(where: { $0.stableID == selection }) { return }
        selection = devices.first?.stableID
    }

    private var extensionHeadline: String {
        switch fileSystemController.extensionState {
        case .disabled: "Extension Is Turned Off"
        case .notInstalled: "Extension Is Not Installed"
        case .failed: "Could Not Check the Extension"
        case .checking, .enabled: "File System Extension"
        }
    }

    private var extensionStatus: (tint: Color, label: String, isHealthy: Bool) {
        switch fileSystemController.extensionState {
        case .checking: (.secondary, "Checking extension…", true)
        case .enabled: (.green, "Extension enabled", true)
        case .disabled: (.orange, "Extension disabled", false)
        case .notInstalled: (.orange, "Extension not installed", false)
        case .failed: (.orange, "Extension check failed", false)
        }
    }
}

// MARK: - Device detail

/// The per-device pane: identity, one capacity bar per storage, and the facts
/// that used to be crammed into the sidebar row as caption text.
private struct DeviceDetailView: View {
    let device: MTPDeviceDescriptor
    let mountState: DeviceMountState
    let operationError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header

                if device.storages.isEmpty {
                    Text("This device reported no storages. Unlock it and confirm File Transfer mode.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.top, 18)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(device.storages, id: \.id) { storage in
                            StorageCapacityView(storage: storage, isMounted: mountState.isMounted)
                        }
                    }
                    .padding(.top, 18)
                }

                Divider()
                    .padding(.vertical, 16)

                infoGrid

                if case .failed(let message) = mountState {
                    detailMessage(message, tint: .red)
                } else if let operationError {
                    detailMessage(operationError, tint: .red)
                } else if let statusDetail = device.statusDetail {
                    detailMessage(
                        statusDetail,
                        tint: device.availability == .ready ? .secondary : .orange
                    )
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "iphone")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(mountState.isMounted ? Color.accentColor : Color.secondary)
                .frame(width: 52)

            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName)
                    .font(.title2.weight(.semibold))

                HStack(spacing: 6) {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if mountState.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.7)
                    }
                }
            }
        }
    }

    private var infoGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 26, verticalSpacing: 7) {
            GridRow {
                infoCell("Manufacturer", value: manufacturer)
                infoCell("Connection", value: "USB")
            }
            GridRow {
                infoCell("Serial Number", value: device.serialNumber ?? "—", monospaced: true)
                infoCell("Access", value: "Read-only")
            }
            GridRow {
                infoCell("Mount Point", value: mountPointText, monospaced: mountState.isMounted)
                infoCell("Storages", value: "\(device.storages.count)")
            }
        }
    }

    private func infoCell(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text("\(label):")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .trailing)

            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 0)
        }
    }

    private func detailMessage(_ message: String, tint: Color) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(tint)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 14)
    }

    private var manufacturer: String {
        let trimmed = device.manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown" : trimmed
    }

    private var subtitle: String {
        let status: String
        switch mountState {
        case .unmounted:
            status = device.availability == .ready ? "Not mounted" : "Unavailable"
        case .mounting:
            status = "Mounting…"
        case .mounted:
            status = "Mounted read-only"
        case .unmounting:
            status = "Ejecting…"
        case .failed:
            status = "Mount failed"
        }
        return "\(manufacturer) · MTP over USB · \(status)"
    }

    private var mountPointText: String {
        mountState.mountURL?.path ?? "—"
    }
}

// MARK: - Capacity bar

/// Disk Utility's capacity bar: a used/free split with a legend underneath.
private struct StorageCapacityView: View {
    let storage: MTPStorageDescriptor
    let isMounted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(storage.name)
                    .font(.subheadline)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Text(Self.bytes(storage.capacityBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(.quaternary)

                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(usedTint)
                        .frame(width: geometry.size.width * usedFraction)
                }
            }
            .frame(height: 18)

            HStack(spacing: 16) {
                legend(usedTint, "\(Self.bytes(usedBytes)) used")
                legend(Color.secondary.opacity(0.35), "\(Self.bytes(storage.freeBytes)) free")
                Spacer(minLength: 0)
            }
        }
    }

    private func legend(_ tint: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(tint)
                .frame(width: 7, height: 7)

            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var usedTint: Color {
        isMounted ? .accentColor : .secondary
    }

    private var usedBytes: UInt64 {
        storage.capacityBytes > storage.freeBytes
            ? storage.capacityBytes - storage.freeBytes
            : 0
    }

    private var usedFraction: Double {
        guard storage.capacityBytes > 0 else { return 0 }
        return min(1, Double(usedBytes) / Double(storage.capacityBytes))
    }

    private static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}

// MARK: - Mount state helpers

extension DeviceMountState {
    var isMounted: Bool {
        if case .mounted = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .mounting, .unmounting: true
        case .unmounted, .mounted, .failed: false
        }
    }

    var mountURL: URL? {
        if case .mounted(let url) = self { return url }
        return nil
    }
}
