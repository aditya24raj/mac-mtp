import AppKit
import SwiftUI

/// The main window: a grouped `Form`, with connected devices on top of the
/// app's own settings.
///
/// This replaced a hand-built card layout. The cards approximated what
/// `.formStyle(.grouped)` already draws — inset, radius, row separators — but
/// a few points off in every dimension, frozen at whatever looked right the
/// day they were measured, and unable to follow macOS. The system's own
/// grouping is both more familiar and less work to keep correct.
struct ContentView: View {
    @ObservedObject var discoveryController: MTPDeviceDiscoveryController
    @ObservedObject var fileSystemController: FileSystemController
    @ObservedObject var launchAtLoginController: LaunchAtLoginController
    let showDiagnostics: () -> Void

    /// Tracks a scan the user asked for, which is not the same thing as
    /// `discoveryController.isScanning`. That flag also turns over on every
    /// background reconcile — once a second while a device is mounted — so
    /// driving a spinner from it flickers. This only follows the button.
    @State private var isUserScanning = false

    var body: some View {
        Group {
            // Without the extension nothing can mount, so a device list and a
            // login-item row underneath would be decoration around the only
            // thing worth doing. The blocked state takes the whole window.
            if fileSystemController.extensionState.needsAttention {
                extensionBlocker
            } else if hasNoDevice {
                emptyState
            } else {
                form
            }
        }
        // The hosting controller sizes the window from this view's ideal
        // size. Without a stated ideal width that comes from the content, so
        // the window jumped between 490 and 655 points as sections appeared.
        // Pinning the ideal leaves height as the only thing that varies.
        .frame(minWidth: 520, idealWidth: 580, maxWidth: .infinity)
    }

    private var hasNoDevice: Bool {
        discoveryController.errorMessage == nil && discoveryController.devices.isEmpty
    }

