import Foundation

/// Altitude against distance travelled, resampled to evenly spaced points: the data behind the
/// elevation chart and the reel's animated profile overlay.
public struct ElevationProfile: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        /// Meters from the start.
        public var distance: Double
        public var altitude: Double
        /// When the traveller passed this point.
        public var timestamp: Date
    }

    public let points: [Point]

    /// - Parameter pointCount: evenly spaced by distance, endpoints included. Stops add no points
    ///   (distance doesn't advance), which is what a profile should show.
    public init(samples: [RouteSample], pointCount: Int = 300) {
        let timeline = RouteTimeline(samples: samples)
        guard let first = timeline.samples.first else { points = []; return }
        guard timeline.totalDistance > 0, pointCount >= 2 else {
            points = [Point(distance: 0, altitude: first.altitude, timestamp: first.timestamp)]
            return
        }
        points = (0..<pointCount).map { i in
            let fraction = Double(i) / Double(pointCount - 1)
            let position = timeline.position(atDistanceFraction: fraction)!
            let a = timeline.samples[position.segmentIndex]
            let b = timeline.samples[min(position.segmentIndex + 1, timeline.samples.count - 1)]
            let time = a.timestamp + b.timestamp.timeIntervalSince(a.timestamp) * position.fraction
            return Point(distance: position.distanceAlongRoute, altitude: position.altitude, timestamp: time)
        }
    }

    public var totalDistance: Double { points.last?.distance ?? 0 }
    public var minAltitude: Double? { points.map(\.altitude).min() }
    public var maxAltitude: Double? { points.map(\.altitude).max() }

    /// Linearly interpolated altitude at a distance (clamped to the profile).
    public func altitude(atDistance distance: Double) -> Double? {
        guard let first = points.first, let last = points.last else { return nil }
        if distance <= first.distance { return first.altitude }
        if distance >= last.distance { return last.altitude }
        var lo = 0, hi = points.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if points[mid].distance <= distance { lo = mid } else { hi = mid }
        }
        let a = points[lo], b = points[hi]
        let span = b.distance - a.distance
        return span > 0 ? a.altitude + (b.altitude - a.altitude) * (distance - a.distance) / span : a.altitude
    }
}
