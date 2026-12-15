import SwiftUI
import SwiftData
import GeoReelCore

@main
struct GeoReelApp: App {
    @State private var appState = AppState()
    @State private var permissions = PermissionsManager()
    @State private var tracking: LocationTrackingService
    private let container: ModelContainer

    init() {
        do {
            container = try GeoReelSchema.makeContainer()
        } catch {
            fatalError("GeoReel could not open its store: \(error)")
        }
        _tracking = State(initialValue: LocationTrackingService(container: container, provider: Self.makeLocationProvider()))
    }

    /// Set the scheme environment variable `GEOREEL_REPLAY=1` (DEBUG builds) to record the simulated
    /// Trail Ridge Road drive instead of real GPS, 5 fixes a second.
    private static func makeLocationProvider() -> any LocationProvider {
        #if DEBUG
        if ProcessInfo.processInfo.environment["GEOREEL_REPLAY"] == "1" {
            return ReplayLocationProvider(samples: SimulatedTripGenerator.trailRidgeRoad().samples, interval: .milliseconds(200))
        }
        #endif
        return LiveLocationProvider()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appState)
                .environment(permissions)
                .environment(tracking)
        }
        .modelContainer(container)
    }
}