    /// Nothing plugged in. This sits outside the form because a grouped form
    /// draws a box behind every row, `listRowBackground` notwithstanding, and
    /// a box here would suggest a list with something in it.
    private var emptyState: some View {
        VStack(spacing: 0) {
            NoDeviceView(isScanning: isUserScanning, scan: scanForDevices)

            if launchAtLoginController.needsAttention {
                Form {
                    StartupSection(controller: launchAtLoginController)
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var form: some View {
        Form {
            devicesSection

            // Setup is a once-per-installation affair, so in the steady state
            // this window is only the devices section. Startup earns its place
            // back while the login item is off; the extension does not appear
            // here at all, because when it needs attention it owns the window.
            if launchAtLoginController.needsAttention {
                StartupSection(controller: launchAtLoginController)
            }
        }
        .formStyle(.grouped)
        // A grouped form stops right under its last footer, which reads as
        // cramped against the bottom of a window this short.
        .contentMargins(.bottom, 14, for: .scrollContent)
    }

    /// The whole window, when macOS will not let anything mount.
    private var extensionBlocker: some View {
        ContentUnavailableView {
            Label {
                Text(extensionHeadline)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } description: {
            // The suggestion replaces the state message rather than following
            // it: "installed but disabled in System Settings" only restates
            // the headline above it.
            Text(fileSystemController.extensionState.recoverySuggestion
                 ?? fileSystemController.extensionState.message)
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
        .frame(minHeight: 320)
    }

    private var extensionHeadline: String {
        switch fileSystemController.extensionState {
        case .disabled: "Extension Is Turned Off"
        case .notInstalled: "Extension Is Not Installed"
        case .failed: "Could Not Check the Extension"
        case .checking, .enabled: "File System Extension"
        }
    }

    // MARK: - Devices

    @ViewBuilder
    private var devicesSection: some View {
        Section {
            if let errorMessage = discoveryController.errorMessage {
                Label {
                    Text(errorMessage)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 8) {
                    Button("Try Again", action: scanForDevices)
                        .disabled(isUserScanning)

                    if isUserScanning {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("Report a Problem…", action: showDiagnostics)
                    Spacer()
                }
            } else {
                ForEach(discoveryController.devices) { device in
                    DeviceRow(
                        device: device,
                        state: mountState(for: device),
                        operationError: fileSystemController.operationErrors[device.stableID],
                        canMount: canMountOrEject(device, state: mountState(for: device)),
                        open: { fileSystemController.openFinder() },
                        mount: { fileSystemController.mount(device) },
                        eject: { fileSystemController.unmount(device) }
                    )
                }
            }
        } footer: {
            Text(devicesFooter)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var devicesFooter: String {
        if discoveryController.errorMessage != nil {
            return "Discovery could not open the USB subsystem. Collecting diagnostics records what libmtp reported."
        }
        return "Devices are mounted read-only. Ejecting here is the same as ejecting in Finder."
    }

    // MARK: - State

    private func scanForDevices() {
        guard !isUserScanning else { return }
        isUserScanning = true
        Task {
            let start = ContinuousClock.now
            await discoveryController.refresh()

            // A scan can return almost immediately — `refresh()` returns at
            // once if one is already in flight — and a spinner that appears
            // and vanishes within a frame reads as a glitch rather than as
            // progress. Hold it long enough to be seen.
            let elapsed = ContinuousClock.now - start
            if elapsed < Self.minimumScanFeedback {
                try? await Task.sleep(for: Self.minimumScanFeedback - elapsed)
            }

            isUserScanning = false
        }
    }

    private static let minimumScanFeedback = Duration.milliseconds(500)

    private func canMountOrEject(_ device: MTPDeviceDescriptor?, state: DeviceMountState) -> Bool {
        guard let device else { return false }
        if state.isBusy { return false }
        if state.isMounted { return true }
        return device.availability == .ready
            && fileSystemController.extensionState == .enabled
            && !discoveryController.isScanning
    }

    private func mountState(for device: MTPDeviceDescriptor) -> DeviceMountState {
        fileSystemController.mountStates[device.stableID] ?? .unmounted
    }
}

// MARK: - Empty state

/// What the devices section shows with nothing plugged in: the one thing to do
/// next, centred, rather than a list with a placeholder row in it.
private struct NoDeviceView: View {
    let isScanning: Bool
    let scan: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "cable.connector")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text("No Device Connected")
                    .font(.headline)

                Text("Connect a device over USB, unlock it, then choose File Transfer in its USB settings.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 340)
            }

            // The only moment a manual scan helps: something is plugged in but
            // discovery has not seen it. Everywhere else the hotplug watcher
            // and the timed reconcile have it covered, which is why this is
            // not a permanent toolbar button.
            Button("Scan Again", action: scan)
                .buttonStyle(.borderedProminent)
                .disabled(isScanning)
                // Overlaid so the centred button does not shift sideways when
                // the spinner comes and goes.
                .overlay(alignment: .trailing) {
                    if isScanning {
                        ProgressView()
                            .controlSize(.small)
                            .offset(x: 26)
                    }
                }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

// MARK: - Device row

/// One device: what it is on the left, what you can do about it on the right.
private struct DeviceRow: View {
    let device: MTPDeviceDescriptor
    let state: DeviceMountState
    let operationError: String?
    let canMount: Bool
    let open: () -> Void
    let mount: () -> Void
    let eject: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "smartphone")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 30)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName)
                    .font(.headline)
                    .lineLimit(1)

                status

                // A problem is the only thing worth reading on its row.
                if !subtitle.isProblem {
                    ForEach(measuredStorages, id: \.id) { storage in
                        StorageGauge(
                            storage: storage,
                            // A single storage is described by the status line.
                            showsCaption: measuredStorages.count > 1
                        )
                        // Fixed, or the bar would change length as the
                        // buttons beside it come and go.
                        .frame(maxWidth: 300)
                        .padding(.top, 5)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actions
                .fixedSize()
        }
        .padding(.vertical, 6)
    }

    /// Some devices report no capacity, and a gauge of nothing would read as
    /// a full or an empty phone.
    private var measuredStorages: [MTPStorageDescriptor] {
        device.storages.filter { $0.capacityBytes > 0 }
    }

    /// Problems wrap instead of truncating: they say what to do next, so the
    /// end of the sentence matters as much as the start. Only the symbol is
    /// coloured, which keeps a two-line message readable.
    private var status: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if subtitle.isProblem {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Problem")
            }

            Text(statusText)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .font(.callout)
        // The mount point is mostly a serial number, so it is a tooltip
        // rather than the row's second line.
        .help(state.mountURL?.path ?? "")
    }

    /// Folds the free space of a lone storage into the status, so the gauge
    /// under it needs no caption of its own.
    private var statusText: String {
        guard !subtitle.isProblem, !state.isBusy, measuredStorages.count == 1 else { return subtitle.text }
        return "\(subtitle.text) · \(measuredStorages[0].freeSpaceSummary)"
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 8) {
            if state.isBusy {
                ProgressView()
                    .controlSize(.small)
            } else if state.isMounted {
                Button("Open Finder", action: open)

                Button(action: eject) {
                    Image(systemName: "eject.fill")
                }
                .accessibilityLabel("Eject \(device.displayName)")
                .help("Eject \(device.displayName)")
            } else if device.availability == .ready {
                // Nothing to offer for a device that cannot be opened: its
                // status says what to do, and the button returns by itself
                // once a rescan finds the device ready.
                Button("Mount", action: mount)
                    .disabled(!canMount)
                    .help("Mount this device read-only")
            }
        }
    }

    private var subtitle: (text: String, isProblem: Bool) {
        if let operationError {
            return (operationError, true)
        }
        switch state {
        case .mounted:
            return ("Mounted", false)
        case .failed(let message):
            return (message, true)
        case .mounting:
            return ("Mounting…", false)
        case .unmounting:
            return ("Ejecting…", false)
        case .unmounted:
            if device.availability == .ready {
                return ("Ready to mount", false)
            }
            return (device.statusDetail ?? "Unavailable", true)
        }
    }
}

/// How full one storage is, as the device last reported it.
private struct StorageGauge: View {
    let storage: MTPStorageDescriptor
    let showsCaption: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if showsCaption {
                HStack {
                    Text(storage.name)
                        .lineLimit(1)
                    Spacer()
                    Text(storage.freeSpaceSummary)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            GeometryReader { geometry in
                Capsule()
                    .fill(.quaternary)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: geometry.size.width * storage.usedFraction)
                    }
                    .clipShape(.capsule)
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
    }
}

private extension MTPStorageDescriptor {
    /// Clamped because the figure comes from the device, and free space above
    /// capacity would otherwise underflow.
    var usedFraction: Double {
        guard capacityBytes > 0 else { return 0 }
        return 1 - Double(min(freeBytes, capacityBytes)) / Double(capacityBytes)
    }

    var freeSpaceSummary: String {
        let free = Int64(clamping: min(freeBytes, capacityBytes))
        let total = Int64(clamping: capacityBytes)
        return "\(free.formatted(.byteCount(style: .file))) free of \(total.formatted(.byteCount(style: .file)))"
    }
}

// MARK: - Shared settings sections

/// Whether the app starts with the user's session.
struct StartupSection: View {
    @ObservedObject var controller: LaunchAtLoginController

    var body: some View {
        Section {
            LabeledContent("Open at login") {
                HStack(spacing: 8) {
                    Text(controller.needsAttention ? "Off" : "On")
                        .foregroundStyle(.secondary)

                    // There is deliberately no switch here: turning the login
                    // item off is the user's to do in System Settings, and
                    // `register()` cannot undo it.
                    if controller.canEnable {
                        Button("Turn On") {
                            controller.enableAtLogin()
                        }
                        .disabled(controller.isChanging)
                    }

                    Button("Login Items…") {
                        controller.openSystemSettings()
                    }

                    if controller.isChanging {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }

            if let errorMessage = controller.errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if !controller.canEnable {
                    HStack {
                        Button("Try Again") {
                            controller.retryRegistration()
                        }
                        .disabled(controller.isChanging)
                        Spacer()
                    }
                }
            }
        } header: {
            Text("Startup")
        } footer: {
            Text(controller.statusMessage)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Whether macOS will let the file system module mount anything.
struct FileSystemExtensionSection: View {
    @ObservedObject var controller: FileSystemController

    var body: some View {
        Section {
            Label {
                Text(controller.extensionState.message)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: controller.extensionState.needsAttention
                      ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(controller.extensionState.needsAttention
                                     ? Color.orange : Color.green)
            }

            HStack(spacing: 8) {
                Button("Open Settings…") {
                    controller.openFileSystemExtensionSettings()
                }
                Button("Check Again") {
                    Task { await controller.refresh() }
                }
                Spacer()
            }
        } header: {
            Text("File System Extension")
        } footer: {
            Text("Mac MTP mounts devices read-only. macOS must have the extension enabled before any device can be mounted.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Version and a way to report a problem.
struct AboutSection: View {
    let showDiagnostics: () -> Void

    var body: some View {
        Section {
            LabeledContent("Version", value: Self.versionString)

            HStack {
                Button("Report a Problem…", action: showDiagnostics)
                Spacer()
            }
        }
    }

    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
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
