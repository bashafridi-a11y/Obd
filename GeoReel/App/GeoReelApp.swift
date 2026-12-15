import SwiftUI
import SwiftData

@main
struct GeoReelApp: App {
    @State private var appState = AppState()
    @State private var permissions = PermissionsManager()
    private let container: ModelContainer

    init() {
        do {
            container = try GeoReelSchema.makeContainer()
        } catch {
            fatalError("GeoReel could not open its store: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appState)
                .environment(permissions)
        }
        .modelContainer(container)
    }
}
