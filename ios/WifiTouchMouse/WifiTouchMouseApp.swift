import AppIntents
import SwiftUI

@main
struct WifiTouchMouseApp: App {
    init() {
        WifiTouchMouseShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
