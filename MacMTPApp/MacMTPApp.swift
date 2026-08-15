import SwiftUI

@main
@MainActor
struct MacMTPApp: App {
    @StateObject private var domainController = DeviceDomainController()

    var body: some Scene {
        WindowGroup {
            ContentView(domainController: domainController)
                .task {
                    await domainController.registerAutomatically()
                }
        }
    }
}
