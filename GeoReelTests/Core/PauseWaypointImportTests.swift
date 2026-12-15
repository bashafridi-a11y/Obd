import XCTest
import GeoReelCore

final class PipelinePauseTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    /// Fixes 1 s apart moving north at 10 m/s from `startNorth`, climbing 1 m/s.
    private func leg(from second: Int, count: Int, startNorth: Double, startAltitude: Double) -> [RouteSample] {
        (0..<count).map { i in
            RouteSample(coordinate: GeoCoordinate(latitude: (startNorth + Double(i) * 10) / 111_195, longitude: 0),
                        altitude: startAltitude + Double(i), speed: 10, horizontalAccuracy: 5,
                        timestamp: t0 + Double(second + i))
        }
    }

    func testPausedFixesAreIgnoredAndTheGapCountsForNothing() {
        var pipeline = TripRecordingPipeline(mode: .driving)
        var saved: [RouteSample] = []
        for s in leg(from: 0, count: 120, startNorth: 0, startAltitude: 100) {
            saved += pipeline.process(ReceivedFix(sample: s, receivedAt: s.timestamp)).batch ?? []
        }
        let before = pipeline.statistics.statistics
        saved += pipeline.pause(at: t0 + 120)
        XCTAssertEqual(saved.count, 120, "pausing hands out the pending batch")
        XCTAssertTrue(pipeline.snapshot.isPaused)

        // Moved 5 km and climbed 500 m while paused; these fixes must be ignored.
        for s in leg(from: 125, count: 50, startNorth: 3_000, startAltitude: 400) {
            let output = pipeline.process(ReceivedFix(sample: s, receivedAt: s.timestamp))
            XCTAssertNil(output.decision)
            XCTAssertNil(output.batch)
        }
        XCTAssertEqual(pipeline.snapshot.acceptedFixCount, 120)
        XCTAssertEqual(pipeline.snapshot.rejectedFixCount, 0, "paused fixes aren't rejections")

        pipeline.resume(at: t0 + 600)
        XCTAssertEqual(pipeline.pauses, [DateInterval(start: t0 + 120, end: t0 + 600)])
        for s in leg(from: 600, count: 120, startNorth: 5_000, startAltitude: 600) {
            saved += pipeline.process(ReceivedFix(sample: s, receivedAt: s.timestamp)).batch ?? []
        }
        saved += pipeline.flush()
        XCTAssertEqual(saved.count, 240)

        let after = pipeline.statistics.statistics
        // Each leg is ~1 190 m and climbs ~119 m; the jump across the pause adds neither.
        XCTAssertEqual(after.distanceMeters, 2 * before.distanceMeters, accuracy: 60)
        XCTAssertLessThan(after.elevationGainMeters, 2 * 119 + 10)
        XCTAssertEqual(after.movingTime, 2 * before.movingTime, accuracy: 3)
    }

    func testPauseAndResumeAreIdempotent() {
        var pipeline = TripRecordingPipeline(mode: .walking)
        pipeline.resume(at: t0)                          // not paused: no-op
        XCTAssertTrue(pipeline.pauses.isEmpty)
        _ = pipeline.pause(at: t0)
        XCTAssertTrue(pipeline.pause(at: t0 + 5).isEmpty)
        pipeline.resume(at: t0 + 10)
        pipeline.resume(at: t0 + 20)
        XCTAssertEqual(pipeline.pauses, [DateInterval(start: t0, end: t0 + 10)])
    }
}

final class GPXWaypointsAndSegmentsTests: XCTestCase {
    func testRoundTripWithWaypointsAndSegments() throws {
        let samples = Array(MockTripFixture.trip.samples.prefix(10))
        let summit = Waypoint(name: "Summit & view", note: "Windy <very>", coordinate: samples[4].coordinate,
                              altitude: 3_700, timestamp: samples[4].timestamp)
        let undated = Waypoint(name: "Trailhead", coordinate: samples[0].coordinate)
        let track = GPXTrack(name: "Day", samples: samples, waypoints: [summit, undated], segmentStartIndices: [6])
        let decoded = try GPX.decode(Data(GPX.encode(track).utf8))

        XCTAssertEqual(decoded.name, "Day")
        XCTAssertEqual(decoded.samples.map(\.timestamp), samples.map(\.timestamp))
        XCTAssertEqual(decoded.segmentStartIndices, [6])
        XCTAssertEqual(decoded.segmentGaps, [DateInterval(start: samples[5].timestamp, end: samples[6].timestamp)])
        XCTAssertEqual(decoded.waypoints.count, 2)
        XCTAssertEqual(decoded.waypoints[0].name, "Summit & view")
        XCTAssertEqual(decoded.waypoints[0].note, "Windy <very>")
        XCTAssertEqual(try XCTUnwrap(decoded.waypoints[0].altitude), 3_700, accuracy: 0.05)
        XCTAssertEqual(decoded.waypoints[0].timestamp, samples[4].timestamp)
        XCTAssertEqual(decoded.waypoints[1].name, "Trailhead")
        XCTAssertNil(decoded.waypoints[1].timestamp)
    }

