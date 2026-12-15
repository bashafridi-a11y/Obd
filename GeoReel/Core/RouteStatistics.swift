import Foundation

/// Aggregate trip numbers derived from route samples (sorted by time internally).
public struct RouteStatistics: Equatable, Sendable {
    public var distanceMeters: Double
    public var elevationGainMeters: Double
    public var elevationLossMeters: Double
    public var duration: TimeInterval
    /// Time spent moving (at or above `movingSpeedThreshold`); stops excluded.
    public var movingTime: TimeInterval
    /// Distance over elapsed time, stops included, in m/s.
    public var averageSpeed: Double
    /// Highest reported speed, or the highest segment speed when no fix reports one, in m/s.
    public var maxSpeed: Double
    public var minAltitude: Double?
    public var maxAltitude: Double?

    public static let empty = RouteStatistics(samples: [])

    /// m/s; slower than this counts as stopped.
    public static let movingSpeedThreshold = 0.5

    /// Distance over moving time, in m/s: the pace while actually travelling.
    public var movingAverageSpeed: Double { movingTime > 0 ? distanceMeters / movingTime : 0 }

    public init(distanceMeters: Double, elevationGainMeters: Double, elevationLossMeters: Double,
                duration: TimeInterval, movingTime: TimeInterval, averageSpeed: Double, maxSpeed: Double,
                minAltitude: Double?, maxAltitude: Double?) {
        self.distanceMeters = distanceMeters
        self.elevationGainMeters = elevationGainMeters
        self.elevationLossMeters = elevationLossMeters
        self.duration = duration
        self.movingTime = movingTime
        self.averageSpeed = averageSpeed
        self.maxSpeed = maxSpeed
        self.minAltitude = minAltitude
        self.maxAltitude = maxAltitude
    }

    /// - Parameter elevationNoiseThreshold: GPS altitude jitters by several meters; a climb or
    ///   descent only counts once it exceeds this hysteresis band, so noise doesn't inflate gain.
    public init(samples unsorted: [RouteSample], elevationNoiseThreshold: Double = 3) {
        let samples = unsorted.sorted { $0.timestamp < $1.timestamp }
        distanceMeters = GeoMath.pathLength(samples.map(\.coordinate))
        duration = samples.count > 1 ? samples[samples.count - 1].timestamp.timeIntervalSince(samples[0].timestamp) : 0
        averageSpeed = duration > 0 ? distanceMeters / duration : 0
        minAltitude = samples.map(\.altitude).min()
        maxAltitude = samples.map(\.altitude).max()

        var gain = 0.0, loss = 0.0
        if var reference = samples.first?.altitude {
            for sample in samples.dropFirst() {
                let delta = sample.altitude - reference
                if delta >= elevationNoiseThreshold {
                    gain += delta; reference = sample.altitude
                } else if -delta >= elevationNoiseThreshold {
                    loss -= delta; reference = sample.altitude
                }
            }
        }
        elevationGainMeters = gain
        elevationLossMeters = loss

        // A segment is moving when its speed (both fixes' Doppler speeds when available, otherwise
        // distance over time) reaches the threshold.
        var moving = 0.0
        for i in samples.indices.dropFirst() {
            let a = samples[i - 1], b = samples[i]
            let dt = b.timestamp.timeIntervalSince(a.timestamp)
            guard dt > 0 else { continue }
            let speed = a.speed >= 0 && b.speed >= 0
                ? (a.speed + b.speed) / 2
                : GeoMath.distance(from: a.coordinate, to: b.coordinate) / dt
            if speed >= Self.movingSpeedThreshold { moving += dt }
        }
        movingTime = moving

        let reported = samples.map(\.speed).filter { $0 >= 0 }
        if let maxReported = reported.max() {
            maxSpeed = maxReported
        } else {
            var best = 0.0
            for i in samples.indices.dropFirst() {
                let dt = samples[i].timestamp.timeIntervalSince(samples[i - 1].timestamp)
                guard dt > 0 else { continue }
                best = max(best, GeoMath.distance(from: samples[i - 1].coordinate, to: samples[i].coordinate) / dt)
            }
            maxSpeed = best
        }
    }
}
