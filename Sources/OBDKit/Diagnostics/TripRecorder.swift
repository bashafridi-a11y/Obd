import Foundation

/// One recorded position, with the engine readings that were current at that moment.
public struct TripPoint: Codable, Sendable, Equatable {
    public var time: Date
    public var latitude: Double
    public var longitude: Double
    /// Metres above sea level (GPS), nil when the fix had no usable altitude.
    public var altitude: Double?
    public var speedKmh: Double?
    /// Cumulative distance from the start, km.
    public var distanceKm: Double
    public var mapKpa: Double?
    public var boostKpa: Double?
    public var rpm: Double?
    public var litresPerHour: Double?

    public init(time: Date, latitude: Double, longitude: Double, altitude: Double?, speedKmh: Double?, distanceKm: Double,
                mapKpa: Double? = nil, boostKpa: Double? = nil, rpm: Double? = nil, litresPerHour: Double? = nil) {
        self.time = time; self.latitude = latitude; self.longitude = longitude; self.altitude = altitude
        self.speedKmh = speedKmh; self.distanceKm = distanceKm; self.mapKpa = mapKpa; self.boostKpa = boostKpa
        self.rpm = rpm; self.litresPerHour = litresPerHour
    }
}

public struct TripStop: Codable, Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var latitude: Double
    public var longitude: Double
    public var duration: TimeInterval { end.timeIntervalSince(start) }
}

public struct TripSummary: Codable, Sendable, Equatable {
    public var distanceKm: Double = 0
    public var duration: TimeInterval = 0
    public var movingTime: TimeInterval = 0
    public var stoppedTime: TimeInterval = 0
    public var stopCount: Int = 0
    public var elevationGain: Double = 0
    public var elevationLoss: Double = 0
    public var minAltitude: Double?
    public var maxAltitude: Double?
    public var maxSpeedKmh: Double = 0
    public var fuelLitres: Double = 0
    /// True when no fuel-rate source was available for part of the trip (the figure is low).
    public var fuelIncomplete = false
    public var mapMinKpa: Double?
    public var mapMaxKpa: Double?
    public var mapAvgKpa: Double?
    public var boostMaxKpa: Double?

    public var averageMovingSpeedKmh: Double? { movingTime > 30 ? distanceKm / (movingTime / 3600) : nil }
    public var litresPer100km: Double? { distanceKm > 0.5 && fuelLitres > 0 ? fuelLitres / distanceKm * 100 : nil }
}

public struct RecordedTrip: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var start: Date
    public var end: Date?
    public var vehicle: String?
    public var destinationName: String?
    public var points: [TripPoint]
    public var stops: [TripStop]
    public var summary: TripSummary
}

/// Builds a trip from GPS fixes and OBD readings: distance, elevation gain/loss, stops,
/// fuel used and manifold pressure. Pure logic (no CoreLocation), so it runs in tests.
public struct TripRecorder: Sendable {
    public struct Settings: Sendable {
        /// Fixes less accurate than this (m) are not used for distance.
        public var maxHorizontalAccuracy: Double = 35
        /// Altitudes less accurate than this (m) are not used for elevation.
        public var maxVerticalAccuracy: Double = 15
        /// Climb/descent counted only once the altitude has moved this far (m), so GPS noise
        /// on a flat road does not add up to hundreds of metres.
        public var elevationThreshold: Double = 5
        /// Slower than this is "stopped" (km/h).
        public var stopSpeedKmh: Double = 2
        /// Faster than this ends a stop (km/h); the gap avoids flicker in crawling traffic.
        public var resumeSpeedKmh: Double = 6
        /// A stop shorter than this is not listed (traffic-light creep), but still counts as stopped time.
        public var minStopDuration: TimeInterval = 20
        /// Engine readings older than this are not attached to a point.
        public var obdFreshness: TimeInterval = 3
        /// Fuel is not integrated across gaps longer than this (adapter dropped).
        public var maxFuelGap: TimeInterval = 10
        public init() {}
    }

    public var settings: Settings
    public private(set) var trip: RecordedTrip

