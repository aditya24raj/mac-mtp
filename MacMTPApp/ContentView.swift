import AppKit
import SwiftUI

/// The window's shared geometry. Every leading icon sits on one vertical rail:
/// a section's own header sits outside its box and its rows sit inside, so the
/// header carries `boxInset` by hand to land on the same vertical rail as the
/// rows beneath it. `iconWidth` then keeps the *text* aligned too, since SF
/// Symbols of the same point size are not the same width.
private enum Metrics {
    /// One inset for every edge of the window.
    static let windowInset: CGFloat = 20
    static let sectionSpacing: CGFloat = 16
    static let rowSpacing: CGFloat = 8
    /// The margin a section box puts between its border and its contents.
    static let boxInset: CGFloat = 12
    /// The fixed cell every leading icon is centred in. No glyph on the rail
    /// may be drawn larger than this, or it overflows the cell and eats into
    /// `iconGap`.
    static let iconWidth: CGFloat = 20
    static let iconGap: CGFloat = 10
    static let boxCornerRadius: CGFloat = 8
}

/// One leading icon and whatever it labels, on the shared icon rail.
private struct IconRow<Content: View>: View {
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

/// A titled box. Replaces `GroupBox`, whose label and content are inset by
/// different amounts that it does not expose.
private struct SectionBox<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            IconRow(systemImage: systemImage) {
                Text(title)
                    .font(.callout.weight(.semibold))
            }
            .padding(.leading, Metrics.boxInset)

            VStack(alignment: .leading, spacing: Metrics.rowSpacing) {
                content
            }
            .padding(Metrics.boxInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Metrics.boxCornerRadius, style: .continuous)
                    .fill(.quinary)
            )
        }
    }
}

