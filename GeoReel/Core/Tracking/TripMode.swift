import Foundation

/// How the trip is travelled; tunes location updates, filtering and smoothing.
public enum TripMode: String, Codable, CaseIterable, Sendable {
    case driving
    case cycling
    case walking

    /// Fixes closer than this to the last accepted one are dropped (saves storage and battery on
    /// foot or bike; a car moving that little is stopped and the stop detector wants those fixes).
    public var minimumDistanceMeters: Double { self == .driving ? 0 : 5 }

    /// Standard deviation of unmodelled acceleration (m/s²) for the constant-velocity Kalman filter.
    /// Lower smooths more but lags more in turns; tuned on the noisy 1 Hz fixture (see
    /// `TripRecordingPipelineTests`).
    public var accelerationNoise: Double {
        switch self {
        case .driving: 1.5
        case .cycling: 1.0
        case .walking: 0.7
        }
    }

    /// Distance accumulates in straight steps at least this long between smoothed positions. Longer
    /// steps cancel more jitter but cut corners; chord error is negligible at these lengths.
    public var distanceStepMeters: Double {
        switch self {
        case .driving: 20
        case .cycling: 15
        case .walking: 10
        }
    }
}

/// A fix as delivered, with the time the app received it (to spot stale, cached fixes).
public struct ReceivedFix: Sendable, Equatable {
    public var sample: RouteSample
    public var receivedAt: Date

    public init(sample: RouteSample, receivedAt: Date) {
        self.sample = sample
        self.receivedAt = receivedAt
    }
}

/// Source of location fixes. The app uses CoreLocation; tests and the Simulator use a replay.
/// The stream ends when the source is exhausted or the consuming task is cancelled.
public protocol LocationProvider: Sendable {
    func fixes(for mode: TripMode) -> AsyncStream<ReceivedFix>
}

/// Replays recorded samples; each is "received" at its own timestamp, so none are stale.
public struct ReplayLocationProvider: LocationProvider {
    public var samples: [RouteSample]
    /// Real time between fixes; nil replays as fast as the consumer reads.
    public var interval: Duration?

    public init(samples: [RouteSample], interval: Duration? = nil) {
        self.samples = samples
        self.interval = interval
    }

    public func fixes(for mode: TripMode) -> AsyncStream<ReceivedFix> {
        let samples = samples, interval = interval
        return AsyncStream { continuation in
            let task = Task {
                for sample in samples {
                    if let interval {
                        do { try await Task.sleep(for: interval) } catch { break }
                    }
                    if Task.isCancelled { break }
                    continuation.yield(ReceivedFix(sample: sample, receivedAt: sample.timestamp))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
