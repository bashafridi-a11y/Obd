import CoreLocation
import GeoReelCore

/// CoreLocation fixes via `CLLocationUpdate.liveUpdates`, kept running in the background by a
/// `CLBackgroundActivitySession` for as long as the stream is consumed.
///
/// Start it while the app is in the foreground (the session can only begin there). It needs
/// "Always" authorization, which `PermissionsManager` asks for, and `UIBackgroundModes: location`.
struct LiveLocationProvider: LocationProvider {
    func fixes(for mode: TripMode) -> AsyncStream<ReceivedFix> {
        let configuration: CLLocationUpdate.LiveConfiguration = switch mode {
        case .driving: .automotiveNavigation
        case .cycling: .otherNavigation
        case .walking: .fitness
        }
        return AsyncStream { continuation in
            let task = Task {
                // Created and released inside this task so the non-Sendable session never crosses
                // an isolation boundary.
                let session = CLBackgroundActivitySession()
                defer { session.invalidate() }
                do {
                    for try await update in CLLocationUpdate.liveUpdates(configuration) {
                        if Task.isCancelled { break }
                        guard let location = update.location else { continue }
                        continuation.yield(ReceivedFix(sample: RouteSample(location), receivedAt: .now))
                    }
                } catch {
                    // The stream ends; the recorder saves what it has.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