struct ContentView: View {
    @ObservedObject var discoveryController: MTPDeviceDiscoveryController
    @ObservedObject var launchAtLoginController: LaunchAtLoginController
    @ObservedObject var fileSystemController: FileSystemController
    let showDiagnostics: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                    header
                        // The title stands apart from the sections it introduces.
                        .padding(.bottom, 8)
                    realDeviceSection
                    extensionSection
                    startupSection
                }
                .padding(Metrics.windowInset)
            }

            Divider()

            reportProblemButton
                .padding(.horizontal, Metrics.windowInset)
                .padding(.vertical, 12)
        }
        .frame(width: 780)
        .frame(minHeight: 360)
    }

    private var header: some View {
        // The title is not a row in the list below it, so its icon sits at its
        // own size and off the shared rail.
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 26))
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 1) {
                Text("Mac MTP")
                    .font(.title2.bold())
                Text("MTP files in Finder")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, Metrics.boxInset)
    }

    private var realDeviceSection: some View {
        SectionBox(title: "Connected MTP devices", systemImage: "cable.connector.horizontal") {
            if let errorMessage = discoveryController.errorMessage {
                IconRow(systemImage: "exclamationmark.triangle.fill", iconColor: .red) {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } else if discoveryController.devices.isEmpty {
                ContentUnavailableView(
                    "No MTP device detected",
                    systemImage: "cable.connector",
                    description: Text("Connect an MTP device. If necessary, unlock it and select MTP or File Transfer in its USB settings.")
                )
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ForEach(discoveryController.devices) { device in
                    realDeviceRow(device)
                    if device.id != discoveryController.devices.last?.id {
                        Divider()
                    }
                }
            }

            HStack(spacing: Metrics.iconGap) {
                Spacer(minLength: 0)
                if discoveryController.isScanning {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Scan Now") {
                    Task { await discoveryController.refresh() }
                }
                .disabled(discoveryController.isScanning)
            }
        }
    }

    private var startupSection: some View {
        SectionBox(title: "Background Operation", systemImage: "power") {
            IconRow(
                systemImage: launchAtLoginController.needsAttention
                    ? "exclamationmark.triangle.fill"
                    : "checkmark.circle.fill",
                iconColor: launchAtLoginController.needsAttention ? .orange : .secondary
            ) {
                Text(launchAtLoginController.statusMessage)
                    .font(.callout)
                    .foregroundStyle(
                        launchAtLoginController.needsAttention ? Color.orange : Color.secondary
                    )
            }

            // Prose and buttons are not icon rows, so they carry the icon
            // column's width by hand to stay flush with the text above.
            Text("Closing the last window returns Mac MTP to the background and keeps device monitoring active. Mounted devices remain available until you unmount them in Finder or with Disk Utility.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, Metrics.iconWidth + Metrics.iconGap)

            HStack(spacing: Metrics.iconGap) {
                if launchAtLoginController.canEnable {
                    Button("Enable at Login") {
                        launchAtLoginController.enableAtLogin()
                    }
                    .disabled(launchAtLoginController.isChanging)
                }

                Button("Open Login Items") {
                    launchAtLoginController.openSystemSettings()
                }

                if launchAtLoginController.errorMessage != nil,
                   !launchAtLoginController.canEnable {
                    Button("Try Again") {
                        launchAtLoginController.retryRegistration()
                    }
                    .disabled(launchAtLoginController.isChanging)
                }

                if launchAtLoginController.isChanging {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.leading, Metrics.iconWidth + Metrics.iconGap)

            if let errorMessage = launchAtLoginController.errorMessage {
                IconRow(systemImage: "exclamationmark.triangle.fill", iconColor: .red) {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var extensionSection: some View {
        SectionBox(title: "File System Extension", systemImage: "externaldrive.badge.checkmark") {
            IconRow(
                systemImage: fileSystemController.extensionState.needsAttention
                    ? "exclamationmark.triangle.fill"
                    : "checkmark.circle.fill",
                iconColor: fileSystemController.extensionState.needsAttention ? .orange : .green
            ) {
                Text(fileSystemController.extensionState.message)
                    .font(.callout)
                    .foregroundStyle(
                        fileSystemController.extensionState.needsAttention
                            ? Color.orange : Color.secondary
                    )
            }

            HStack {
                Button("Open File System Extension Settings") {
                    fileSystemController.openFileSystemExtensionSettings()
                }
                Button("Check Again") {
                    Task { await fileSystemController.refresh() }
                }
            }
            .padding(.leading, Metrics.iconWidth + Metrics.iconGap)
        }
    }

    @ViewBuilder
    private func realDeviceRow(_ device: MTPDeviceDescriptor) -> some View {
        HStack(alignment: .top, spacing: Metrics.iconGap) {
            Image(systemName: device.availability == .ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(device.availability == .ready ? .green : .orange)
                .frame(width: Metrics.iconWidth)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text(device.displayName)
                    .font(.headline)

                let manufacturer = device.manufacturer.isEmpty ? "Unknown manufacturer" : device.manufacturer
                Text(manufacturer)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let serialNumber = device.serialNumber, !serialNumber.isEmpty {
                    Text("Serial: \(serialNumber)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                if !device.storages.isEmpty {
                    ForEach(device.storages, id: \.id) { storage in
                        Text("\(storage.name) • \(bytes(storage.freeBytes)) free of \(bytes(storage.capacityBytes))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let detail = device.statusDetail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(device.availability == .ready ? Color.secondary : Color.orange)
                }

                if device.availability == .ready {
                    mountControls(for: device)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func mountControls(for device: MTPDeviceDescriptor) -> some View {
        let state = fileSystemController.mountStates[device.stableID] ?? .unmounted
        switch state {
        case .unmounted:
            Text("Ready for a read-only FSKit mount")
                .font(.caption)
                .foregroundStyle(.green)
            Button("Mount") {
                fileSystemController.mount(device)
            }
            .controlSize(.small)
            .disabled(
                fileSystemController.extensionState != .enabled
                    || discoveryController.isScanning
            )

        case .mounting:
            HStack {
                ProgressView().controlSize(.small)
                Text("Mounting…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .mounted:
            Text("Mounted read-only")
                .font(.caption)
                .foregroundStyle(.green)
            if let message = fileSystemController.operationErrors[device.stableID] {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Open in Finder") { fileSystemController.openInFinder(device) }
                Button("Unmount") { fileSystemController.unmount(device) }
            }
            .controlSize(.small)

        case .unmounting:
            HStack {
                ProgressView().controlSize(.small)
                Text("Unmounting…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
            Button("Try Mount Again") { fileSystemController.mount(device) }
                .controlSize(.small)
        }
    }

    private var reportProblemButton: some View {
        Button("Report a Problem") {
            showDiagnostics()
        }
        .buttonStyle(.link)
        .font(.callout)
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

}