    func testWaypointOnlyFileIsTheRoute() throws {
        let decoded = try GPX.decode(Data(contentsOf: MockTripFixture.gpxURL))
        XCTAssertEqual(decoded.samples.count, 50)
        XCTAssertTrue(decoded.waypoints.isEmpty)
        XCTAssertTrue(decoded.segmentStartIndices.isEmpty)
    }

    func testTrackWithUntimedWaypointsIsFine() throws {
        let xml = """
        <gpx><wpt lat="1" lon="2"><name>Camp</name><cmt>by the lake</cmt></wpt>
        <trk><trkseg>
          <trkpt lat="1" lon="2"><time>2025-07-02T15:00:00Z</time></trkpt>
          <trkpt lat="1.001" lon="2"><time>2025-07-02T15:01:00Z</time></trkpt>
        </trkseg></trk></gpx>
        """
        let track = try GPX.decode(Data(xml.utf8))
        XCTAssertEqual(track.samples.count, 2)
        XCTAssertEqual(track.waypoints.map(\.name), ["Camp"])
        XCTAssertEqual(track.waypoints.first?.note, "by the lake")
    }

    func testUntimedTrackPointIsAnError() {
        let xml = #"<gpx><trk><trkseg><trkpt lat="1" lon="2"/><trkpt lat="1" lon="2"><time>2025-07-02T15:00:00Z</time></trkpt></trkseg></trk></gpx>"#
        XCTAssertThrowsError(try GPX.decode(Data(xml.utf8))) { XCTAssertEqual($0 as? GPXError, .pointMissingTime(index: 0)) }
    }
}

final class GPXTripImporterTests: XCTestCase {
    func testImportsFixtureLikeARecording() throws {
        let track = try GPX.decode(Data(contentsOf: MockTripFixture.gpxURL))
        let trip = try GPXTripImporter.importTrack(track)
        XCTAssertEqual(trip.mode, .driving)
        XCTAssertEqual(trip.name, "Trail Ridge Road")
        XCTAssertEqual(trip.samples.count, 50)
        XCTAssertEqual(trip.rejectedFixCount, 0)
        XCTAssertEqual(trip.startDate, MockTripFixture.trip.startDate)
        XCTAssertEqual(trip.endDate, MockTripFixture.trip.endDate)
        let reference = RouteStatistics(samples: MockTripFixture.trip.samples)
        XCTAssertEqual(trip.statistics.distanceMeters, reference.distanceMeters, accuracy: reference.distanceMeters * 0.02)
    }

    func testNoisyOneHertzImportMatchesLiveRecording() throws {
        let noisy = NoisyTripFixture.oneHertz()
        let decoded = try GPX.decode(Data(GPX.encode(GPXTrack(name: nil, samples: noisy.noisy)).utf8))
        let trip = try GPXTripImporter.importTrack(decoded, mode: .driving)
        let truth = GeoMath.pathLength(noisy.clean.map(\.coordinate))
        // GPX carries no accuracy, so far-off jumps are caught by the jump test only; still within 2 %.
        XCTAssertEqual(trip.statistics.distanceMeters, truth, accuracy: truth * 0.02)
        XCTAssertGreaterThan(trip.rejectedFixCount, 0)
    }

    func testSegmentsBecomePausesAndWaypointsCarryOver() throws {
        let samples = MockTripFixture.trip.samples
        let pin = Waypoint(name: "Lunch", coordinate: samples[20].coordinate)
        let track = GPXTrack(name: "Split", samples: samples, waypoints: [pin], segmentStartIndices: [25])
        let trip = try GPXTripImporter.importTrack(track)
        XCTAssertEqual(trip.pauses, [DateInterval(start: samples[24].timestamp, end: samples[25].timestamp)])
        XCTAssertEqual(trip.waypoints, [pin])
        // The segment gap (one ~1.1 km step) is not counted.
        let whole = try GPXTripImporter.importTrack(GPXTrack(name: nil, samples: samples))
        XCTAssertLessThan(trip.statistics.distanceMeters, whole.statistics.distanceMeters - 500)
    }

    func testModeSuggestionAndTooShort() throws {
        let t0 = Date(timeIntervalSince1970: 0)
        let walk = (0..<60).map { i in
            RouteSample(coordinate: GeoCoordinate(latitude: Double(i) * 1.4 / 111_195, longitude: 0), altitude: 0,
                        timestamp: t0 + Double(i))
        }
        XCTAssertEqual(GPXTripImporter.suggestedMode(for: walk), .walking)
        XCTAssertEqual(GPXTripImporter.suggestedMode(for: MockTripFixture.trip.samples), .driving)
        XCTAssertThrowsError(try GPXTripImporter.importTrack(GPXTrack(name: nil, samples: Array(walk.prefix(1))))) {
            XCTAssertEqual($0 as? GPXImportError, .tooFewPoints)
        }
    }
}
