import Foundation

/// A place where the traveller stayed put: a viewpoint, a café, a fuel stop.
public struct TripStop: Hashable, Codable, Sendable {
    /// Mean position of the fixes in the stop.
    public var coordinate: GeoCoordinate
    public var arrival: Date
    public var departure: Date
    /// Indices into the time-sorted samples the detector was given.
    public var sampleRange: ClosedRange<Int>

    public var duration: TimeInterval { departure.timeIntervalSince(arrival) }
}

/// Finds notable stops: stretches of at least `minimumDuration` in which every fix stays within
/// `radiusMeters` of the stretch's first fix.
///
/// Only recorded fixes count. A long gap between two far-apart fixes (signal loss, a tunnel, the app
/// killed) is not a stop, because the traveller was evidently moving.
public enum StopDetector {
    public static let defaultMinimumDuration: TimeInterval = 5 * 60
    public static let defaultRadiusMeters: Double = 75

    public static func detectStops(in unsorted: [RouteSample],
                                   minimumDuration: TimeInterval = defaultMinimumDuration,
                                   radiusMeters: Double = defaultRadiusMeters) -> [TripStop] {
        let samples = unsorted.sorted { $0.timestamp < $1.timestamp }
        var stops: [TripStop] = []
        var start = 0
        while start < samples.count {
            let anchor = samples[start].coordinate
            var end = start
            while end + 1 < samples.count,
                  GeoMath.distance(from: anchor, to: samples[end + 1].coordinate) <= radiusMeters {
                end += 1
            }
            let dwell = samples[end].timestamp.timeIntervalSince(samples[start].timestamp)
            if end > start, dwell >= minimumDuration {
                let fixes = samples[start...end]
                let count = Double(fixes.count)
                let centroid = GeoCoordinate(latitude: fixes.map(\.coordinate.latitude).reduce(0, +) / count,
                                             longitude: fixes.map(\.coordinate.longitude).reduce(0, +) / count)
                stops.append(TripStop(coordinate: centroid, arrival: samples[start].timestamp,
                                      departure: samples[end].timestamp, sampleRange: start...end))
                start = end + 1
            } else {
                start += 1
            }
        }
        return stops
    }
}
