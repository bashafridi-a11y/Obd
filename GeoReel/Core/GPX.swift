import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A named spot on or near the route: marked during recording, or a GPX `<wpt>`.
public struct Waypoint: Hashable, Codable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var note: String?
    public var coordinate: GeoCoordinate
    public var altitude: Double?
    /// When it was marked; GPX waypoints may not have one.
    public var timestamp: Date?

    public init(id: UUID = UUID(), name: String, note: String? = nil, coordinate: GeoCoordinate,
                altitude: Double? = nil, timestamp: Date? = nil) {
        self.id = id
        self.name = name
        self.note = note
        self.coordinate = coordinate
        self.altitude = altitude
        self.timestamp = timestamp
    }
}

/// A named, time-stamped track read from or written to GPX 1.1.
public struct GPXTrack: Equatable, Sendable {
    public var name: String?
    public var samples: [RouteSample]
    public var waypoints: [Waypoint]
    /// Indices into `samples` where a new `<trkseg>` starts (the first segment's 0 is omitted).
    /// Recorders start a new segment after a pause.
    public var segmentStartIndices: [Int]

    public init(name: String?, samples: [RouteSample], waypoints: [Waypoint] = [], segmentStartIndices: [Int] = []) {
        self.name = name
        self.samples = samples
        self.waypoints = waypoints
        self.segmentStartIndices = segmentStartIndices
    }

    /// The gaps between segments, as pauses.
    public var segmentGaps: [DateInterval] {
        segmentStartIndices.compactMap { i in
            guard i > 0, i < samples.count, samples[i].timestamp >= samples[i - 1].timestamp else { return nil }
            return DateInterval(start: samples[i - 1].timestamp, end: samples[i].timestamp)
        }
    }
}

public enum GPXError: Error, Equatable {
    case malformed(String)
    case pointMissingTime(index: Int)
    case noPoints
}

public enum GPX {
    public enum Style: Sendable {
        /// `<wpt>*` then `<trk><trkseg><trkpt>`: the standard form most tools exchange.
        case track
        /// Top-level `<wpt>` elements with `<time>` and nothing else: the form Xcode's location
        /// simulation plays back. Waypoints and segments are not written.
        case xcodeWaypoints
    }

