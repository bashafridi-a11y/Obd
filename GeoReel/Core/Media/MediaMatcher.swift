import Foundation

/// Where a media item's coordinate came from.
public enum MediaLocationSource: String, Codable, Sendable {
    /// The asset's own GPS (`PHAsset.location` / EXIF).
    case embedded
    /// No GPS on the asset: position on the route at the capture time.
    case interpolatedFromRoute
    case unknown
}

/// A library asset as the matcher sees it: a platform-neutral copy of the `PHAsset` fields it
/// needs, so matching runs (and is tested) without Photos.
public struct MediaAssetDescriptor: Hashable, Codable, Sendable, Identifiable {
    /// `PHAsset.localIdentifier`.
    public var id: String
    public var kind: MediaKind
    public var creationDate: Date?
    /// The asset's own GPS, if it has any.
    public var location: GeoCoordinate?
    /// Video length in seconds; nil for photos.
    public var duration: TimeInterval?
    public var isLivePhoto: Bool
    public var isScreenshot: Bool

    public init(id: String, kind: MediaKind, creationDate: Date?, location: GeoCoordinate? = nil,
                duration: TimeInterval? = nil, isLivePhoto: Bool = false, isScreenshot: Bool = false) {
        self.id = id
        self.kind = kind
        self.creationDate = creationDate
        self.location = location
        self.duration = duration
        self.isLivePhoto = isLivePhoto
        self.isScreenshot = isScreenshot
    }
}

/// Source of library assets (PhotoKit on iOS, a fake in tests).
public protocol MediaLibrary: Sendable {
    /// Assets whose creation date lies in `interval`, any order.
    func assets(createdIn interval: DateInterval) async throws -> [MediaAssetDescriptor]
}

/// An asset placed on the trip.
public struct MatchedMedia: Hashable, Sendable, Identifiable {
    public var asset: MediaAssetDescriptor
    public var coordinate: GeoCoordinate
    public var locationSource: MediaLocationSource
    /// Index of the route fix nearest in time to the capture.
    public var routeIndex: Int
    /// Meters along the route at the capture time (clamped to the route's ends).
    public var routeDistance: Double
    /// Position in the trip's media order (0-based).
    public var orderIndex: Int
    /// For embedded GPS: meters from the route polyline. Nil for interpolated positions.
    public var distanceFromRoute: Double?

    public var id: String { asset.id }
    public var timestamp: Date { asset.creationDate ?? .distantPast }
}

public struct MediaMatchResult: Sendable {
    public enum Exclusion: String, Sendable, CaseIterable {
        case noCreationDate
        case outsideTripWindow
        case screenshot
        /// Embedded GPS farther than `MediaMatcher.maximumDistanceFromRoute` from the route
        /// (an AirDropped or saved image, or a camera with a wrong clock).
        case farFromRoute
        case duplicate
    }

    /// Placed assets in trip order.
    public var matched: [MatchedMedia]
    public var excluded: [(asset: MediaAssetDescriptor, reason: Exclusion)]

    public func excluded(_ reason: Exclusion) -> [MediaAssetDescriptor] {
        excluded.filter { $0.reason == reason }.map(\.asset)
    }
}

/// Places library assets on a recorded route.
///
/// * Window: trip start − `windowMargin` … trip end + `windowMargin`.
/// * Location: the asset's own GPS when present, otherwise the route position interpolated at the
///   creation date. During a pause the route is not interpolated across the gap: the asset is
///   pinned to the last fix before the pause.
/// * Order: by route index, then creation date, then identifier — stable for equal timestamps.
public struct MediaMatcher: Sendable {
    public var windowMargin: TimeInterval
    public var maximumDistanceFromRoute: Double
    public var includeScreenshots: Bool

    public init(windowMargin: TimeInterval = 10 * 60, maximumDistanceFromRoute: Double = 5_000,
                includeScreenshots: Bool = false) {
        self.windowMargin = windowMargin
        self.maximumDistanceFromRoute = maximumDistanceFromRoute
        self.includeScreenshots = includeScreenshots
    }

    /// The library query window for a route, or nil for an empty route.
    public func window(for route: [RouteSample]) -> DateInterval? {
        guard let start = route.first?.timestamp, let end = route.last?.timestamp else { return nil }
        return DateInterval(start: start.addingTimeInterval(-windowMargin), end: end.addingTimeInterval(windowMargin))
    }

