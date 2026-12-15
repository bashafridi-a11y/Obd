import XCTest
import GeoReelCore

final class MockTripFixtureTests: XCTestCase {
    let trip = MockTripFixture.trip

    func testShape() {
        XCTAssertEqual(trip.samples.count, 50)
        XCTAssertEqual(trip.media.count, 6)
        XCTAssertEqual(trip.media.filter { $0.kind == .video }.count, 2)
        XCTAssertEqual(trip.media.filter { $0.embeddedCoordinate == nil }.count, 2)
        XCTAssertTrue(trip.media.filter { $0.kind == .video }.allSatisfy { ($0.duration ?? 0) > 0 })
    }

    func testTimestampsIncreaseAndMediaFallInsideTrip() {
        for i in 1..<trip.samples.count {
            XCTAssertGreaterThan(trip.samples[i].timestamp, trip.samples[i - 1].timestamp, "fix \(i)")
        }
        for capture in trip.media {
            XCTAssertTrue((trip.startDate...trip.endDate).contains(capture.timestamp), capture.identifier)
        }
        XCTAssertEqual(trip.media.map(\.timestamp), trip.media.map(\.timestamp).sorted())
    }

    func testIsAMountainCrossingWithAStop() {
        let stats = RouteStatistics(samples: trip.samples)
        XCTAssertEqual(stats.distanceMeters, 55_000, accuracy: 15_000)
        XCTAssertGreaterThan(stats.maxAltitude ?? 0, 3_600)
        XCTAssertGreaterThan(stats.elevationGainMeters, 1_300)
        XCTAssertGreaterThan(stats.elevationLossMeters, 1_000)
        // Stopped at the visitor center for 15 minutes.
        let gaps = zip(trip.samples, trip.samples.dropFirst()).map { $1.timestamp.timeIntervalSince($0.timestamp) }
        XCTAssertGreaterThanOrEqual(gaps.max() ?? 0, 15 * 60)
        XCTAssertTrue(trip.samples.contains { $0.speed == 0 })
        XCTAssertLessThan(stats.maxSpeed, 20)
        // Every fix inside Rocky Mountain National Park's bounding box.
        for s in trip.samples {
            XCTAssertTrue((40.2...40.5).contains(s.coordinate.latitude))
            XCTAssertTrue((-105.9 ... -105.5).contains(s.coordinate.longitude))
        }
    }

    func testEmbeddedMediaCoordinatesSitNearTheRoute() {
        let timeline = RouteTimeline(samples: trip.samples)
        for capture in trip.media {
            guard let coordinate = capture.embeddedCoordinate, let position = timeline.position(at: capture.timestamp) else { continue }
            XCTAssertLessThan(GeoMath.distance(from: coordinate, to: position.coordinate), 60, capture.identifier)
        }
    }

    func testDeterministic() {
        XCTAssertEqual(SimulatedTripGenerator.trailRidgeRoad().samples, trip.samples)
        XCTAssertEqual(SimulatedTripGenerator.trailRidgeRoad().media, trip.media)
    }

    func testJSONFixtureRoundTrips() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode([RouteSample].self, from: MockTripFixture.jsonData()), trip.samples)
    }

    /// The committed GPX must match the generator, so Simulator playback and tests agree.
    func testCommittedGPXMatchesGenerator() throws {
        if ProcessInfo.processInfo.environment["GEOREEL_WRITE_FIXTURES"] == "1" {
            try MockTripFixture.gpxString.write(to: MockTripFixture.gpxURL, atomically: true, encoding: .utf8)
        }
        let committed = try String(contentsOf: MockTripFixture.gpxURL, encoding: .utf8)
        XCTAssertEqual(committed, MockTripFixture.gpxString, "Regenerate with GEOREEL_WRITE_FIXTURES=1")
        let parsed = try GPX.decode(Data(committed.utf8))
        XCTAssertEqual(parsed.samples.count, 50)
        XCTAssertEqual(parsed.samples.map(\.timestamp), trip.samples.map(\.timestamp))
    }
}
