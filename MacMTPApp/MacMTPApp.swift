import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // This scene supplies the SwiftUI application lifecycle but creates no
        // window at launch. AppDelegate opens the real main window itself, so
        // this empty scene never gets a chance to flash one of its own first.
        Settings {
            EmptyView()
        }
        .commands {
            // Startup preferences live in the main window; do not advertise
            // the empty lifecycle-only Settings scene in the application menu.
            CommandGroup(replacing: .appSettings) { }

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
