import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // This scene supplies the SwiftUI application lifecycle but creates no
        // window at launch. The delegate owns every real window lazily, so a
        // login launch has no window to hide and cannot flash one on screen.
        Settings {
            EmptyView()
        }
        .commands {
            // Startup preferences live in the main window; do not advertise
            // the empty lifecycle-only Settings scene in the application menu.
            CommandGroup(replacing: .appSettings) { }

            CommandGroup(after: .windowArrangement) {
                Button("Transfers") {
                    appDelegate.showTransfers()
                }
            }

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
