import SwiftUI
import OBDUI

@main
struct OBDApp: App {
    var body: some Scene {
        WindowGroup {
            RootView(model: .shared)
        }
    }
}
