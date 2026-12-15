import Foundation
import SwiftData
import GeoReelCore

enum TripStatus: String, Codable {
    case recording
    case finished
}

/// One recorded trip. Route fixes and media are children deleted with it.
@Model
final class TripSession {
    @Attribute(.unique) var id: UUID
    var title: String
    var startDate: Date
    var endDate: Date?
    var statusRaw: String
    /// `TripMode` raw value; defaulted so stores from before it existed migrate automatically.
    var modeRaw: String = TripMode.driving.rawValue

    // Cached RouteStatistics so trip lists never load every fix.
    var distanceMeters: Double
    var elevationGainMeters: Double
    var elevationLossMeters: Double
    /// Defaulted so stores from before it existed migrate automatically.
    var movingTimeSeconds: Double = 0
    var averageSpeedMetersPerSecond: Double
    var maxSpeedMetersPerSecond: Double

    /// JSON-encoded `SocialCaptionBundle` (Step 6).
    var captionBundleData: Data?

    /// JSON-encoded `[DateInterval]`: recording pauses (or GPX segment gaps). The route has no
    /// fixes inside them; renderers must not draw a line across one.
    var pauseIntervalsData: Data?

    @Relationship(deleteRule: .cascade, inverse: \RoutePoint.trip)
    var routePoints: [RoutePoint] = []

    @Relationship(deleteRule: .cascade, inverse: \TripMediaItem.trip)
    var mediaItems: [TripMediaItem] = []

    @Relationship(deleteRule: .cascade, inverse: \TripWaypoint.trip)
    var waypoints: [TripWaypoint] = []

    init(id: UUID = UUID(), title: String, startDate: Date, endDate: Date? = nil, status: TripStatus = .recording) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.statusRaw = status.rawValue
        self.distanceMeters = 0
        self.elevationGainMeters = 0
        self.elevationLossMeters = 0
        self.averageSpeedMetersPerSecond = 0
        self.maxSpeedMetersPerSecond = 0
    }

    var status: TripStatus {
        get { TripStatus(rawValue: statusRaw) ?? .finished }
        set { statusRaw = newValue.rawValue }
    }

    /// SwiftData does not keep to-many order: always read the route through this.
    var mode: TripMode {
        get { TripMode(rawValue: modeRaw) ?? .driving }
        set { modeRaw = newValue.rawValue }
    }

    var sortedRoutePoints: [RoutePoint] { routePoints.sorted { $0.timestamp < $1.timestamp } }

    var sortedMediaItems: [TripMediaItem] { mediaItems.sorted { $0.orderIndex < $1.orderIndex } }

    var routeSamples: [RouteSample] { sortedRoutePoints.map(\.sample) }

    var sortedWaypoints: [TripWaypoint] {
        waypoints.sorted { ($0.timestamp ?? .distantFuture, $0.name) < ($1.timestamp ?? .distantFuture, $1.name) }
    }

    var pauseIntervals: [DateInterval] {
        get { pauseIntervalsData.flatMap { try? JSONDecoder().decode([DateInterval].self, from: $0) } ?? [] }
        set { pauseIntervalsData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
    }

    var captionBundle: SocialCaptionBundle? {
        get { captionBundleData.flatMap { try? JSONDecoder().decode(SocialCaptionBundle.self, from: $0) } }
        set { captionBundleData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    func apply(_ stats: RouteStatistics) {
        distanceMeters = stats.distanceMeters
        elevationGainMeters = stats.elevationGainMeters
        elevationLossMeters = stats.elevationLossMeters
        movingTimeSeconds = stats.movingTime
        averageSpeedMetersPerSecond = stats.averageSpeed
        maxSpeedMetersPerSecond = stats.maxSpeed
    }

    func recomputeStatistics() {
        apply(RouteStatistics(samples: routeSamples))
    }
}

extension TripSession {
    /// Inserts a generated trip (route + media placeholders) for the Simulator, previews and tests.
    /// Media without embedded GPS are positioned from the route, as `MediaMatcherService` will do.
    @discardableResult
    static func insertSimulated(_ simulated: SimulatedTrip, into context: ModelContext) -> TripSession {
        let trip = TripSession(title: simulated.name, startDate: simulated.startDate,
                               endDate: simulated.endDate, status: .finished)
        context.insert(trip)
        trip.routePoints = simulated.samples.map(RoutePoint.init(sample:))

        let timeline = RouteTimeline(samples: simulated.samples)
        trip.mediaItems = simulated.media.sorted { $0.timestamp < $1.timestamp }.enumerated().map { index, capture in
            let item = TripMediaItem(localIdentifier: capture.identifier, kind: capture.kind,
                                     timestamp: capture.timestamp, orderIndex: index, duration: capture.duration)
            if let coordinate = capture.embeddedCoordinate {
                item.setCoordinate(coordinate, source: .embedded)
            } else if let position = timeline.position(at: capture.timestamp) {
                item.setCoordinate(position.coordinate, source: .interpolatedFromRoute)
            }
            item.routePointIndex = capture.embeddedCoordinate.flatMap(timeline.nearestSampleIndex(to:))
                ?? timeline.nearestSampleIndex(to: capture.timestamp)
            return item
        }
        trip.apply(RouteStatistics(samples: simulated.samples))
        return trip
    }
}
