import Foundation

/// Where the traveller was at a moment in time.
public struct RoutePosition: Equatable, Sendable {
    public var coordinate: GeoCoordinate
    public var altitude: Double
    /// Index of the sample at or before the moment.
    public var segmentIndex: Int
    /// 0...1 progress between `segmentIndex` and the next sample.
    public var fraction: Double
    /// Meters travelled from the first sample.
    public var distanceAlongRoute: Double
    /// True when the moment fell before the first or after the last sample and was clamped.
    public var isClamped: Bool
}

/// Time-ordered route with lookups used by media matching (interpolate a photo's position from its
/// timestamp) and map rendering (camera position at a given progress).
public struct RouteTimeline: Sendable {
    public let samples: [RouteSample]
    /// `cumulativeDistances[i]` = meters from sample 0 to sample i.
    public let cumulativeDistances: [Double]

    public init(samples: [RouteSample]) {
        let sorted = samples.sorted { $0.timestamp < $1.timestamp }
        self.samples = sorted
        var cumulative = [Double]()
        cumulative.reserveCapacity(sorted.count)
        for i in sorted.indices {
            cumulative.append(i == 0 ? 0 : cumulative[i - 1] + GeoMath.distance(from: sorted[i - 1].coordinate, to: sorted[i].coordinate))
        }
        cumulativeDistances = cumulative
    }

    public var startDate: Date? { samples.first?.timestamp }
    public var endDate: Date? { samples.last?.timestamp }
    public var totalDistance: Double { cumulativeDistances.last ?? 0 }

    /// Position at `date`, linearly interpolated between the bracketing fixes.
    public func position(at date: Date) -> RoutePosition? {
        guard let first = samples.first, let last = samples.last else { return nil }
        if date <= first.timestamp || samples.count == 1 {
            return RoutePosition(coordinate: first.coordinate, altitude: first.altitude, segmentIndex: 0,
                                 fraction: 0, distanceAlongRoute: 0, isClamped: date < first.timestamp)
        }
        if date >= last.timestamp {
            return RoutePosition(coordinate: last.coordinate, altitude: last.altitude, segmentIndex: samples.count - 1,
                                 fraction: 0, distanceAlongRoute: totalDistance, isClamped: date > last.timestamp)
        }
        // Largest index whose timestamp <= date; date < last.timestamp guarantees i + 1 exists.
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[mid].timestamp <= date { lo = mid } else { hi = mid - 1 }
        }
        let a = samples[lo], b = samples[lo + 1]
        let span = b.timestamp.timeIntervalSince(a.timestamp)
        let t = span > 0 ? date.timeIntervalSince(a.timestamp) / span : 0
        let segmentLength = cumulativeDistances[lo + 1] - cumulativeDistances[lo]
        return RoutePosition(coordinate: GeoMath.interpolate(from: a.coordinate, to: b.coordinate, fraction: t),
                             altitude: a.altitude + (b.altitude - a.altitude) * t,
                             segmentIndex: lo, fraction: t,
                             distanceAlongRoute: cumulativeDistances[lo] + segmentLength * t,
                             isClamped: false)
    }

    /// Index of the fix closest in time to `date`.
    public func nearestSampleIndex(to date: Date) -> Int? {
        guard let position = position(at: date) else { return nil }
        let i = position.segmentIndex
        guard i + 1 < samples.count else { return i }
        let before = abs(date.timeIntervalSince(samples[i].timestamp))
        let after = abs(samples[i + 1].timestamp.timeIntervalSince(date))
        return after < before ? i + 1 : i
    }

    /// Index of the fix geographically closest to `coordinate`.
    public func nearestSampleIndex(to coordinate: GeoCoordinate) -> Int? {
        samples.indices.min {
            GeoMath.distance(from: samples[$0].coordinate, to: coordinate) < GeoMath.distance(from: samples[$1].coordinate, to: coordinate)
        }
    }

    /// Position at a fraction (0...1) of the total distance; drives a constant-speed map flyover.
    public func position(atDistanceFraction fraction: Double) -> RoutePosition? {
        guard let first = samples.first else { return nil }
        let target = min(max(fraction, 0), 1) * totalDistance
        guard samples.count > 1, totalDistance > 0 else {
            return RoutePosition(coordinate: first.coordinate, altitude: first.altitude, segmentIndex: 0,
                                 fraction: 0, distanceAlongRoute: 0, isClamped: false)
        }
        // Largest index whose cumulative distance <= target, capped so a following sample exists.
        var lo = 0, hi = samples.count - 2
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cumulativeDistances[mid] <= target { lo = mid } else { hi = mid - 1 }
        }
        let segmentLength = cumulativeDistances[lo + 1] - cumulativeDistances[lo]
        let t = segmentLength > 0 ? min(1, (target - cumulativeDistances[lo]) / segmentLength) : 0
        let a = samples[lo], b = samples[lo + 1]
        return RoutePosition(coordinate: GeoMath.interpolate(from: a.coordinate, to: b.coordinate, fraction: t),
                             altitude: a.altitude + (b.altitude - a.altitude) * t,
                             segmentIndex: lo, fraction: t, distanceAlongRoute: target, isClamped: false)
    }
}