    private var lastFix: (lat: Double, lon: Double, time: Date)?
    private var elevationRef: Double?
    private var stoppedSince: Date?
    private var stopLocation: (Double, Double)?
    private var isStopped = false
    private var lastMotionTime: Date?
    private var obd: [String: (value: Double, time: Date)] = [:]
    private var lastFuel: (lph: Double, time: Date)?
    private var mapSum = 0.0
    private var mapCount = 0

    public init(name: String, vehicle: String? = nil, destinationName: String? = nil, start: Date = Date(),
                settings: Settings = Settings()) {
        self.settings = settings
        trip = RecordedTrip(id: UUID(), name: name, start: start, end: nil, vehicle: vehicle,
                            destinationName: destinationName, points: [], stops: [], summary: TripSummary())
    }

    public mutating func setDestination(_ name: String?) { trip.destinationName = name }

    // MARK: Engine data

    /// Known signal ids: map_kpa / boost_map (manifold absolute pressure, kPa), boost (kPa above
    /// ambient), engine_rpm, vehicle_speed (km/h). Fuel arrives separately as litres per hour.
    public mutating func addOBD(_ id: String, value: Double, at time: Date) {
        guard value.isFinite else { return }
        switch id {
        case "map_kpa", "boost_map", "map":
            obd["map"] = (value, time)
            mapSum += value; mapCount += 1
            var s = trip.summary
            s.mapMinKpa = min(s.mapMinKpa ?? value, value)
            s.mapMaxKpa = max(s.mapMaxKpa ?? value, value)
            s.mapAvgKpa = mapSum / Double(mapCount)
            trip.summary = s
        case "boost":
            obd["boost"] = (value, time)
            trip.summary.boostMaxKpa = max(trip.summary.boostMaxKpa ?? value, value)
        case "engine_rpm", "rpm":
            obd["rpm"] = (value, time)
        case "vehicle_speed":
            obd["speed"] = (value, time)
            trip.summary.maxSpeedKmh = max(trip.summary.maxSpeedKmh, value)
            updateMotion(speedKmh: value, at: time, location: nil)
        default:
            break
        }
    }

    /// Current fuel flow (L/h), or nil when the car gives nothing to estimate it from.
    public mutating func addFuelRate(_ litresPerHour: Double?, at time: Date) {
        guard let lph = litresPerHour, lph.isFinite, lph >= 0 else {
            if lastFuel != nil { trip.summary.fuelIncomplete = true }
            lastFuel = nil
            return
        }
        if let l = lastFuel {
            let dt = time.timeIntervalSince(l.time)
            if dt > 0, dt <= settings.maxFuelGap {
                trip.summary.fuelLitres += (l.lph + lph) / 2 * dt / 3600
            } else if dt > settings.maxFuelGap {
                trip.summary.fuelIncomplete = true
            }
        }
        obd["lph"] = (lph, time)
        lastFuel = (lph, time)
    }

    private func fresh(_ key: String, _ time: Date) -> Double? {
        guard let o = obd[key], abs(time.timeIntervalSince(o.time)) <= settings.obdFreshness else { return nil }
        return o.value
    }

    // MARK: GPS

