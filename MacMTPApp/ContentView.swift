import SwiftUI

struct ContentView: View {
    @ObservedObject var domainController: DeviceDomainController
    @ObservedObject var discoveryController: MTPDeviceDiscoveryController
    @ObservedObject var transferWindow: TransferWindowController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                realDeviceSection
                transferProgressSection
                fixtureSection
                finderSection

                Text("Phase 2D hardens the read-only Finder experience with resilient device-domain reconciliation and paged large-folder enumeration. Development fixtures remain available for deterministic testing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(22)
        }
        .frame(width: 680)
        .frame(minHeight: 650)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 30))
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 2) {
                Text("Mac MTP")
                    .font(.title2.bold())
                Text("Android MTP files in Finder")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var realDeviceSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if let errorMessage = discoveryController.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if discoveryController.devices.isEmpty {
                    ContentUnavailableView(
                        "No MTP device detected",
                        systemImage: "cable.connector",
                        description: Text("Connect and unlock an Android device, then select File Transfer / Android Auto in its USB preferences.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 130)
                } else {
                    ForEach(discoveryController.devices) { device in
                        realDeviceRow(device)
                        if device.id != discoveryController.devices.last?.id {
                            Divider()
                        }
                    }
                }

                if let errorMessage = domainController.realDeviceErrorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                HStack {
                    if let lastScanDate = discoveryController.lastScanDate {
                        Text(
                            "Last scanned \(lastScanDate, style: .relative) · \(discoveryController.monitoringDescription)"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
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
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Connected Android devices", systemImage: "cable.connector.horizontal")
        }
    }

    @ViewBuilder
    private func realDeviceRow(_ device: MTPDeviceDescriptor) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: device.availability == .ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(device.availability == .ready ? .green : .orange)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                Text(device.displayName)
                    .font(.headline)

                let manufacturer = device.manufacturer.isEmpty ? "Unknown manufacturer" : device.manufacturer
                Text("\(manufacturer) • USB \(hex(device.vendorID)):\(hex(device.productID))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let serialNumber = device.serialNumber, !serialNumber.isEmpty {
                    Text("Serial: \(serialNumber)")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }

                if !device.storages.isEmpty {
                    ForEach(device.storages, id: \.id) { storage in
                        Text("\(storage.name) • \(bytes(storage.freeBytes)) free of \(bytes(storage.capacityBytes)) • ID \(storageID(storage.id))")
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
                    HStack {
                        Label(
                            domainController.isRegistered(device)
                                ? "Available in Finder"
                                : "Preparing Finder Location…",
                            systemImage: domainController.isRegistered(device)
                                ? "checkmark.circle.fill"
                                : "arrow.triangle.2.circlepath"
                        )
                        .font(.caption)
                        .foregroundStyle(domainController.isRegistered(device) ? .green : .secondary)

                        if domainController.isRegistered(device) {
                            let isResetting = domainController.isResetting(device)
                            Button(isResetting ? "Resetting…" : "Reset Finder") {
                                Task { await domainController.resetFinderDomain(for: device) }
                            }
                            .controlSize(.small)
                            .disabled(isResetting)
                            .help("Discard Finder's local replica and recreate this phone Location")
                        }
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 6)
    }

    private var transferProgressSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("Finder's copy sheet reads “Preparing to copy” for the whole download and never fills a bar. Copying onto a phone is worse: Finder finishes and closes its sheet before the file has started moving over USB. The Transfers window shows the real byte counts in both directions: it opens on its own when a copy starts and closes once it finishes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Open Transfers Window") {
                    transferWindow.showOnRequest()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Copy progress", systemImage: "arrow.down.circle")
        }
    }

    private var fixtureSection: some View {
        GroupBox("Development File Provider fixtures") {
            VStack(spacing: 0) {
                Label(domainController.statusMessage, systemImage: fixtureStatusSymbol)
                    .foregroundStyle(fixtureStatusColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 6)

                if let errorMessage = domainController.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                ForEach(domainController.devices) { device in
                    fixtureRow(device)
                    if device.id != domainController.devices.last?.id {
                        Divider()
                    }
                }

                HStack {
                    Button("Connect All") {
                        Task { await domainController.connectAll() }
                    }
                    Button("Remove All", role: .destructive) {
                        Task { await domainController.removeAll() }
                    }
                    Button("Reset All") {
                        Task { await domainController.resetAll() }
                    }
                    .help("Remove and recreate both fake File Provider domains")
                    Spacer()
                    if domainController.isWorking {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.top, 8)
                .disabled(domainController.isWorking)
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func fixtureRow(_ device: FakeDeviceDescriptor) -> some View {
        let isRegistered = domainController.isRegistered(device)

        HStack(spacing: 10) {
            Image(systemName: isRegistered ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isRegistered ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName)
                Text(device.domainIdentifierRawValue)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(isRegistered ? "Disconnect" : "Connect") {
                Task { await domainController.setConnected(!isRegistered, for: device) }
            }
            .disabled(domainController.isWorking)
        }
        .padding(.vertical, 7)
    }

    private var finderSection: some View {
        GroupBox("Verify devices in Finder") {
            Text("Each ready Android device should appear as its own Finder Location using the device model as its name. Open folders to enumerate the phone over MTP, then open a file to download and materialize it locally. Copying a file in, making a folder, renaming, and deleting all write straight to the phone — there is no trash on the device, so a delete is immediate. The development fixtures remain separate Locations when connected.")
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        }
    }

    private var fixtureStatusSymbol: String {
        if domainController.isWorking { return "arrow.triangle.2.circlepath" }
        return domainController.hasRegisteredDevices ? "checkmark.circle.fill" : "minus.circle"
    }

    private var fixtureStatusColor: Color {
        if domainController.errorMessage != nil { return .red }
        return domainController.hasRegisteredDevices ? .green : .secondary
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    private func hex(_ value: UInt16) -> String {
        String(format: "%04x", value)
    }

    private func storageID(_ value: UInt32) -> String {
        String(format: "%08x", value)
    }
}
