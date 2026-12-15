import XCTest
import SwiftData
import GeoReelCore
@testable import GeoReel

@MainActor
final class RecordingPauseAndWaypointTests: XCTestCase {
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testPauseIgnoresFixesAndIsSavedWithTheTrip() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let samples = Array(NoisyTripFixture.oneHertz(outlierRate: 0).noisy.prefix(3_000))
        let service = LocationTrackingService(container: container,
                                              provider: ReplayLocationProvider(samples: samples, interval: .milliseconds(2)))
        let tripID = try await service.start(title: "Paused", mode: .driving)
        try await waitUntil { service.snapshot.acceptedFixCount > 20 }

        service.pause()
        XCTAssertTrue(service.isPaused)
        try await waitUntil { service.snapshot.isPaused }          // recorder confirmed
        try await Task.sleep(for: .milliseconds(100))              // let it settle
        let acceptedAtPause = service.snapshot.acceptedFixCount
        try await Task.sleep(for: .milliseconds(300))              // ~150 fixes arrive while paused
        XCTAssertEqual(service.snapshot.acceptedFixCount, acceptedAtPause, "fixes accepted while paused")

        service.resume()
        await service.waitUntilProviderFinishes()

        let store = await TripStore.make(container: container)
        let saved = try await store.routeSamples(of: tripID)
        XCTAssertEqual(saved.count, service.snapshot.acceptedFixCount)
        XCTAssertLessThan(saved.count, samples.count - 50, "the paused stretch is missing from the route")
        let pauses = try await store.pauses(of: tripID)
        XCTAssertEqual(pauses.count, 1)
        XCTAssertFalse(service.snapshot.isPaused)
    }

    func testMarkWaypointUsesCurrentPosition() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let service = LocationTrackingService(container: container,
                                              provider: ReplayLocationProvider(samples: MockTripFixture.trip.samples, interval: .milliseconds(20)))
        let tripID = try await service.start(title: "Pins", mode: .driving)
        try await waitUntil { service.snapshot.coordinate != nil }
        try await service.markWaypoint(name: "  Overlook  ", note: "great light")
        try await service.markWaypoint(name: "")
        XCTAssertEqual(service.waypointCount, 2)
        await service.stop()

        let store = await TripStore.make(container: container)
        let waypoints = try await store.waypoints(of: tripID)
        XCTAssertEqual(waypoints.map(\.name), ["Overlook", "Waypoint 2"])
        XCTAssertEqual(waypoints.first?.note, "great light")
        let route = try await store.routeSamples(of: tripID)
        let nearest = try XCTUnwrap(route.map { GeoMath.distance(from: $0.coordinate, to: waypoints[0].coordinate) }.min())
        XCTAssertLessThan(nearest, 100)
    }

    func testWaypointNeedsAFix() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let service = LocationTrackingService(container: container,
                                              provider: ReplayLocationProvider(samples: MockTripFixture.trip.samples, interval: .seconds(10)))
        try await service.start(title: "Early", mode: .walking)
        do {
            try await service.markWaypoint(name: "Too soon")
            XCTFail("should need a position")
        } catch LocationTrackingService.RecordingError.noPositionYet {}
        await service.stop()
    }
}

@MainActor
final class GPXImportServiceTests: XCTestCase {
    func testImportsFixtureGPX() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let result = try await GPXImportService.importFile(at: MockTripFixture.gpxURL, container: container)
        XCTAssertEqual(result.title, "Trail Ridge Road")
        XCTAssertEqual(result.pointCount, 50)

        let trip = try XCTUnwrap(container.mainContext.model(for: result.tripID) as? TripSession)
        XCTAssertEqual(trip.status, .finished)
        XCTAssertEqual(trip.mode, .driving)
        XCTAssertEqual(trip.routePoints.count, 50)
        XCTAssertEqual(trip.startDate, MockTripFixture.trip.startDate)
        XCTAssertEqual(trip.endDate, MockTripFixture.trip.endDate)
        XCTAssertGreaterThan(trip.distanceMeters, 40_000)
    }

    func testSegmentsAndWaypointsPersistAndCascade() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let samples = MockTripFixture.trip.samples
        let gpx = GPX.encode(GPXTrack(name: "Two days", samples: samples,
                                      waypoints: [Waypoint(name: "Camp", coordinate: samples[25].coordinate)],
                                      segmentStartIndices: [25]))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("two-days-\(UUID()).gpx")
        try gpx.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try await GPXImportService.importFile(at: url, container: container)
        XCTAssertEqual(result.waypointCount, 1)
        let context = container.mainContext
        let trip = try XCTUnwrap(context.model(for: result.tripID) as? TripSession)
        XCTAssertEqual(trip.pauseIntervals, [DateInterval(start: samples[24].timestamp, end: samples[25].timestamp)])
        XCTAssertEqual(trip.sortedWaypoints.map(\.name), ["Camp"])

        context.delete(trip)
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<TripWaypoint>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RoutePoint>()), 0)
    }

    func testRejectsUntimedRoute() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plan-\(UUID()).gpx")
        try #"<gpx><rte><rtept lat="1" lon="2"/><rtept lat="1.1" lon="2"/></rte></gpx>"#.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await GPXImportService.importFile(at: url, container: container)
            XCTFail("should reject")
        } catch {
            XCTAssertTrue(GPXImportService.message(for: error).contains("timestamps"))
        }
    }
}
