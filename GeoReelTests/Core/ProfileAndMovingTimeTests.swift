import XCTest
import GeoReelCore

final class MovingTimeTests: XCTestCase {
    func testFixtureMovingTimeExcludesTheStop() {
        let stats = RouteStatistics(samples: MockTripFixture.trip.samples)
        XCTAssertEqual(stats.movingTime, stats.duration - 15 * 60, accuracy: 1)
        XCTAssertGreaterThan(stats.movingAverageSpeed, stats.averageSpeed)
        XCTAssertEqual(stats.movingAverageSpeed, stats.distanceMeters / stats.movingTime, accuracy: 1e-9)
    }

    func testLivePipelineMovingTimeMatchesCleanRoute() {
        let trip = NoisyTripFixture.oneHertz()
        var pipeline = TripRecordingPipeline(mode: .driving)
        for s in trip.noisy { _ = pipeline.process(ReceivedFix(sample: s, receivedAt: s.timestamp)) }
        let clean = RouteStatistics(samples: trip.clean)
        XCTAssertEqual(pipeline.statistics.statistics.movingTime, clean.movingTime, accuracy: clean.movingTime * 0.02)
        XCTAssertEqual(clean.duration - clean.movingTime, 15 * 60, accuracy: 5)
    }

    func testEmptyHasNoMovingSpeed() {
        XCTAssertEqual(RouteStatistics.empty.movingTime, 0)
        XCTAssertEqual(RouteStatistics.empty.movingAverageSpeed, 0)
    }
}

final class ElevationProfileTests: XCTestCase {
    func testFixtureProfile() throws {
        let samples = MockTripFixture.trip.samples
        let profile = ElevationProfile(samples: samples, pointCount: 200)
        XCTAssertEqual(profile.points.count, 200)
        XCTAssertEqual(profile.totalDistance, RouteTimeline(samples: samples).totalDistance, accuracy: 1e-6)
        XCTAssertEqual(profile.points.first?.altitude, samples.first?.altitude)
        XCTAssertEqual(try XCTUnwrap(profile.points.last?.altitude), try XCTUnwrap(samples.last?.altitude), accuracy: 1e-6)
        XCTAssertGreaterThan(try XCTUnwrap(profile.maxAltitude), 3_600)
        let distances = profile.points.map(\.distance)
        XCTAssertEqual(distances, distances.sorted())
        let times = profile.points.map(\.timestamp)
        XCTAssertEqual(times, times.sorted())
        // Evenly spaced.
        let step = profile.totalDistance / 199
        XCTAssertEqual(profile.points[100].distance, 100 * step, accuracy: 1e-6)
    }

    func testAltitudeLookupInterpolatesAndClamps() throws {
        let t0 = Date(timeIntervalSince1970: 0)
        let samples = [
            RouteSample(coordinate: .init(latitude: 0, longitude: 0), altitude: 100, timestamp: t0),
            RouteSample(coordinate: .init(latitude: 0.01, longitude: 0), altitude: 300, timestamp: t0 + 100),
        ]
        let profile = ElevationProfile(samples: samples, pointCount: 11)
        let half = profile.totalDistance / 2
        XCTAssertEqual(try XCTUnwrap(profile.altitude(atDistance: half)), 200, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(profile.altitude(atDistance: half * 0.3)), 130, accuracy: 1e-6)
        XCTAssertEqual(profile.altitude(atDistance: -5), 100)
        XCTAssertEqual(profile.altitude(atDistance: 1e9), 300)
        XCTAssertEqual(profile.points[5].timestamp.timeIntervalSince(t0), 50, accuracy: 1e-6)
    }

    func testDegenerateInputs() {
        XCTAssertTrue(ElevationProfile(samples: []).points.isEmpty)
        XCTAssertNil(ElevationProfile(samples: []).altitude(atDistance: 0))
        let parked = [RouteSample(coordinate: .init(latitude: 1, longitude: 1), altitude: 50, timestamp: .init(timeIntervalSince1970: 0)),
                      RouteSample(coordinate: .init(latitude: 1, longitude: 1), altitude: 52, timestamp: .init(timeIntervalSince1970: 60))]
        XCTAssertEqual(ElevationProfile(samples: parked).points.count, 1)
    }
}
