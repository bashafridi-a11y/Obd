import XCTest
import GeoReelCore

final class MediaMatcherTests: XCTestCase {
    private let trip = MockTripFixture.trip
    private var fixtureAssets: [MediaAssetDescriptor] { trip.media.map(MediaAssetDescriptor.init) }

    func testPlacesAllFixtureMediaAndInterpolatesTheTwoWithoutGPS() async throws {
        let matcher = MediaMatcher()
        let library = InMemoryMediaLibrary(fixtureAssets)
        let window = try XCTUnwrap(matcher.window(for: trip.samples))
        let result = matcher.match(try await library.assets(createdIn: window), route: trip.samples)

        XCTAssertEqual(result.matched.count, 6)
        XCTAssertTrue(result.excluded.isEmpty)
        XCTAssertEqual(result.matched.filter { $0.locationSource == .interpolatedFromRoute }.count, 2)
        XCTAssertEqual(result.matched.filter { $0.locationSource == .embedded }.count, 4)
        XCTAssertEqual(result.matched.map(\.orderIndex), Array(0..<6))
        // The fixture captures are chronological, so trip order is capture order.
        XCTAssertEqual(result.matched.map(\.id), trip.media.map(\.identifier))

        let timeline = RouteTimeline(samples: trip.samples)
        for item in result.matched {
            // Interpolated items sit exactly on the route; embedded ones within their EXIF jitter.
            let onRoute = try XCTUnwrap(timeline.position(at: item.timestamp)).coordinate
            let offset = GeoMath.distance(from: item.coordinate, to: onRoute)
            if item.locationSource == .embedded {
                XCTAssertLessThan(offset, 40, item.id)
                XCTAssertLessThan(try XCTUnwrap(item.distanceFromRoute), 40)
            } else {
                XCTAssertLessThan(offset, 0.01, item.id)
                XCTAssertNil(item.distanceFromRoute)
            }
            XCTAssertEqual(item.routeIndex, timeline.nearestSampleIndex(to: item.timestamp))
        }
        let distances = result.matched.map(\.routeDistance)
        XCTAssertEqual(distances, distances.sorted())
    }

    func testWindowIsTripPlusTenMinutesEachSide() throws {
        let window = try XCTUnwrap(MediaMatcher().window(for: trip.samples))
        XCTAssertEqual(window.start, trip.startDate.addingTimeInterval(-600))
        XCTAssertEqual(window.end, trip.endDate.addingTimeInterval(600))
        XCTAssertNil(MediaMatcher().window(for: []))
    }

    func testExcludesOutOfWindowScreenshotsFarGPSDuplicatesAndUndated() {
        var assets = fixtureAssets
        assets.append(MediaAssetDescriptor(id: "before", kind: .photo, creationDate: trip.startDate.addingTimeInterval(-601)))
        assets.append(MediaAssetDescriptor(id: "after", kind: .video, creationDate: trip.endDate.addingTimeInterval(3600)))
        assets.append(MediaAssetDescriptor(id: "shot", kind: .photo, creationDate: trip.media[2].timestamp, isScreenshot: true))
        // Denver, ~90 km away: a photo saved from a message during the drive.
        assets.append(MediaAssetDescriptor(id: "far", kind: .photo, creationDate: trip.media[3].timestamp,
                                           location: GeoCoordinate(latitude: 39.7392, longitude: -104.9903)))
        assets.append(MediaAssetDescriptor(id: "undated", kind: .photo, creationDate: nil))
        assets.append(fixtureAssets[0])

        let result = MediaMatcher().match(assets, route: trip.samples)
        XCTAssertEqual(result.matched.count, 6)
        XCTAssertEqual(result.excluded(.outsideTripWindow).map(\.id), ["before", "after"])
        XCTAssertEqual(result.excluded(.screenshot).map(\.id), ["shot"])
        XCTAssertEqual(result.excluded(.farFromRoute).map(\.id), ["far"])
        XCTAssertEqual(result.excluded(.noCreationDate).map(\.id), ["undated"])
        XCTAssertEqual(result.excluded(.duplicate).map(\.id), [trip.media[0].identifier])

        let withShots = MediaMatcher(includeScreenshots: true).match(assets, route: trip.samples)
        XCTAssertTrue(withShots.matched.contains { $0.id == "shot" })
    }