    /// - Parameters:
    ///   - speedMps: GPS speed, negative or nil when unknown.
    ///   - horizontalAccuracy / verticalAccuracy: metres; negative means invalid (CoreLocation convention).
    public mutating func addLocation(latitude: Double, longitude: Double, altitude: Double?,
                                     horizontalAccuracy: Double, verticalAccuracy: Double,
                                     speedMps: Double?, at time: Date) {
        guard horizontalAccuracy >= 0, horizontalAccuracy <= settings.maxHorizontalAccuracy,
              (-90...90).contains(latitude), (-180...180).contains(longitude) else { return }
        if let last = lastFix, time <= last.time { return }

        let gpsKmh = speedMps.flatMap { $0 >= 0 ? $0 * 3.6 : nil }
        let speed = fresh("speed", time) ?? gpsKmh
        var s = trip.summary

        if let last = lastFix {
            let d = Self.distanceMetres(last.lat, last.lon, latitude, longitude)
            // Parked: GPS wanders by a few metres; do not count that as driving.
            let moving = (speed ?? 0) >= settings.stopSpeedKmh || d > max(horizontalAccuracy, 10)
            if moving { s.distanceKm += d / 1000 }
            s.duration = time.timeIntervalSince(trip.start)
        }
        if let gpsKmh, fresh("speed", time) == nil { s.maxSpeedKmh = max(s.maxSpeedKmh, gpsKmh) }

        var alt: Double?
        if let a = altitude, verticalAccuracy >= 0, verticalAccuracy <= settings.maxVerticalAccuracy {
            alt = a
            s.minAltitude = min(s.minAltitude ?? a, a)
            s.maxAltitude = max(s.maxAltitude ?? a, a)
            if let ref = elevationRef {
                if a - ref >= settings.elevationThreshold {
                    s.elevationGain += a - ref; elevationRef = a
                } else if ref - a >= settings.elevationThreshold {
                    s.elevationLoss += ref - a; elevationRef = a
                }
            } else {
                elevationRef = a
            }
        }
        trip.summary = s
        lastFix = (latitude, longitude, time)

        if let speed { updateMotion(speedKmh: speed, at: time, location: (latitude, longitude)) }
        trip.points.append(TripPoint(time: time, latitude: latitude, longitude: longitude, altitude: alt,
                                     speedKmh: speed, distanceKm: s.distanceKm, mapKpa: fresh("map", time),
                                     boostKpa: fresh("boost", time), rpm: fresh("rpm", time),
                                     litresPerHour: fresh("lph", time)))
    }

    // MARK: Stops

    private mutating func updateMotion(speedKmh: Double, at time: Date, location: (Double, Double)?) {
        defer { lastMotionTime = time }
        if let loc = location, isStopped || stoppedSince != nil, stopLocation == nil { stopLocation = loc }
        let dt = lastMotionTime.map { max(0, min(time.timeIntervalSince($0), settings.maxFuelGap)) } ?? 0
        if isStopped || (stoppedSince != nil && speedKmh < settings.resumeSpeedKmh) {
            trip.summary.stoppedTime += dt
        } else {
            trip.summary.movingTime += dt
        }
        if speedKmh < settings.stopSpeedKmh {
            if stoppedSince == nil {
                stoppedSince = time
                stopLocation = location ?? lastFix.map { ($0.lat, $0.lon) }
            }
            if !isStopped, let since = stoppedSince, time.timeIntervalSince(since) >= settings.minStopDuration {
                isStopped = true
            }
        } else if speedKmh >= settings.resumeSpeedKmh {
            if isStopped, let since = stoppedSince, let loc = stopLocation {
                trip.stops.append(TripStop(start: since, end: time, latitude: loc.0, longitude: loc.1))
                trip.summary.stopCount = trip.stops.count
            }
            isStopped = false
            stoppedSince = nil
            stopLocation = nil
        }
    }

    /// A stop still in progress, for live display.
    public var currentStop: TripStop? {
        guard isStopped, let since = stoppedSince, let loc = stopLocation ?? lastFix.map({ ($0.lat, $0.lon) }) else { return nil }
        return TripStop(start: since, end: lastMotionTime ?? since, latitude: loc.0, longitude: loc.1)
    }

    /// Closes the trip (an unfinished stop is kept) and returns it.
    public mutating func finish(at time: Date = Date()) -> RecordedTrip {
        if let stop = currentStop {
            trip.stops.append(TripStop(start: stop.start, end: time, latitude: stop.latitude, longitude: stop.longitude))
            trip.summary.stopCount = trip.stops.count
        }
        trip.end = time
        trip.summary.duration = time.timeIntervalSince(trip.start)
        return trip
    }

    /// Great-circle distance (haversine), metres.
    public static func distanceMetres(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let r = 6_371_008.8
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dp = (lat2 - lat1) * .pi / 180, dl = (lon2 - lon1) * .pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * atan2(sqrt(a), sqrt(1 - a))
    }
}

// MARK: - Export and storage

