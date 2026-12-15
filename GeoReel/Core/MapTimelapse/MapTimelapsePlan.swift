import Foundation

/// Settings of the 2D map flyover.
public struct MapTimelapseConfiguration: Hashable, Codable, Sendable {
    public var outputWidth: Int
    public var outputHeight: Int
    public var framesPerSecond: Int
    public var duration: TimeInterval
    /// Longest side of the one map snapshot, in pixels.
    public var maxSnapshotPixels: Int
    /// Space around the route's bounding box, as a fraction of its size on each side.
    public var padding: Double
    /// Smallest area shown, in meters across, so a short walk is not zoomed past street level.
    public var minimumSpanMeters: Double
    /// Snapshot pixels per output pixel while following: 1 = sharp, no upscaling.
    public var followPixelRatio: Double

    public init(outputWidth: Int = 1080, outputHeight: Int = 1920, framesPerSecond: Int = 60,
                duration: TimeInterval = 6, maxSnapshotPixels: Int = 4096, padding: Double = 0.12,
                minimumSpanMeters: Double = 1_200, followPixelRatio: Double = 1) {
        self.outputWidth = outputWidth
        self.outputHeight = outputHeight
        self.framesPerSecond = framesPerSecond
        self.duration = duration
        self.maxSnapshotPixels = maxSnapshotPixels
        self.padding = padding
        self.minimumSpanMeters = minimumSpanMeters
        self.followPixelRatio = followPixelRatio
    }

    public var frameCount: Int { Int((duration * Double(framesPerSecond)).rounded()) }
    public var aspect: Double { Double(outputWidth) / Double(outputHeight) }

    // Choreography, as fractions of the duration.
    /// The route draws itself between these two moments, at constant speed apart from short
    /// acceleration and braking ramps.
    static let revealStart = 0.10, revealEnd = 0.85, revealRamp = 0.12
    /// Zoom from the overview into the follow camera, and back out.
    static let zoomInStart = 0.08, zoomInEnd = 0.25, zoomOutStart = 0.72, zoomOutEnd = 0.90
    /// Pins pop in over this long once the route reaches them.
    static let pinPopSeconds = 0.3
    /// The camera looks at the average head position over ± this many seconds (smooths switchbacks).
    static let cameraSmoothingSeconds = 0.5
}

/// The one map image the flyover is cut from: an `MKMapRect` and its pixel size.
public struct MapSnapshotSpec: Hashable, Codable, Sendable {
    public var mapRect: MercatorRect
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(mapRect: MercatorRect, pixelWidth: Int, pixelHeight: Int) {
        self.mapRect = mapRect
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var bounds: PixelRect { PixelRect(x: 0, y: 0, width: Double(pixelWidth), height: Double(pixelHeight)) }

    public func pixel(for coordinate: GeoCoordinate) -> PixelPoint {
        pixel(for: WebMercator.project(coordinate))
    }

    public func pixel(for point: MercatorPoint) -> PixelPoint {
        PixelPoint(x: (point.x - mapRect.origin.x) / mapRect.width * Double(pixelWidth),
                   y: (point.y - mapRect.origin.y) / mapRect.height * Double(pixelHeight))
    }

    /// Stable file name for the disk cache.
    public var cacheKey: String {
        let parts = [mapRect.origin.x, mapRect.origin.y, mapRect.width, mapRect.height].map { String(format: "%.10f", $0) }
        return "map-" + parts.joined(separator: "_") + "-\(pixelWidth)x\(pixelHeight)"
    }
}

/// A photo or video shown as a pin once the route reaches it.
public struct TimelapsePin: Hashable, Codable, Sendable, Identifiable {
    public var id: String
    public var coordinate: GeoCoordinate
    /// Meters along the route where the item was captured.
    public var routeDistance: Double
    public var kind: MediaKind

    public init(id: String, coordinate: GeoCoordinate, routeDistance: Double, kind: MediaKind) {
        self.id = id
        self.coordinate = coordinate
        self.routeDistance = routeDistance
        self.kind = kind
    }
}

/// Everything drawn in one output frame, in snapshot pixels.
public struct TimelapseFrame: Sendable {
    public var index: Int
    public var time: TimeInterval
    /// The part of the snapshot shown, with the output's aspect ratio. Scale it to the output size.
    public var crop: PixelRect
    /// Meters of route drawn so far.
    public var revealedDistance: Double
    /// The tip of the drawn route; nil before it starts.
    public var head: PixelPoint?
    /// The drawn route, one polyline per pause-free segment.
    public var revealedPaths: [[PixelPoint]]
    /// Visible pins and their pop-in scale (0…1, overshooting slightly while popping).
    public var pins: [(pin: TimelapsePin, position: PixelPoint, scale: Double)]

    /// Output pixels per snapshot pixel.
    public func scale(outputWidth: Int) -> Double { Double(outputWidth) / crop.width }

