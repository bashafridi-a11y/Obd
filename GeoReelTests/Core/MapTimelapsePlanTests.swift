import XCTest
import GeoReelCore

final class MapTimelapsePlanTests: XCTestCase {
    private let trip = MockTripFixture.trip

    private var pins: [TimelapsePin] {
        MediaMatcher().match(trip.media.map(MediaAssetDescriptor.init), route: trip.samples).matched.map {
            TimelapsePin(id: $0.id, coordinate: $0.coordinate, routeDistance: $0.routeDistance, kind: $0.asset.kind)
        }
    }

    private func makePlan(_ configuration: MapTimelapseConfiguration = MapTimelapseConfiguration(),
                          pauses: [DateInterval] = []) throws -> MapTimelapsePlan {
        try XCTUnwrap(MapTimelapsePlan(route: trip.samples, pauses: pauses, pins: pins, configuration: configuration))
    }

    func testMercatorRoundTripAndKnownValues() {
        let origin = WebMercator.project(GeoCoordinate(latitude: 0, longitude: 0))
        XCTAssertEqual(origin.x, 0.5, accuracy: 1e-12)
        XCTAssertEqual(origin.y, 0.5, accuracy: 1e-12)
        XCTAssertEqual(WebMercator.project(GeoCoordinate(latitude: WebMercator.maxLatitude, longitude: -180)).y, 0, accuracy: 1e-8)
        for sample in trip.samples {
            let back = WebMercator.unproject(WebMercator.project(sample.coordinate))
            XCTAssertEqual(back.latitude, sample.coordinate.latitude, accuracy: 1e-9)
            XCTAssertEqual(back.longitude, sample.coordinate.longitude, accuracy: 1e-9)
        }
    }

    func testSnapshotIsPortraitMaxSizeAndContainsTheRouteAndPins() throws {
        let plan = try makePlan()
        XCTAssertEqual(plan.snapshot.pixelHeight, 4096)
        XCTAssertEqual(plan.snapshot.pixelWidth, 2304)
        // Square pixels: the map rect has the pixel aspect ratio.
        XCTAssertEqual(plan.snapshot.mapRect.width / plan.snapshot.mapRect.height, 2304.0 / 4096.0, accuracy: 1e-12)
        let inner = PixelRect(x: 100, y: 100, width: 2304 - 200, height: 4096 - 200)
        for coordinate in trip.samples.map(\.coordinate) + pins.map(\.coordinate) {
            XCTAssertTrue(inner.contains(plan.snapshot.pixel(for: coordinate)), "padding keeps the route off the edges")
        }
        XCTAssertEqual(plan.snapshot.cacheKey, try makePlan().snapshot.cacheKey, "deterministic cache key")
    }

    func testFrameCountAndOverviewAtBothEnds() throws {
        let plan = try makePlan()
        XCTAssertEqual(plan.frameCount, 360)
        let first = plan.frame(at: 0), last = plan.frame(at: plan.frameCount - 1)
        XCTAssertEqual(first.crop, plan.snapshot.bounds)
        XCTAssertEqual(last.crop, plan.snapshot.bounds)
        XCTAssertNil(first.head)
        XCTAssertTrue(first.revealedPaths.isEmpty)
        XCTAssertTrue(first.pins.isEmpty)
        XCTAssertEqual(last.revealedDistance, plan.totalDistance, accuracy: 1e-6)
        XCTAssertEqual(last.pins.map(\.pin.id), pins.sorted { $0.routeDistance < $1.routeDistance }.map(\.id))
        XCTAssertTrue(last.pins.allSatisfy { $0.scale == 1 })
        XCTAssertEqual(MapTimelapseConfiguration(framesPerSecond: 30, duration: 2.5).frameCount, 75)
    }

    func testCropKeepsAspectStaysInsideAndFollowsAtOneToOnePixels() throws {
        let plan = try makePlan()
        var minHeight = Double.infinity
        for index in 0..<plan.frameCount {
            let frame = plan.frame(at: index)
            XCTAssertEqual(frame.crop.width / frame.crop.height, 1080.0 / 1920.0, accuracy: 1e-3)
            XCTAssertTrue(plan.snapshot.bounds.contains(frame.crop), "frame \(index)")
            minHeight = min(minHeight, frame.crop.height)
            // While zoomed in, the drawing head is on screen.
            if let head = frame.head, frame.crop.height < 2400 {
                XCTAssertTrue(frame.crop.contains(head), "head off screen at frame \(index)")
            }
        }
        XCTAssertEqual(minHeight, 1920, accuracy: 1e-6, "full zoom never upscales the snapshot")
    }

