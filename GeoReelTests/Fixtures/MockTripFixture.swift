import Foundation
import GeoReelCore

/// The shared test trip: Trail Ridge Road, 50 GPS fixes, a 15-minute stop at the Alpine Visitor
/// Center and 6 media captures (2 videos; 2 captures without EXIF GPS).
///
/// `TrailRidgeRoad.gpx` next to this file is the same route in Xcode's waypoint format, for
/// Simulator location playback. Regenerate it after changing the generator:
///     GEOREEL_WRITE_FIXTURES=1 swift test --filter GeoReelTests.MockTripFixtureTests
enum MockTripFixture {
    static let trip = SimulatedTripGenerator.trailRidgeRoad()

    static var gpxURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("TrailRidgeRoad.gpx")
    }

    static var gpxString: String { GPX.encode(trip.gpxTrack, style: .xcodeWaypoints) }

    /// The route as JSON (ISO-8601 dates), for fixtures in other tools.
    static func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(trip.samples)
    }
}