public enum TripExport {
    /// GPX 1.1 track; engine data goes in a namespaced extension per point (ignored by viewers
    /// that do not know it, kept for tools that do).
    public static func gpx(_ t: RecordedTrip) -> String {
        let iso = ISO8601DateFormatter()
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="OBD" xmlns="http://www.topografix.com/GPX/1/1" xmlns:obd="urn:obd:trip:1">
        <metadata><name>\(xml(t.name))</name><time>\(iso.string(from: t.start))</time></metadata>
        <trk><name>\(xml(t.name))</name><trkseg>

        """
        for p in t.points {
            out += "<trkpt lat=\"\(p.latitude)\" lon=\"\(p.longitude)\">"
            if let a = p.altitude { out += "<ele>\(String(format: "%.1f", a))</ele>" }
            out += "<time>\(iso.string(from: p.time))</time>"
            var ext = ""
            if let v = p.speedKmh { ext += "<obd:speed>\(String(format: "%.1f", v))</obd:speed>" }
            if let v = p.mapKpa { ext += "<obd:map>\(String(format: "%.1f", v))</obd:map>" }
            if let v = p.boostKpa { ext += "<obd:boost>\(String(format: "%.1f", v))</obd:boost>" }
            if let v = p.rpm { ext += "<obd:rpm>\(Int(v.rounded()))</obd:rpm>" }
            if let v = p.litresPerHour { ext += "<obd:fuel_lph>\(String(format: "%.2f", v))</obd:fuel_lph>" }
            if !ext.isEmpty { out += "<extensions>\(ext)</extensions>" }
            out += "</trkpt>\n"
        }
        out += "</trkseg></trk>\n"
        for s in t.stops {
            out += "<wpt lat=\"\(s.latitude)\" lon=\"\(s.longitude)\"><time>\(iso.string(from: s.start))</time>"
                + "<name>Stop \(Int(s.duration / 60)) min</name></wpt>\n"
        }
        return out + "</gpx>\n"
    }

    public static func csv(_ t: RecordedTrip) -> String {
        let iso = ISO8601DateFormatter()
        func f(_ v: Double?, _ d: Int) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "" }
        var out = "time,latitude,longitude,altitude_m,distance_km,speed_kmh,map_kpa,boost_kpa,rpm,fuel_lph\n"
        for p in t.points {
            out += [iso.string(from: p.time), String(p.latitude), String(p.longitude), f(p.altitude, 1),
                    f(p.distanceKm, 3), f(p.speedKmh, 1), f(p.mapKpa, 1), f(p.boostKpa, 1), f(p.rpm, 0),
                    f(p.litresPerHour, 2)].joined(separator: ",") + "\n"
        }
        return out
    }

    static func xml(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Saved trips, one JSON file each (Application Support/Trips).
public struct TripStore: Sendable {
    public let directory: URL

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Trips", isDirectory: true)
        self.directory = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    public func save(_ t: RecordedTrip) throws {
        try Self.encoder.encode(t).write(to: directory.appendingPathComponent(t.id.uuidString + ".json"), options: .atomic)
    }

    /// Newest first.
    public func all() -> [RecordedTrip] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? Self.decoder.decode(RecordedTrip.self, from: Data(contentsOf: $0)) }
            .sorted { $0.start > $1.start }
    }

    public func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString + ".json"))
    }
}

/// Turn-by-turn is handed to Google Maps: the Google Maps app when installed
/// (`comgooglemaps://`, also shown on the CarPlay screen), otherwise Google Maps on the web.
/// Uses Google's documented URL schemes; no API key is needed.
public enum MapsLink {
    public static func googleMaps(destination: String, app: Bool) -> URL? {
        let q = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        return build(q, app: app)
    }

    public static func googleMaps(latitude: Double, longitude: Double, app: Bool) -> URL? {
        build("\(latitude),\(longitude)", app: app)
    }

    private static func build(_ dest: String, app: Bool) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?+#")
        guard let d = dest.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: app ? "comgooglemaps://?daddr=\(d)&directionsmode=driving"
                               : "https://www.google.com/maps/dir/?api=1&destination=\(d)&travelmode=driving")
    }
}
