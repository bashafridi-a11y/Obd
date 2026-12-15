import XCTest
import GeoReelCore

final class GeoMathTests: XCTestCase {
    func testHaversineKnownDistance() {
        // Paris → London ≈ 343.5 km.
        let paris = GeoCoordinate(latitude: 48.8566, longitude: 2.3522)
        let london = GeoCoordinate(latitude: 51.5074, longitude: -0.1278)
        XCTAssertEqual(GeoMath.distance(from: paris, to: london), 343_500, accuracy: 1_500)
        XCTAssertEqual(GeoMath.distance(from: paris, to: paris), 0)
    }

    func testOneDegreeOfLatitude() {
        let d = GeoMath.distance(from: .init(latitude: 0, longitude: 0), to: .init(latitude: 1, longitude: 0))
        XCTAssertEqual(d, 111_195, accuracy: 5)
    }

    func testBearings() {
        let origin = GeoCoordinate(latitude: 0, longitude: 0)
        XCTAssertEqual(GeoMath.initialBearing(from: origin, to: .init(latitude: 1, longitude: 0)), 0, accuracy: 1e-9)
        XCTAssertEqual(GeoMath.initialBearing(from: origin, to: .init(latitude: 0, longitude: 1)), 90, accuracy: 1e-9)
        XCTAssertEqual(GeoMath.initialBearing(from: origin, to: .init(latitude: -1, longitude: 0)), 180, accuracy: 1e-9)
        XCTAssertEqual(GeoMath.initialBearing(from: origin, to: .init(latitude: 0, longitude: -1)), 270, accuracy: 1e-9)
    }

    func testInterpolationCrossesAntimeridianTheShortWay() {
        let mid = GeoMath.interpolate(from: .init(latitude: 0, longitude: 179), to: .init(latitude: 0, longitude: -179), fraction: 0.5)
        XCTAssertEqual(abs(mid.longitude), 180, accuracy: 1e-9)
        let quarter = GeoMath.interpolate(from: .init(latitude: 0, longitude: 179), to: .init(latitude: 0, longitude: -179), fraction: 0.75)
        XCTAssertEqual(quarter.longitude, -179.5, accuracy: 1e-9)
    }
}

final class RouteStatisticsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    private func sample(_ lat: Double, _ alt: Double, _ t: TimeInterval, speed: Double = -1) -> RouteSample {
        RouteSample(coordinate: .init(latitude: lat, longitude: 0), altitude: alt, speed: speed, timestamp: t0 + t)
    }

    func testDistanceDurationAndAverageSpeed() {
        let stats = RouteStatistics(samples: [sample(0, 0, 0), sample(0.01, 0, 100), sample(0.02, 0, 200)])
        XCTAssertEqual(stats.distanceMeters, 2_223.9, accuracy: 1)
        XCTAssertEqual(stats.duration, 200)
        XCTAssertEqual(stats.averageSpeed, stats.distanceMeters / 200, accuracy: 1e-9)
        XCTAssertEqual(stats.maxSpeed, 1_111.95 / 100, accuracy: 0.01, "derived from segments when fixes report no speed")
    }

    func testElevationHysteresisIgnoresJitter() {
        // ±2 m jitter around 100 m, then a real 50 m climb and 20 m descent.
        let alts: [Double] = [100, 102, 99, 101, 98, 100, 150, 148, 151, 130]
        let samples = alts.enumerated().map { sample(0, $1, Double($0) * 10) }
        let stats = RouteStatistics(samples: samples)
        // The reference stays at 100 through the jitter, then 100 → 150 counts as gain and
        // 150 → 130 as loss; 148/151 are within the band.
        XCTAssertEqual(stats.elevationGainMeters, 50, accuracy: 1e-9)
        XCTAssertEqual(stats.elevationLossMeters, 20, accuracy: 1e-9)
        XCTAssertEqual(stats.minAltitude, 98)
        XCTAssertEqual(stats.maxAltitude, 151)
    }

    func testUnsortedInputAndReportedMaxSpeed() {
        let stats = RouteStatistics(samples: [sample(0.02, 0, 200, speed: 9), sample(0, 0, 0, speed: 4), sample(0.01, 0, 100, speed: 12)])
        XCTAssertEqual(stats.duration, 200)
        XCTAssertEqual(stats.maxSpeed, 12)
    }

    func testEmpty() {
        XCTAssertEqual(RouteStatistics.empty.distanceMeters, 0)
        XCTAssertNil(RouteStatistics.empty.maxAltitude)
    }
}

