import SwiftUI

struct ContentView: View {
    @ObservedObject var domainController: DeviceDomainController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)

                VStack(alignment: .leading, spacing: 2) {
                    Text("mac-mtp")
                        .font(.title2.bold())
                    Text("Multi-device File Provider experiment")
                        .foregroundStyle(.secondary)
                }
            }

            Label(domainController.statusMessage, systemImage: statusSymbol)
                .foregroundStyle(statusColor)

            if let errorMessage = domainController.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            GroupBox("Simulated connected devices") {
                VStack(spacing: 0) {
                    ForEach(domainController.devices) { device in
                        deviceRow(device)
                        if device.id != domainController.devices.last?.id {
                            Divider()
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }

            GroupBox("Verify in Finder") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Finder should show Pixel and Samsung Galaxy S24 as separate Locations, each with its own Internal Storage tree.")
                    Text("If they are missing, enable mac-mtp under System Settings → General → Login Items & Extensions → File Providers, then click Reset All.")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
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
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .disabled(domainController.isWorking)

            Text("Device identities are stable and independent from display names. The same design will accept descriptors from USB/libmtp discovery later.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(width: 620)
    }

    @ViewBuilder
    private func deviceRow(_ device: FakeDeviceDescriptor) -> some View {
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
                Task {
                    await domainController.setConnected(!isRegistered, for: device)
                }
            }
            .disabled(domainController.isWorking)
        }
        .padding(.vertical, 9)
    }

    private var statusSymbol: String {
        if domainController.isWorking {
            return "arrow.triangle.2.circlepath"
        }
        return domainController.hasRegisteredDevices ? "checkmark.circle.fill" : "minus.circle"
    }

    private var statusColor: Color {
        if domainController.errorMessage != nil {
            return .red
        }
        return domainController.hasRegisteredDevices ? .green : .secondary
    }
}
