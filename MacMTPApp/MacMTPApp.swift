import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // This scene supplies the SwiftUI application lifecycle and the
        // Settings window, but creates no window at launch. The delegate owns
        // every real window lazily, so a login launch has no window to hide and
        // cannot flash one on screen.
        Settings {
            SettingsView(
                launchAtLoginController: appDelegate.launchAtLoginController,
                fileSystemController: appDelegate.fileSystemController,
                showDiagnostics: { appDelegate.showDiagnostics() }
            )
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Collect Diagnostics…") {
                    appDelegate.showDiagnostics()
                }

                Button("Acknowledgements…") {
                    appDelegate.showAcknowledgements()
                }
            }
        }
    }
}

/// The app's own preferences, in System Settings' grouped form.
///
/// Startup and extension state used to be two permanent boxes in the main
/// window, competing with the device list for the same vertical space. They are
/// touched about once per installation, so they belong here; the main window
/// only promotes the extension back into view when it actually blocks mounting.
struct SettingsView: View {
    @ObservedObject var launchAtLoginController: LaunchAtLoginController
    @ObservedObject var fileSystemController: FileSystemController
    let showDiagnostics: () -> Void

    var body: some View {
        Form {
            Section {
                LabeledContent("Open at login") {
                    HStack(spacing: 8) {
                        Text(launchAtLoginController.needsAttention ? "Off" : "On")
                            .foregroundStyle(.secondary)

                        // There is deliberately no switch here: turning the
                        // login item off is the user's to do in System
                        // Settings, and `register()` cannot undo it.
                        if launchAtLoginController.canEnable {
                            Button("Turn On") {
                                launchAtLoginController.enableAtLogin()
                            }
                            .disabled(launchAtLoginController.isChanging)
                        }

                        Button("Login Items…") {
                            launchAtLoginController.openSystemSettings()
                        }

                        if launchAtLoginController.isChanging {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }

                if let errorMessage = launchAtLoginController.errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if !launchAtLoginController.canEnable {
                        HStack {
                            Button("Try Again") {
                                launchAtLoginController.retryRegistration()
                            }
                            .disabled(launchAtLoginController.isChanging)
                            Spacer()
                        }
                    }
                }
            } header: {
                Text("Startup")
            } footer: {
                Text(launchAtLoginController.statusMessage)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Label {
                    Text(fileSystemController.extensionState.message)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: extensionSymbol)
                        .foregroundStyle(
                            fileSystemController.extensionState.needsAttention
                                ? Color.orange : Color.green
                        )
                }

                HStack(spacing: 8) {
                    Button("Open Settings…") {
                        fileSystemController.openFileSystemExtensionSettings()
                    }
                    Button("Check Again") {
                        Task { await fileSystemController.refresh() }
                    }
                    Spacer()
                }
            } header: {
                Text("File System Extension")
            } footer: {
                Text("Mac MTP mounts devices read-only. macOS must have the extension enabled before any device can be mounted.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                LabeledContent("Version", value: Self.versionString)

                HStack {
                    Button("Report a Problem…", action: showDiagnostics)
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .frame(minHeight: 380)
    }

    private var extensionSymbol: String {
        fileSystemController.extensionState.needsAttention
            ? "exclamationmark.triangle.fill"
            : "checkmark.circle.fill"
    }

    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }
}
