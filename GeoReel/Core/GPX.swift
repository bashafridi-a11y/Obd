import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A named, time-stamped track read from or written to GPX 1.1.
public struct GPXTrack: Equatable, Sendable {
    public var name: String?
    public var samples: [RouteSample]

    public init(name: String?, samples: [RouteSample]) {
        self.name = name
        self.samples = samples
    }
}

public enum GPXError: Error, Equatable {
    case malformed(String)
    case pointMissingTime(index: Int)
    case noPoints
}

public enum GPX {
    public enum Style: Sendable {
        /// `<trk><trkseg><trkpt>`: the standard track form most tools exchange.
        case track
        /// Top-level `<wpt>` elements with `<time>`: the form Xcode's location simulation plays back.
        case xcodeWaypoints
    }

    public static func encode(_ track: GPXTrack, style: Style = .track, creator: String = "GeoReel") -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="\#(escape(creator))" xmlns="http://www.topografix.com/GPX/1/1">"#,
        ]
        func point(_ tag: String, _ s: RouteSample, indent: String) -> String {
            var line = indent + "<\(tag) lat=\"\(String(format: "%.7f", s.coordinate.latitude))\" lon=\"\(String(format: "%.7f", s.coordinate.longitude))\">"
            line += "<ele>\(String(format: "%.1f", s.altitude))</ele>"
            line += "<time>\(iso.string(from: s.timestamp))</time>"
            line += "</\(tag)>"
            return line
        }
        switch style {
        case .track:
            lines.append("  <trk>")
            if let name = track.name { lines.append("    <name>\(escape(name))</name>") }
            lines.append("    <trkseg>")
            lines += track.samples.map { point("trkpt", $0, indent: "      ") }
            lines += ["    </trkseg>", "  </trk>"]
        case .xcodeWaypoints:
            if let name = track.name { lines.append("  <metadata><name>\(escape(name))</name></metadata>") }
            lines += track.samples.map { point("wpt", $0, indent: "  ") }
        }
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Reads `trkpt`, `rtept` and `wpt` points (in document order). Every point needs a `<time>`.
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
        guard !delegate.samples.isEmpty else { throw GPXError.noPoints }
        return GPXTrack(name: delegate.name, samples: delegate.samples)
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

private final class GPXParserDelegate: NSObject, XMLParserDelegate {
    private static let pointTags: Set<String> = ["trkpt", "rtept", "wpt"]

    var name: String?
    var samples: [RouteSample] = []
    var error: GPXError?

    private var current: (lat: Double, lon: Double, ele: Double?, time: Date?, speed: Double?)?
    private var text = ""
    private var pointCount = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        text = ""
        guard Self.pointTags.contains(elementName) else { return }
        guard let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init) else {
            error = error ?? .malformed("\(elementName) without numeric lat/lon at line \(parser.lineNumber)")
            parser.abortParsing()
            return
        }
        current = (lat, lon, nil, nil, nil)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { text = "" }
        if current == nil {
            if elementName == "name", name == nil, !value.isEmpty { name = value }
            return
        }
        switch elementName {
        case "ele": current?.ele = Double(value)
        case "time": current?.time = GPX.parseDate(value)
        case "speed": current?.speed = Double(value)
        case _ where Self.pointTags.contains(elementName):
            guard let point = current else { return }
            current = nil
            defer { pointCount += 1 }
            guard let time = point.time else {
                error = error ?? .pointMissingTime(index: pointCount)
                parser.abortParsing()
                return
            }
            samples.append(RouteSample(coordinate: GeoCoordinate(latitude: point.lat, longitude: point.lon),
                                       altitude: point.ele ?? 0, speed: point.speed ?? -1,
                                       horizontalAccuracy: 5, timestamp: time))
        default: break
        }
    }
}
