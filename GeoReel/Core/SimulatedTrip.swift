import Foundation

/// A photo or video "taken" during a simulated trip, as the media matcher would see it.
public struct SimulatedMediaCapture: Hashable, Codable, Sendable {
    public var identifier: String
    public var kind: MediaKind
    public var timestamp: Date
    /// The EXIF/`PHAsset.location` coordinate; nil models a capture without GPS that must be
    /// interpolated from the route.
    public var embeddedCoordinate: GeoCoordinate?
    /// Clip length for videos.
    public var duration: TimeInterval?
}

public struct SimulatedTrip: Sendable {
    public var name: String
    public var samples: [RouteSample]
    public var media: [SimulatedMediaCapture]

    public var startDate: Date { samples.first?.timestamp ?? .distantPast }
    public var endDate: Date { samples.last?.timestamp ?? .distantPast }
    public var gpxTrack: GPXTrack { GPXTrack(name: name, samples: samples) }
}

/// Deterministic trips for tests, SwiftUI previews and the Simulator's debug "Load simulated trip".
public enum SimulatedTripGenerator {
    struct Waypoint {
        let latitude: Double, longitude: Double, altitude: Double, name: String
        var coordinate: GeoCoordinate { GeoCoordinate(latitude: latitude, longitude: longitude) }
    }

    /// Trail Ridge Road (US-34, Rocky Mountain National Park), Estes Park → Grand Lake over the
    /// 3 713 m crest. Coordinates and elevations are approximate; the shape is what matters.
    static let trailRidgeRoad: [Waypoint] = [
        Waypoint(latitude: 40.3772, longitude: -105.5217, altitude: 2293, name: "Estes Park"),
        Waypoint(latitude: 40.3659, longitude: -105.5600, altitude: 2510, name: "Beaver Meadows Entrance"),
        Waypoint(latitude: 40.3878, longitude: -105.6108, altitude: 2706, name: "Deer Ridge Junction"),
        Waypoint(latitude: 40.3935, longitude: -105.6280, altitude: 2865, name: "Many Parks Curve"),
        Waypoint(latitude: 40.4027, longitude: -105.6556, altitude: 3292, name: "Rainbow Curve"),
        Waypoint(latitude: 40.3950, longitude: -105.6880, altitude: 3554, name: "Forest Canyon Overlook"),
        Waypoint(latitude: 40.3936, longitude: -105.7116, altitude: 3688, name: "Rock Cut"),
        Waypoint(latitude: 40.4126, longitude: -105.7390, altitude: 3713, name: "Lava Cliffs"),
        Waypoint(latitude: 40.4413, longitude: -105.7542, altitude: 3595, name: "Alpine Visitor Center"),
        Waypoint(latitude: 40.4201, longitude: -105.8114, altitude: 3279, name: "Milner Pass"),
        Waypoint(latitude: 40.4078, longitude: -105.8392, altitude: 3086, name: "Farview Curve"),
        Waypoint(latitude: 40.3800, longitude: -105.8500, altitude: 2700, name: "Kawuneeche Valley"),
        Waypoint(latitude: 40.2620, longitude: -105.8317, altitude: 2620, name: "Grand Lake Entrance"),
        Waypoint(latitude: 40.2522, longitude: -105.8233, altitude: 2550, name: "Grand Lake"),
    ]

    public static let alpineVisitorCenter = GeoCoordinate(latitude: 40.4413, longitude: -105.7542)

    /// 2025-07-02 09:00 MDT.
    public static let defaultStartDate = Date(timeIntervalSince1970: 1_751_468_400)

