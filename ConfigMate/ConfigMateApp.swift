import Foundation
import SwiftUI

@main
struct ConfigMateApp: App {
    @StateObject private var state = AppState()

    init() {
        // Hidden verification modes, used over SSH where no GUI is available.
        // They run against a temporary fake home (--self-test) or read-only
        // against the real home (--scan-only), then exit before any window opens.
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") {
            Foundation.exit(SelfTest.run())
        }
        if arguments.contains("--scan-only") {
            Foundation.exit(SelfTest.scanOnly())
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(state: state)
        }
        Settings {
            SettingsView(state: state)
        }
    }
}