    public static func encode(_ track: GPXTrack, style: Style = .track, creator: String = "GeoReel") -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="\#(escape(creator))" xmlns="http://www.topografix.com/GPX/1/1">"#,
        ]
        func open(_ tag: String, _ c: GeoCoordinate, indent: String) -> String {
            indent + "<\(tag) lat=\"\(String(format: "%.7f", c.latitude))\" lon=\"\(String(format: "%.7f", c.longitude))\">"
        }
        func point(_ tag: String, _ s: RouteSample, indent: String) -> String {
            open(tag, s.coordinate, indent: indent)
                + "<ele>\(String(format: "%.1f", s.altitude))</ele>"
                + "<time>\(iso.string(from: s.timestamp))</time>"
                + "</\(tag)>"
        }
        switch style {
        case .track:
            if let name = track.name { lines.append("  <metadata><name>\(escape(name))</name></metadata>") }
            for w in track.waypoints {
                var line = open("wpt", w.coordinate, indent: "  ")
                if let altitude = w.altitude { line += "<ele>\(String(format: "%.1f", altitude))</ele>" }
                if let time = w.timestamp { line += "<time>\(iso.string(from: time))</time>" }
                line += "<name>\(escape(w.name))</name>"
                if let note = w.note { line += "<desc>\(escape(note))</desc>" }
                lines.append(line + "</wpt>")
            }
            lines.append("  <trk>")
            if let name = track.name { lines.append("    <name>\(escape(name))</name>") }
            let starts = Set(track.segmentStartIndices.filter { $0 > 0 && $0 < track.samples.count })
            lines.append("    <trkseg>")
            for (i, sample) in track.samples.enumerated() {
                if starts.contains(i) { lines += ["    </trkseg>", "    <trkseg>"] }
                lines.append(point("trkpt", sample, indent: "      "))
            }
            lines += ["    </trkseg>", "  </trk>"]
        case .xcodeWaypoints:
            if let name = track.name { lines.append("  <metadata><name>\(escape(name))</name></metadata>") }
            lines += track.samples.map { point("wpt", $0, indent: "  ") }
        }
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Reads a GPX file.
    ///
    /// * With `<trkpt>`/`<rtept>` points, those are the route (each needs a `<time>`), segments
    ///   are recorded, and `<wpt>`s become waypoints.
    /// * With only `<wpt>`s (Xcode's simulation format), the waypoints are the route and each needs
    ///   a `<time>`.
    ///
    /// GPX 1.0 `<speed>` (m/s) is read when present.
    public static func decode(_ data: Data) throws -> GPXTrack {
        let delegate = GPXParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        let parsed = parser.parse()
        if let error = delegate.error { throw error }      // our own abort carries the specific reason
        guard parsed else {
            throw GPXError.malformed(parser.parserError.map { "\($0)" } ?? "line \(parser.lineNumber)")
        }

        if !delegate.routePoints.isEmpty {
            var samples: [RouteSample] = []
            for (index, point) in delegate.routePoints.enumerated() {
                guard let sample = point.sample else { throw GPXError.pointMissingTime(index: index) }
                samples.append(sample)
            }
            let waypoints = delegate.waypoints.map {
                Waypoint(name: $0.name ?? "Waypoint", note: $0.note,
                         coordinate: GeoCoordinate(latitude: $0.lat, longitude: $0.lon),
                         altitude: $0.ele, timestamp: $0.time)
            }
            return GPXTrack(name: delegate.name, samples: samples, waypoints: waypoints,
                            segmentStartIndices: delegate.segmentStarts.filter { $0 > 0 })
        }
        guard !delegate.waypoints.isEmpty else { throw GPXError.noPoints }
        var samples: [RouteSample] = []
        for (index, point) in delegate.waypoints.enumerated() {
            guard let sample = point.sample else { throw GPXError.pointMissingTime(index: index) }
            samples.append(sample)
        }
        return GPXTrack(name: delegate.name, samples: samples)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: text)
    }
}

private struct ParsedPoint {
    var lat: Double, lon: Double
    var ele: Double?, time: Date?, speed: Double?
    var name: String?, note: String?

    var sample: RouteSample? {
        guard let time else { return nil }
        return RouteSample(coordinate: GeoCoordinate(latitude: lat, longitude: lon), altitude: ele ?? 0,
                           speed: speed ?? -1, horizontalAccuracy: 5, timestamp: time)
    }
}

private final class GPXParserDelegate: NSObject, XMLParserDelegate {
    private static let routeTags: Set<String> = ["trkpt", "rtept"]

    var name: String?
    var routePoints: [ParsedPoint] = []
    var waypoints: [ParsedPoint] = []
    var segmentStarts: [Int] = []
    var error: GPXError?

    private var current: ParsedPoint?
    private var currentTag: String?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        text = ""
        if elementName == "trkseg" {
            segmentStarts.append(routePoints.count)
            return
        }
        guard Self.routeTags.contains(elementName) || elementName == "wpt" else { return }
        guard let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init) else {
            error = error ?? .malformed("\(elementName) without numeric lat/lon at line \(parser.lineNumber)")
            parser.abortParsing()
            return
        }
        current = ParsedPoint(lat: lat, lon: lon)
        currentTag = elementName
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { text = "" }
        guard current != nil else {
            if elementName == "name", name == nil, !value.isEmpty { name = value }
            return
        }
        switch elementName {
        case "ele": current?.ele = Double(value)
        case "time": current?.time = GPX.parseDate(value)
        case "speed": current?.speed = Double(value)
        case "name": current?.name = value.isEmpty ? nil : value
        case "desc", "cmt": if current?.note == nil, !value.isEmpty { current?.note = value }
        default:
            guard elementName == currentTag, let point = current else { return }
            if elementName == "wpt" { waypoints.append(point) } else { routePoints.append(point) }
            current = nil
            currentTag = nil
        }
    }
}
