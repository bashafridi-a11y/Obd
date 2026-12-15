import Foundation

/// Running trip numbers, updated one smoothed fix at a time.
///
/// Distance is measured between Kalman estimates, only while moving, and in steps of at least
/// `minimumDistanceStep`: summing every 1 Hz estimate lets the residual sideways jitter zig-zag
/// the path several percent longer, and jitter while parked adds phantom meters. Altitude is exponentially smoothed before the elevation hysteresis.
public struct LiveTripStatistics: Sendable {
    /// Below this speed (m/s) the traveller counts as stationary.
    public var movingSpeedThreshold = RouteStatistics.movingSpeedThreshold
    /// Kalman speed is noisier than Doppler speed; it needs a wider margin.
    public var movingSmoothedSpeedThreshold = 1.0
    public var minimumDistanceStep = 10.0
    public var elevationNoiseThreshold = 3.0
    public var altitudeSmoothing = 0.3

    public private(set) var distanceMeters = 0.0
    public private(set) var elevationGainMeters = 0.0
    public private(set) var elevationLossMeters = 0.0
    public private(set) var movingTime = 0.0
    public private(set) var maxSpeed = 0.0
    public private(set) var currentSpeed = 0.0
    public private(set) var isMoving = false
    public private(set) var minAltitude: Double?
    public private(set) var maxAltitude: Double?
    public private(set) var firstTimestamp: Date?
    public private(set) var lastTimestamp: Date?

    /// Where the last counted distance step ended.
    private var distanceAnchor: GeoCoordinate?
    private var smoothedAltitude: Double?
    private var elevationReference: Double?

    public init() {}

    public var duration: TimeInterval {
        guard let first = firstTimestamp, let last = lastTimestamp else { return 0 }
        return last.timeIntervalSince(first)
    }

    public var statistics: RouteStatistics {
        RouteStatistics(distanceMeters: distanceMeters, elevationGainMeters: elevationGainMeters,
                        elevationLossMeters: elevationLossMeters, duration: duration, movingTime: movingTime,
                        averageSpeed: duration > 0 ? distanceMeters / duration : 0, maxSpeed: maxSpeed,
                        minAltitude: minAltitude, maxAltitude: maxAltitude)
    }

    /// - Parameters:
    ///   - raw: the accepted fix (its Doppler `speed` is the best moving/stationary signal).
    ///   - estimate: the Kalman estimate for that fix.
    ///   - restart: true after a re-anchor; the gap is not counted as distance.
    public mutating func add(raw: RouteSample, estimate: KalmanFilter2D.Estimate, restart: Bool = false) {
        if firstTimestamp == nil { firstTimestamp = raw.timestamp }
        let previousTimestamp = lastTimestamp
        lastTimestamp = raw.timestamp

        let reported = raw.speed >= 0 ? raw.speed : nil
        currentSpeed = reported ?? estimate.speed
        isMoving = reported.map { $0 >= movingSpeedThreshold } ?? (estimate.speed >= movingSmoothedSpeedThreshold)
        if isMoving {
            maxSpeed = max(maxSpeed, currentSpeed)
            // Gaps over a minute (re-anchors, signal loss) aren't credited as moving time.
            if let previous = previousTimestamp, !restart {
                let dt = raw.timestamp.timeIntervalSince(previous)
                if dt > 0, dt <= 60 { movingTime += dt }
            }
        }

        if let anchor = distanceAnchor, isMoving, !restart {
            let step = GeoMath.distance(from: anchor, to: estimate.coordinate)
            if step >= minimumDistanceStep {
                distanceMeters += step
                distanceAnchor = estimate.coordinate
            }
        } else {
            distanceAnchor = estimate.coordinate
        }

        let altitude = restart ? raw.altitude
            : smoothedAltitude.map { $0 + altitudeSmoothing * (raw.altitude - $0) } ?? raw.altitude
        smoothedAltitude = altitude
        if restart { elevationReference = altitude }
        minAltitude = min(minAltitude ?? altitude, altitude)
        maxAltitude = max(maxAltitude ?? altitude, altitude)
        if let reference = elevationReference {
            let delta = altitude - reference
            if delta >= elevationNoiseThreshold {
                elevationGainMeters += delta; elevationReference = altitude
            } else if -delta >= elevationNoiseThreshold {
                elevationLossMeters -= delta; elevationReference = altitude
            }
        } else {
            elevationReference = altitude
        }
    }
}