    /// - Parameters:
    ///   - route: time-sorted fixes.
    ///   - pauses: the trip's pauses; assets captured inside one are not interpolated across it.
    public func match(_ assets: [MediaAssetDescriptor], route: [RouteSample],
                      pauses: [DateInterval] = []) -> MediaMatchResult {
        var excluded: [(MediaAssetDescriptor, MediaMatchResult.Exclusion)] = []
        guard let window = window(for: route) else {
            return MediaMatchResult(matched: [], excluded: assets.map { ($0, .outsideTripWindow) })
        }
        let timeline = RouteTimeline(samples: route)
        var seen = Set<String>()
        var placed: [MatchedMedia] = []

        for asset in assets {
            guard seen.insert(asset.id).inserted else { excluded.append((asset, .duplicate)); continue }
            guard let date = asset.creationDate else { excluded.append((asset, .noCreationDate)); continue }
            guard window.contains(date) else { excluded.append((asset, .outsideTripWindow)); continue }
            if asset.isScreenshot && !includeScreenshots { excluded.append((asset, .screenshot)); continue }

            guard let position = Self.routePosition(at: date, timeline: timeline, pauses: pauses),
                  let routeIndex = Self.nearestIndex(at: date, timeline: timeline, pauses: pauses) else { continue }

            let coordinate: GeoCoordinate
            let source: MediaLocationSource
            var offRoute: Double?
            if let location = asset.location, location.isValid {
                let distance = Self.distance(from: location, toRoute: route)
                guard distance <= maximumDistanceFromRoute else { excluded.append((asset, .farFromRoute)); continue }
                coordinate = location
                source = .embedded
                offRoute = distance
            } else {
                coordinate = position.coordinate
                source = .interpolatedFromRoute
            }
            placed.append(MatchedMedia(asset: asset, coordinate: coordinate, locationSource: source,
                                       routeIndex: routeIndex, routeDistance: position.distanceAlongRoute,
                                       orderIndex: 0, distanceFromRoute: offRoute))
        }

        placed.sort {
            if $0.routeIndex != $1.routeIndex { return $0.routeIndex < $1.routeIndex }
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.asset.id < $1.asset.id
        }
        for index in placed.indices { placed[index].orderIndex = index }
        return MediaMatchResult(matched: placed, excluded: excluded)
    }

    // MARK: - Route geometry

    /// The pause containing `date`, if any.
    static func pause(containing date: Date, in pauses: [DateInterval]) -> DateInterval? {
        pauses.first { $0.start <= date && date <= $0.end }
    }

    static func routePosition(at date: Date, timeline: RouteTimeline, pauses: [DateInterval]) -> RoutePosition? {
        if let pause = pause(containing: date, in: pauses),
           let index = lastIndex(atOrBefore: pause.start, in: timeline.samples) {
            let sample = timeline.samples[index]
            return RoutePosition(coordinate: sample.coordinate, altitude: sample.altitude, segmentIndex: index,
                                 fraction: 0, distanceAlongRoute: timeline.cumulativeDistances[index], isClamped: false)
        }
        return timeline.position(at: date)
    }

    static func nearestIndex(at date: Date, timeline: RouteTimeline, pauses: [DateInterval]) -> Int? {
        if let pause = pause(containing: date, in: pauses),
           let index = lastIndex(atOrBefore: pause.start, in: timeline.samples) {
            return index
        }
        return timeline.nearestSampleIndex(to: date)
    }

    static func lastIndex(atOrBefore date: Date, in samples: [RouteSample]) -> Int? {
        guard let first = samples.first, first.timestamp <= date else { return samples.isEmpty ? nil : 0 }
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[mid].timestamp <= date { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Shortest distance in meters from `point` to the route polyline (local equirectangular
    /// projection per segment; accurate to well under 1 % at the 5 km scale used here).
    public static func distance(from point: GeoCoordinate, toRoute route: [RouteSample]) -> Double {
        guard let first = route.first else { return .infinity }
        guard route.count > 1 else { return GeoMath.distance(from: point, to: first.coordinate) }
        let metersPerDegreeLat = GeoMath.earthRadiusMeters * .pi / 180
        let metersPerDegreeLon = metersPerDegreeLat * cos(point.latitude * .pi / 180)
        func project(_ c: GeoCoordinate) -> (x: Double, y: Double) {
            ((c.longitude - point.longitude) * metersPerDegreeLon, (c.latitude - point.latitude) * metersPerDegreeLat)
        }
        var best = Double.infinity
        var a = project(route[0].coordinate)
        for sample in route.dropFirst() {
            let b = project(sample.coordinate)
            let dx = b.x - a.x, dy = b.y - a.y
            let lengthSquared = dx * dx + dy * dy
            // Point is the origin; project it onto segment a→b.
            let t = lengthSquared > 0 ? min(1, max(0, -(a.x * dx + a.y * dy) / lengthSquared)) : 0
            let px = a.x + t * dx, py = a.y + t * dy
            best = min(best, (px * px + py * py).squareRoot())
            a = b
        }
        return best
    }
}

public extension MediaAssetDescriptor {
    /// The fixture/simulator capture as a library asset.
    init(_ capture: SimulatedMediaCapture) {
        self.init(id: capture.identifier, kind: capture.kind, creationDate: capture.timestamp,
                  location: capture.embeddedCoordinate, duration: capture.duration)
    }
}

/// An in-memory library (tests, previews, the simulated trip).
public struct InMemoryMediaLibrary: MediaLibrary {
    public var assets: [MediaAssetDescriptor]

    public init(_ assets: [MediaAssetDescriptor]) { self.assets = assets }

    public func assets(createdIn interval: DateInterval) async throws -> [MediaAssetDescriptor] {
        assets.filter { $0.creationDate.map(interval.contains) ?? false }
    }
}