    /// - Parameters:
    ///   - pointCount: fixes in total. All but one are evenly spaced by distance along the road; the
    ///     extra one is the departure fix of the stop.
    ///   - stopDuration: dwell at the Alpine Visitor Center (a "notable stop"), recorded as an
    ///     arrival fix and a departure fix a few meters apart, both with speed 0.
    public static func trailRidgeRoad(startDate: Date = defaultStartDate, pointCount: Int = 50,
                                      stopDuration: TimeInterval = 15 * 60) -> SimulatedTrip {
        precondition(pointCount >= 3)
        let movingCount = pointCount - 1
        let waypoints = trailRidgeRoad
        var cumulative = [0.0]
        for i in 1..<waypoints.count {
            cumulative.append(cumulative[i - 1] + GeoMath.distance(from: waypoints[i - 1].coordinate, to: waypoints[i].coordinate))
        }
        let total = cumulative[cumulative.count - 1]

        // Resample evenly by distance.
        var points: [(coordinate: GeoCoordinate, altitude: Double)] = []
        var segment = 0
        for i in 0..<movingCount {
            let target = total * Double(i) / Double(movingCount - 1)
            while segment < waypoints.count - 2 && cumulative[segment + 1] < target { segment += 1 }
            let length = cumulative[segment + 1] - cumulative[segment]
            let t = length > 0 ? min(1, (target - cumulative[segment]) / length) : 0
            let a = waypoints[segment], b = waypoints[segment + 1]
            points.append((GeoMath.interpolate(from: a.coordinate, to: b.coordinate, fraction: t),
                           a.altitude + (b.altitude - a.altitude) * t))
        }

        // The fix nearest the visitor center is the arrival; a departure fix ~4 m away follows.
        let stopIndex = points.indices.min {
            GeoMath.distance(from: points[$0].coordinate, to: alpineVisitorCenter) < GeoMath.distance(from: points[$1].coordinate, to: alpineVisitorCenter)
        }!
        let arrival = points[stopIndex]
        points.insert((GeoCoordinate(latitude: arrival.coordinate.latitude + 0.00003,
                                     longitude: arrival.coordinate.longitude + 0.00003), arrival.altitude),
                      at: stopIndex + 1)

        // Mountain-road speeds oscillating between ~32 and ~61 km/h; 0 while stopped.
        let speeds = points.indices.map { $0 == stopIndex || $0 == stopIndex + 1 ? 0 : 13 + 4 * sin(Double($0) * 0.37) }
        var samples: [RouteSample] = []
        var time = startDate
        for i in points.indices {
            if i == stopIndex + 1 {
                time += stopDuration
            } else if i > 0 {
                let distance = GeoMath.distance(from: points[i - 1].coordinate, to: points[i].coordinate)
                time += distance / max(3, (speeds[i - 1] + speeds[i]) / 2)
            }
            // Whole seconds keep GPX round-trips exact.
            time = Date(timeIntervalSince1970: time.timeIntervalSince1970.rounded())
            samples.append(RouteSample(coordinate: points[i].coordinate, altitude: points[i].altitude,
                                       speed: speeds[i], horizontalAccuracy: 5, timestamp: time))
        }

        let timeline = RouteTimeline(samples: samples)
        let duration = samples[samples.count - 1].timestamp.timeIntervalSince(startDate)
        // (fraction of trip, kind, has EXIF GPS, video length)
        let plan: [(Double, MediaKind, Bool, TimeInterval?)] = [
            (0.08, .photo, true, nil),
            (0.27, .photo, true, nil),
            (0.45, .video, true, 8),
            (0.60, .photo, false, nil),
            (0.78, .video, true, 12),
            (0.95, .photo, false, nil),
        ]
        let media = plan.enumerated().map { index, entry -> SimulatedMediaCapture in
            let timestamp = Date(timeIntervalSince1970: (startDate.timeIntervalSince1970 + duration * entry.0).rounded())
            var coordinate: GeoCoordinate?
            if entry.2, let position = timeline.position(at: timestamp) {
                // ~10–35 m of deterministic GPS error, as a phone camera would record.
                let jitter = 0.00008 * Double(index % 3 + 1)
                coordinate = GeoCoordinate(latitude: position.coordinate.latitude + jitter,
                                           longitude: position.coordinate.longitude - jitter)
            }
            return SimulatedMediaCapture(identifier: String(format: "mock-media-%02d", index + 1), kind: entry.1,
                                         timestamp: timestamp, embeddedCoordinate: coordinate, duration: entry.3)
        }
        return SimulatedTrip(name: "Trail Ridge Road", samples: samples, media: media)
    }
}