    func testAssetsInTheMarginsClampToTheRouteEnds() throws {
        let early = MediaAssetDescriptor(id: "early", kind: .photo, creationDate: trip.startDate.addingTimeInterval(-300))
        let late = MediaAssetDescriptor(id: "late", kind: .photo, creationDate: trip.endDate.addingTimeInterval(300))
        let result = MediaMatcher().match([late, early], route: trip.samples)
        XCTAssertEqual(result.matched.map(\.id), ["early", "late"])
        XCTAssertEqual(result.matched[0].routeIndex, 0)
        XCTAssertEqual(result.matched[1].routeIndex, trip.samples.count - 1)
        XCTAssertEqual(result.matched[0].coordinate, trip.samples[0].coordinate)
        XCTAssertEqual(try XCTUnwrap(result.matched.last).coordinate, try XCTUnwrap(trip.samples.last).coordinate)
    }

    func testOrderingIsStableForInputOrderAndEqualTimestamps() {
        let date = trip.media[1].timestamp
        let twins = ["b", "a", "c"].map { MediaAssetDescriptor(id: $0, kind: .photo, creationDate: date) }
        let assets = fixtureAssets + twins
        let reference = MediaMatcher().match(assets, route: trip.samples).matched.map(\.id)
        XCTAssertEqual(MediaMatcher().match(assets.reversed(), route: trip.samples).matched.map(\.id), reference)
        let twinOrder = reference.filter { ["a", "b", "c"].contains($0) }
        XCTAssertEqual(twinOrder, ["a", "b", "c"])
    }

    func testAssetCapturedDuringAPauseIsPinnedToTheFixBeforeIt() throws {
        // Remove the middle fixes and declare a pause across the gap: a straight interpolation
        // would put the photo halfway along a line that was never driven.
        var route = trip.samples
        let removed = 20..<30
        let pause = DateInterval(start: route[removed.lowerBound - 1].timestamp.addingTimeInterval(1),
                                 end: route[removed.upperBound].timestamp.addingTimeInterval(-1))
        route.removeSubrange(removed)
        let photo = MediaAssetDescriptor(id: "lunch", kind: .photo, creationDate: pause.start.addingTimeInterval(pause.duration / 2))

        let paused = try XCTUnwrap(MediaMatcher().match([photo], route: route, pauses: [pause]).matched.first)
        XCTAssertEqual(paused.routeIndex, removed.lowerBound - 1)
        XCTAssertEqual(paused.coordinate, route[removed.lowerBound - 1].coordinate)

        let unpaused = try XCTUnwrap(MediaMatcher().match([photo], route: route).matched.first)
        XCTAssertGreaterThan(GeoMath.distance(from: unpaused.coordinate, to: paused.coordinate), 100)
    }

    func testDistanceToRoutePolyline() {
        let route = trip.samples
        XCTAssertEqual(MediaMatcher.distance(from: route[10].coordinate, toRoute: route), 0, accuracy: 0.01)
        let mid = GeoMath.interpolate(from: route[10].coordinate, to: route[11].coordinate, fraction: 0.5)
        XCTAssertEqual(MediaMatcher.distance(from: mid, toRoute: route), 0, accuracy: 0.5)
        // ~111 m north of the start, which heads west-north-west: between 0 and 111 m.
        let north = GeoCoordinate(latitude: route[0].coordinate.latitude + 0.001, longitude: route[0].coordinate.longitude)
        let d = MediaMatcher.distance(from: north, toRoute: route)
        XCTAssertGreaterThan(d, 0)
        XCTAssertLessThanOrEqual(d, 111.3)
        XCTAssertEqual(MediaMatcher.distance(from: north, toRoute: []), .infinity)
    }