final class RouteTimelineTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private lazy var timeline = RouteTimeline(samples: [
        RouteSample(coordinate: .init(latitude: 0.02, longitude: 0), altitude: 300, timestamp: t0 + 200),
        RouteSample(coordinate: .init(latitude: 0, longitude: 0), altitude: 100, timestamp: t0),
        RouteSample(coordinate: .init(latitude: 0.01, longitude: 0), altitude: 200, timestamp: t0 + 100),
    ])

    func testSortsAndAccumulatesDistance() {
        XCTAssertEqual(timeline.samples.map(\.altitude), [100, 200, 300])
        XCTAssertEqual(timeline.cumulativeDistances[0], 0)
        XCTAssertEqual(timeline.totalDistance, 2_223.9, accuracy: 1)
    }

    func testInterpolatesBetweenFixes() throws {
        let p = try XCTUnwrap(timeline.position(at: t0 + 150))
        XCTAssertEqual(p.segmentIndex, 1)
        XCTAssertEqual(p.fraction, 0.5, accuracy: 1e-9)
        XCTAssertEqual(p.coordinate.latitude, 0.015, accuracy: 1e-9)
        XCTAssertEqual(p.altitude, 250, accuracy: 1e-9)
        XCTAssertEqual(p.distanceAlongRoute, timeline.totalDistance * 0.75, accuracy: 1)
        XCTAssertFalse(p.isClamped)
    }

    func testExactFixAndClamping() throws {
        XCTAssertEqual(try XCTUnwrap(timeline.position(at: t0 + 100)).coordinate.latitude, 0.01, accuracy: 1e-12)
        let before = try XCTUnwrap(timeline.position(at: t0 - 50))
        XCTAssertTrue(before.isClamped)
        XCTAssertEqual(before.coordinate.latitude, 0)
        let after = try XCTUnwrap(timeline.position(at: t0 + 500))
        XCTAssertTrue(after.isClamped)
        XCTAssertEqual(after.coordinate.latitude, 0.02)
        XCTAssertFalse(try XCTUnwrap(timeline.position(at: t0 + 200)).isClamped)
    }

    func testNearestSampleByTimeAndPlace() {
        XCTAssertEqual(timeline.nearestSampleIndex(to: t0 + 40), 0)
        XCTAssertEqual(timeline.nearestSampleIndex(to: t0 + 60), 1)
        XCTAssertEqual(timeline.nearestSampleIndex(to: t0 + 9_999), 2)
        XCTAssertEqual(timeline.nearestSampleIndex(to: GeoCoordinate(latitude: 0.0112, longitude: 0.001)), 1)
        XCTAssertNil(RouteTimeline(samples: []).position(at: t0))
    }

    func testPositionByDistanceFraction() throws {
        let mid = try XCTUnwrap(timeline.position(atDistanceFraction: 0.5))
        XCTAssertEqual(mid.coordinate.latitude, 0.01, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(timeline.position(atDistanceFraction: 1)).coordinate.latitude, 0.02, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(timeline.position(atDistanceFraction: -3)).coordinate.latitude, 0, accuracy: 1e-9)
    }
}

final class PolylineSimplifierTests: XCTestCase {
    func testCollinearPointsCollapseToEndpoints() {
        let line = (0...20).map { GeoCoordinate(latitude: Double($0) * 0.001, longitude: 0) }
        XCTAssertEqual(PolylineSimplifier.simplifiedIndices(of: line, toleranceMeters: 1), [0, 20])
    }

    func testKeepsCornerBeyondTolerance() {
        // An L: north 1.1 km, then east 1.1 km.
        var path = (0...10).map { GeoCoordinate(latitude: Double($0) * 0.001, longitude: 0) }
        path += (1...10).map { GeoCoordinate(latitude: 0.01, longitude: Double($0) * 0.001) }
        XCTAssertEqual(PolylineSimplifier.simplifiedIndices(of: path, toleranceMeters: 5), [0, 10, 20])
    }

    func testSmallWiggleBelowToleranceDropped() {
        let path = [GeoCoordinate(latitude: 0, longitude: 0), .init(latitude: 0.005, longitude: 0.00002), .init(latitude: 0.01, longitude: 0)]
        XCTAssertEqual(PolylineSimplifier.simplifiedIndices(of: path, toleranceMeters: 5), [0, 2])     // ~2 m off-line
        XCTAssertEqual(PolylineSimplifier.simplifiedIndices(of: path, toleranceMeters: 1), [0, 1, 2])
    }

    func testClosedLoopKeepsFarPoint() {
        let loop = [GeoCoordinate(latitude: 0, longitude: 0), .init(latitude: 0.01, longitude: 0), .init(latitude: 0, longitude: 0)]
        XCTAssertEqual(PolylineSimplifier.simplifiedIndices(of: loop, toleranceMeters: 10), [0, 1, 2])
    }

    func testSimplifiesFixtureButKeepsEnds() {
        let samples = MockTripFixture.trip.samples
        let simplified = PolylineSimplifier.simplify(samples, toleranceMeters: 50)
        XCTAssertLessThan(simplified.count, samples.count)
        XCTAssertEqual(simplified.first, samples.first)
        XCTAssertEqual(simplified.last, samples.last)
    }
}