    func testRevealIsMonotonicAndConstantSpeedWhileCruising() throws {
        let plan = try makePlan()
        let distances = (0..<plan.frameCount).map { plan.frame(at: $0).revealedDistance }
        for (a, b) in zip(distances, distances.dropFirst()) { XCTAssertGreaterThanOrEqual(b, a) }
        // Cruise: the middle half of the reveal window (frames 140...220 of 360).
        let steps = zip(distances[140...220], distances[141...221]).map { $1 - $0 }
        let mean = steps.reduce(0, +) / Double(steps.count)
        XCTAssertGreaterThan(mean, 0)
        for step in steps { XCTAssertEqual(step, mean, accuracy: mean * 1e-6) }
        XCTAssertEqual(MapTimelapsePlan.revealFraction(at: 0), 0)
        XCTAssertEqual(MapTimelapsePlan.revealFraction(at: 1), 1)
    }

    func testCameraMovesSmoothly() throws {
        let plan = try makePlan()
        var previous = plan.frame(at: 0).crop
        var maxCenterJump = 0.0, maxSizeRatio = 1.0
        for index in 1..<plan.frameCount {
            let crop = plan.frame(at: index).crop
            maxCenterJump = max(maxCenterJump, PixelPoint(x: crop.midX, y: crop.midY)
                .distance(to: PixelPoint(x: previous.midX, y: previous.midY)))
            maxSizeRatio = max(maxSizeRatio, max(crop.height / previous.height, previous.height / crop.height))
            previous = crop
        }
        // In output pixels at full zoom a 60-px step per frame is a fast but readable pan.
        XCTAssertLessThan(maxCenterJump, 60)
        XCTAssertLessThan(maxSizeRatio, 1.03, "zoom changes by < 3 % per frame")
    }

    func testPinsPopInInRouteOrder() throws {
        let plan = try makePlan()
        var appeared: [String] = []
        for index in 0..<plan.frameCount {
            let frame = plan.frame(at: index)
            for (pin, _, scale) in frame.pins where !appeared.contains(pin.id) {
                appeared.append(pin.id)
                XCTAssertLessThan(scale, 1, "\(pin.id) pops in rather than appearing at full size")
            }
            XCTAssertTrue(frame.pins.allSatisfy { $0.pin.routeDistance <= frame.revealedDistance })
        }
        XCTAssertEqual(appeared, plan.pins.map(\.id))
        // easeOutBack overshoots, then settles at 1.
        XCTAssertGreaterThan((0...20).map { MapTimelapsePlan.easeOutBack(Double($0) / 20) }.max()!, 1)
        XCTAssertEqual(MapTimelapsePlan.easeOutBack(1), 1, accuracy: 1e-12)
    }

    func testRevealedPathEndsAtTheHeadAndSplitsAtPauses() throws {
        let route = trip.samples
        let pause = DateInterval(start: route[24].timestamp.addingTimeInterval(1), end: route[25].timestamp)
        let plan = try makePlan(pauses: [pause])
        let middle = plan.frame(at: 180)
        XCTAssertEqual(try XCTUnwrap(middle.revealedPaths.last?.last), try XCTUnwrap(middle.head))
        let last = plan.frame(at: plan.frameCount - 1)
        XCTAssertEqual(last.revealedPaths.count, 2)
        XCTAssertEqual(last.revealedPaths[0].first, plan.snapshot.pixel(for: route[0].coordinate))
        XCTAssertEqual(last.revealedPaths[1].first, plan.snapshot.pixel(for: route[25].coordinate))
        XCTAssertEqual(try XCTUnwrap(last.revealedPaths[1].last), plan.snapshot.pixel(for: route[route.count - 1].coordinate))
    }

    func testTinyRouteUsesTheMinimumSpanAndSinglePointWorks() throws {
        let start = trip.samples[0]
        var nearby = start
        nearby.coordinate = GeoCoordinate(latitude: start.coordinate.latitude + 0.0001, longitude: start.coordinate.longitude)
        nearby.timestamp = start.timestamp.addingTimeInterval(30)
        let plan = try XCTUnwrap(MapTimelapsePlan(route: [start, nearby]))
        let midLatitude = start.coordinate.latitude
        let spanMeters = plan.snapshot.mapRect.width * WebMercator.metersPerUnit(atLatitude: midLatitude)
        XCTAssertGreaterThanOrEqual(spanMeters, 1_200 - 1)

        let single = try XCTUnwrap(MapTimelapsePlan(route: [start]))
        XCTAssertEqual(single.totalDistance, 0)
        _ = single.frame(at: 200)
        XCTAssertNil(MapTimelapsePlan(route: []))
    }

    func testOutputPointMapping() throws {
        let plan = try makePlan()
        let frame = plan.frame(at: 0)
        let corner = frame.outputPoint(PixelPoint(x: frame.crop.maxX, y: frame.crop.maxY), outputWidth: 1080)
        XCTAssertEqual(corner.x, 1080, accuracy: 1e-9)
        XCTAssertEqual(corner.y, 1920, accuracy: 1e-6)
    }
}