    func testEmptyRouteExcludesEverything() {
        let result = MediaMatcher().match(fixtureAssets, route: [])
        XCTAssertTrue(result.matched.isEmpty)
        XCTAssertEqual(result.excluded(.outsideTripWindow).count, 6)
    }
}

final class RouteDisplayTests: XCTestCase {
    func testSegmentsSplitAtPausesOnly() {
        let route = MockTripFixture.trip.samples
        XCTAssertEqual(RouteDisplay.segments(of: route, pauses: []), [0..<route.count])
        // The 15-minute stop is not a pause: still one segment.
        let pause = DateInterval(start: route[9].timestamp.addingTimeInterval(1), end: route[10].timestamp)
        XCTAssertEqual(RouteDisplay.segments(of: route, pauses: [pause]), [0..<10, 10..<route.count])
        XCTAssertEqual(RouteDisplay.segments(of: [], pauses: [pause]), [])
    }

    func testGPXSegmentGapsBecomeDisplaySegments() throws {
        let route = MockTripFixture.trip.samples
        let track = GPXTrack(name: "split", samples: route, segmentStartIndices: [0, 25])
        let imported = try GPXTripImporter.importTrack(track)
        let segments = RouteDisplay.segments(of: imported.samples, pauses: imported.pauses)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments.map(\.count).reduce(0, +), imported.samples.count)
    }

    func testBandsAreContiguousAndCoverTheRange() {
        let altitudes = MockTripFixture.trip.samples.map(\.altitude)
        let bands = RouteDisplay.bands(of: altitudes, bandCount: 6)
        XCTAssertEqual(bands.first?.range.lowerBound, 0)
        XCTAssertEqual(bands.last?.range.upperBound, altitudes.count)
        for (a, b) in zip(bands, bands.dropFirst()) {
            XCTAssertEqual(a.range.upperBound, b.range.lowerBound + 1, "runs share their boundary fix")
            XCTAssertNotEqual(a.band, b.band)
        }
        XCTAssertEqual(Set(bands.map(\.band)).min(), 0)
        XCTAssertEqual(Set(bands.map(\.band)).max(), 5)
        XCTAssertEqual(RouteDisplay.bands(of: [3, 3, 3], bandCount: 4).map(\.band), [0])
        XCTAssertTrue(RouteDisplay.bands(of: [], bandCount: 4).isEmpty)
    }

    func testElevationLinesAreContinuousWithinSegmentsAndUseTheTripRange() {
        let route = MockTripFixture.trip.samples
        let pause = DateInterval(start: route[19].timestamp.addingTimeInterval(1), end: route[20].timestamp)
        let lines = RouteDisplay.elevationLines(route: route, pauses: [pause], bandCount: 6)
        XCTAssertFalse(lines.isEmpty)
        XCTAssertEqual(lines.map(\.id), Array(lines.indices))
        XCTAssertEqual(lines.first?.coordinates.first, route.first?.coordinate)
        XCTAssertEqual(lines.last?.coordinates.last, route.last?.coordinate)
        // Exactly one break, at the pause: elsewhere each line starts where the previous ended.
        let breaks = zip(lines, lines.dropFirst()).filter { $0.coordinates.last != $1.coordinates.first }
        XCTAssertEqual(breaks.count, 1)
        XCTAssertEqual(breaks.first?.0.coordinates.last, route[19].coordinate)
        XCTAssertEqual(breaks.first?.1.coordinates.first, route[20].coordinate)
        // Trail Ridge Road climbs from ~2400 m to ~3700 m: both ends of the scale are used.
        XCTAssertEqual(lines.map(\.band).min(), 0)
        XCTAssertEqual(lines.map(\.band).max(), 5)
        XCTAssertTrue(RouteDisplay.elevationLines(route: [], pauses: []).isEmpty)
    }
}
