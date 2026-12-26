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

/// The app's own preferences.
///
/// These sections are also shown in the main window, which is the same grouped
/// form with a devices section on top. They are defined once here and used in
/// both places so the two cannot drift apart.
struct SettingsView: View {
    @ObservedObject var launchAtLoginController: LaunchAtLoginController
    @ObservedObject var fileSystemController: FileSystemController
    let showDiagnostics: () -> Void

    var body: some View {
        Form {
            StartupSection(controller: launchAtLoginController)
            FileSystemExtensionSection(controller: fileSystemController)
            AboutSection(showDiagnostics: showDiagnostics)
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .frame(minHeight: 380)
    }
}
