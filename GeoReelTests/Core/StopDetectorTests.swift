import XCTest
import GeoReelCore

final class StopDetectorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)

    /// Fixes every `interval` s; `offsets` are meters north of the origin.
    private func track(_ offsets: [Double], interval: TimeInterval) -> [RouteSample] {
        offsets.enumerated().map { i, north in
            RouteSample(coordinate: GeoCoordinate(latitude: north / 111_195, longitude: 0), altitude: 0,
                        timestamp: t0 + Double(i) * interval)
        }
    }

    func testFixtureHasExactlyTheVisitorCenterStop() throws {
        let stops = StopDetector.detectStops(in: MockTripFixture.trip.samples)
        let stop = try XCTUnwrap(stops.first)
        XCTAssertEqual(stops.count, 1)
        XCTAssertEqual(stop.duration, 15 * 60, accuracy: 1)
        XCTAssertLessThan(GeoMath.distance(from: stop.coordinate, to: SimulatedTripGenerator.alpineVisitorCenter), 1_000)
    }

    func testJitteryTenMinuteStopIsOneStop() throws {
        // Drive in, 21 fixes jittering within ±20 m over 10 minutes, drive out.
        let jitter = (0...20).map { 2_000 + 20 * sin(Double($0)) }
        let samples = track([0, 500, 1_000, 1_500] + jitter + [2_500, 3_000], interval: 30)
        let stops = StopDetector.detectStops(in: samples)
        XCTAssertEqual(stops.count, 1)
        let stop = try XCTUnwrap(stops.first)
        XCTAssertEqual(stop.duration, 600, accuracy: 1e-9)
        XCTAssertEqual(stop.sampleRange, 4...24)
        XCTAssertEqual(stop.coordinate.latitude * 111_195, 2_000, accuracy: 10)
    }

    func testShortStopsAndMovementAreIgnored() {
        // A 60 s red light.
        XCTAssertTrue(StopDetector.detectStops(in: track([0, 400, 800, 800, 800, 1_200], interval: 30)).isEmpty)
        // Steady driving.
        XCTAssertTrue(StopDetector.detectStops(in: track(stride(from: 0, to: 20_000, by: 400).map { $0 }, interval: 30)).isEmpty)
        XCTAssertTrue(StopDetector.detectStops(in: []).isEmpty)
    }

    func testSignalLossGapIsNotAStop() {
        // 20 minutes without fixes, but the next fix is 5 km further on.
        var samples = track([0, 400, 800], interval: 30)
        samples.append(RouteSample(coordinate: GeoCoordinate(latitude: 5_800 / 111_195, longitude: 0), altitude: 0,
                                   timestamp: t0 + 60 + 20 * 60))
        XCTAssertTrue(StopDetector.detectStops(in: samples).isEmpty)
    }

    func testThresholdsAreParameters() {
        let samples = track([0, 0, 0, 0, 1_000], interval: 60)          // 3 minutes parked
        XCTAssertTrue(StopDetector.detectStops(in: samples).isEmpty)
        XCTAssertEqual(StopDetector.detectStops(in: samples, minimumDuration: 120).count, 1)
        XCTAssertEqual(StopDetector.detectStops(in: track([0, 60, 0, 60, 0, 60, 0], interval: 60), radiusMeters: 50).count, 0)
        XCTAssertEqual(StopDetector.detectStops(in: track([0, 60, 0, 60, 0, 60, 0], interval: 60), radiusMeters: 75).count, 1)
    }
}