    /// A snapshot pixel position in output pixels.
    public func outputPoint(_ point: PixelPoint, outputWidth: Int) -> PixelPoint {
        let s = scale(outputWidth: outputWidth)
        return PixelPoint(x: (point.x - crop.x) * s, y: (point.y - crop.y) * s)
    }
}

/// The 2D flyover, frame by frame: one snapshot, a crop window that starts on the whole route,
/// zooms in to follow the route as it draws itself at constant speed, then pulls back out to the
/// whole route with every pin shown. Pure geometry: the renderer only executes it.
public struct MapTimelapsePlan: Sendable {
    public let configuration: MapTimelapseConfiguration
    public let snapshot: MapSnapshotSpec
    public let totalDistance: Double
    public let pins: [TimelapsePin]
    /// Simplified route in snapshot pixels, per pause-free segment, with meters along the route.
    let paths: [[(point: PixelPoint, distance: Double)]]
    private let pinPixels: [PixelPoint]

    public var frameCount: Int { configuration.frameCount }

    public init?(route: [RouteSample], pauses: [DateInterval] = [], pins: [TimelapsePin] = [],
                 configuration: MapTimelapseConfiguration = MapTimelapseConfiguration()) {
        guard !route.isEmpty, configuration.frameCount > 0 else { return nil }
        self.configuration = configuration
        let snapshot = Self.snapshotSpec(for: route.map(\.coordinate) + pins.map(\.coordinate), configuration: configuration)
        self.snapshot = snapshot

        let timeline = RouteTimeline(samples: route)
        totalDistance = timeline.totalDistance
        // Half a snapshot pixel of tolerance: invisible, and keeps per-frame drawing cheap.
        let midLatitude = WebMercator.unproject(MercatorPoint(x: snapshot.mapRect.midX, y: snapshot.mapRect.midY)).latitude
        let metersPerPixel = snapshot.mapRect.width * WebMercator.metersPerUnit(atLatitude: midLatitude) / Double(snapshot.pixelWidth)
        paths = RouteDisplay.segments(of: route, pauses: pauses).map { segment in
            let coordinates = route[segment].map(\.coordinate)
            return PolylineSimplifier.simplifiedIndices(of: coordinates, toleranceMeters: metersPerPixel / 2).map { local in
                (snapshot.pixel(for: coordinates[local]), timeline.cumulativeDistances[segment.lowerBound + local])
            }
        }
        self.pins = pins.sorted { ($0.routeDistance, $0.id) < ($1.routeDistance, $1.id) }
        pinPixels = self.pins.map { snapshot.pixel(for: $0.coordinate) }
    }

    // MARK: - Snapshot framing

    /// The route's padded bounding box, at least `minimumSpanMeters` across, widened to the
    /// output aspect ratio; the longest side gets `maxSnapshotPixels`.
    static func snapshotSpec(for coordinates: [GeoCoordinate], configuration c: MapTimelapseConfiguration) -> MapSnapshotSpec {
        let points = coordinates.map(WebMercator.project)
        let minX = points.map(\.x).min()!, maxX = points.map(\.x).max()!
        let minY = points.map(\.y).min()!, maxY = points.map(\.y).max()!
        let center = MercatorPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        let latitude = WebMercator.unproject(center).latitude
        let minimumSpan = c.minimumSpanMeters / WebMercator.metersPerUnit(atLatitude: latitude)

        var width = max((maxX - minX) * (1 + 2 * c.padding), minimumSpan)
        var height = max((maxY - minY) * (1 + 2 * c.padding), minimumSpan)
        if width / height > c.aspect { height = width / c.aspect } else { width = height * c.aspect }

        let pixelHeight: Int, pixelWidth: Int
        if c.aspect <= 1 {
            pixelHeight = c.maxSnapshotPixels
            pixelWidth = Int((Double(c.maxSnapshotPixels) * c.aspect).rounded())
        } else {
            pixelWidth = c.maxSnapshotPixels
            pixelHeight = Int((Double(c.maxSnapshotPixels) / c.aspect).rounded())
        }
        // Match the rect to the rounded pixel aspect exactly so pixels are square.
        width = height * Double(pixelWidth) / Double(pixelHeight)
        return MapSnapshotSpec(mapRect: MercatorRect(origin: MercatorPoint(x: center.x - width / 2, y: center.y - height / 2),
                                                     width: width, height: height),
                               pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    // MARK: - Choreography

    static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Fraction of the route drawn at normalized time `u` (0…1): a trapezoidal speed profile, so
    /// the head moves at constant speed except for short ramps at both ends.
    public static func revealFraction(at u: Double) -> Double {
        let c = MapTimelapseConfiguration.self
        let s = min(max((u - c.revealStart) / (c.revealEnd - c.revealStart), 0), 1)
        let r = c.revealRamp
        // Area under the speed profile: ramps of length r, cruise speed v = 1 / (1 - r).
        let v = 1 / (1 - r)
        if s < r { return v * s * s / (2 * r) }
        if s > 1 - r { return 1 - v * (1 - s) * (1 - s) / (2 * r) }
        return v * (s - r / 2)
    }

    /// Zoom level 0 (overview) … 1 (follow).
    static func zoom(at u: Double) -> Double {
        let c = MapTimelapseConfiguration.self
        return smoothstep(c.zoomInStart, c.zoomInEnd, u) * (1 - smoothstep(c.zoomOutStart, c.zoomOutEnd, u))
    }

    public func time(ofFrame index: Int) -> TimeInterval { Double(index) / Double(configuration.framesPerSecond) }

    func revealedDistance(atTime t: TimeInterval) -> Double {
        totalDistance * Self.revealFraction(at: t / configuration.duration)
    }

    // MARK: - Route geometry

    /// Point on the drawn route at `distance` meters. In a pause gap it stays at the end of the
    /// earlier segment.
    func point(atDistance distance: Double) -> PixelPoint? {
        var last: PixelPoint?
        for path in paths {
            guard let first = path.first else { continue }
            if distance < first.distance { return last ?? first.point }
            for (a, b) in zip(path, path.dropFirst()) where distance <= b.distance {
                let span = b.distance - a.distance
                return PixelPoint.lerp(a.point, b.point, span > 0 ? (distance - a.distance) / span : 1)
            }
            last = path.last?.point
        }
        return last
    }

    func revealedPaths(upTo distance: Double) -> [[PixelPoint]] {
        var result: [[PixelPoint]] = []
        for path in paths {
            guard let first = path.first, first.distance <= distance else { break }
            var drawn: [PixelPoint] = []
            for (index, vertex) in path.enumerated() {
                if vertex.distance <= distance {
                    drawn.append(vertex.point)
                } else {
                    let previous = path[index - 1]
                    let span = vertex.distance - previous.distance
                    drawn.append(PixelPoint.lerp(previous.point, vertex.point, span > 0 ? (distance - previous.distance) / span : 1))
                    break
                }
            }
            result.append(drawn)
        }
        return result
    }

    // MARK: - Frames

    /// The crop window: the whole snapshot at zoom 0, a window of `followPixelRatio` × output
    /// size centred on the (smoothed) head at zoom 1, interpolated geometrically, kept inside
    /// the snapshot.
    func crop(atTime t: TimeInterval) -> PixelRect {
        let bounds = snapshot.bounds
        let z = Self.zoom(at: t / configuration.duration)
        let followHeight = min(bounds.height, Double(configuration.outputHeight) * configuration.followPixelRatio)
        let height = bounds.height * pow(followHeight / bounds.height, z)
        let width = height * bounds.width / bounds.height

        let center = PixelPoint.lerp(PixelPoint(x: bounds.midX, y: bounds.midY), cameraTarget(atTime: t), z)
        let x = min(max(center.x - width / 2, 0), bounds.width - width)
        let y = min(max(center.y - height / 2, 0), bounds.height - height)
        return PixelRect(x: x, y: y, width: width, height: height)
    }

    /// Average head position over a short window, so the camera glides through switchbacks.
    func cameraTarget(atTime t: TimeInterval) -> PixelPoint {
        let window = MapTimelapseConfiguration.cameraSmoothingSeconds
        let steps = 8
        var sumX = 0.0, sumY = 0.0, count = 0.0
        for i in 0...steps {
            let sampleTime = t - window + 2 * window * Double(i) / Double(steps)
            if let p = point(atDistance: revealedDistance(atTime: sampleTime)) {
                sumX += p.x; sumY += p.y; count += 1
            }
        }
        guard count > 0 else { return PixelPoint(x: snapshot.bounds.midX, y: snapshot.bounds.midY) }
        return PixelPoint(x: sumX / count, y: sumY / count)
    }

    public func frame(at index: Int) -> TimelapseFrame {
        let t = time(ofFrame: index)
        let distance = revealedDistance(atTime: t)
        let started = distance > 0
        // Meters revealed during one pin pop at cruise speed.
        let cruiseSpeed = totalDistance / ((MapTimelapseConfiguration.revealEnd - MapTimelapseConfiguration.revealStart)
                                           * configuration.duration * (1 - MapTimelapseConfiguration.revealRamp))
        let popDistance = max(cruiseSpeed * MapTimelapseConfiguration.pinPopSeconds, 1e-6)

        var visiblePins: [(TimelapsePin, PixelPoint, Double)] = []
        for (pin, position) in zip(pins, pinPixels) {
            // A pin at the very start appears with the first metre drawn.
            guard started, distance >= pin.routeDistance else { continue }
            let progress = min(1, (distance - pin.routeDistance) / popDistance)
            visiblePins.append((pin, position, distance >= totalDistance ? 1 : Self.easeOutBack(progress)))
        }
        return TimelapseFrame(index: index, time: t, crop: crop(atTime: t), revealedDistance: distance,
                              head: started ? point(atDistance: distance) : nil,
                              revealedPaths: started ? revealedPaths(upTo: distance) : [],
                              pins: visiblePins)
    }

    /// 0→1 with a small overshoot: the pin "pops".
    public static func easeOutBack(_ x: Double) -> Double {
        let c1 = 1.70158, c3 = c1 + 1
        let t = x - 1
        return 1 + c3 * t * t * t + c1 * t * t
    }
}
