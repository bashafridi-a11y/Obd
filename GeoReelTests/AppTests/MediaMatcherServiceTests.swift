import XCTest
import SwiftData
import GeoReelCore
@testable import GeoReel

final class MediaMatcherServiceTests: XCTestCase {
    private struct FailingLibrary: MediaLibrary {
        func assets(createdIn interval: DateInterval) async throws -> [MediaAssetDescriptor] {
            throw MediaLibraryError.notAuthorized
        }
    }

    private let trip = MockTripFixture.trip
    private var fixtureAssets: [MediaAssetDescriptor] { trip.media.map(MediaAssetDescriptor.init) }

    /// A finished trip saved through `TripStore`, as a recording would be.
    private func makeTrip() async throws -> (ModelContainer, TripStore, PersistentIdentifier) {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let store = await TripStore.make(container: container)
        let id = try await store.createTrip(title: trip.name, mode: .driving, startDate: trip.startDate)
        let stats = RouteStatistics(samples: trip.samples)
        try await store.append(trip.samples, statistics: stats, to: id)
        try await store.finish(id, endDate: trip.endDate, statistics: stats)
        return (container, store, id)
    }

    func testMatchesFixtureMediaAndSavesThemInTripOrder() async throws {
        let (container, store, tripID) = try await makeTrip()
        var assets = fixtureAssets
        assets.append(MediaAssetDescriptor(id: "shot", kind: .photo, creationDate: trip.media[1].timestamp, isScreenshot: true))
        assets.append(MediaAssetDescriptor(id: "last-week", kind: .photo, creationDate: trip.startDate.addingTimeInterval(-7 * 86_400)))

        let service = MediaMatcherService(container: container, library: InMemoryMediaLibrary(assets))
        let summary = try await service.matchMedia(for: tripID)
        XCTAssertEqual(summary.matched, 6)
        XCTAssertEqual(summary.withEmbeddedGPS, 4)
        XCTAssertEqual(summary.interpolated, 2)
        XCTAssertEqual(summary.excluded, [.screenshot: 1], "out-of-window assets are not even fetched")
        XCTAssertTrue(summary.message.contains("6 items"))

        let saved = try await store.media(of: tripID)
        XCTAssertEqual(saved.map(\.id), trip.media.map(\.identifier))
        XCTAssertEqual(saved.filter { $0.location == nil }.count, 2, "interpolated items keep no embedded GPS")
    }

    func testRematchUpdatesInPlaceAddsAndRemoves() async throws {
        let (container, store, tripID) = try await makeTrip()
        _ = try await MediaMatcherService(container: container, library: InMemoryMediaLibrary(fixtureAssets))
            .matchMedia(for: tripID)

        // The first photo was deleted from the library; a new one shows up (limited access grew).
        var assets = Array(fixtureAssets.dropFirst())
        assets.append(MediaAssetDescriptor(id: "new", kind: .photo, creationDate: trip.media[0].timestamp.addingTimeInterval(5)))
        let summary = try await MediaMatcherService(container: container, library: InMemoryMediaLibrary(assets))
            .matchMedia(for: tripID)
        XCTAssertEqual(summary.matched, 6)

        let saved = try await store.media(of: tripID)
        XCTAssertEqual(saved.map(\.id), ["new"] + trip.media.dropFirst().map(\.identifier))

        let context = ModelContext(container)
        let items = try context.fetch(FetchDescriptor<TripMediaItem>())
        XCTAssertEqual(items.count, 6, "no duplicates left behind")
        XCTAssertEqual(Set(items.map(\.orderIndex)), Set(0..<6))
        XCTAssertTrue(items.allSatisfy { $0.routeDistance != nil && $0.routePointIndex != nil })
    }

    func testLibraryErrorLeavesTheTripUnchanged() async throws {
        let (container, store, tripID) = try await makeTrip()
        _ = try await MediaMatcherService(container: container, library: InMemoryMediaLibrary(fixtureAssets))
            .matchMedia(for: tripID)
        do {
            _ = try await MediaMatcherService(container: container, library: FailingLibrary()).matchMedia(for: tripID)
            XCTFail("expected an error")
        } catch MediaLibraryError.notAuthorized {}
        let saved = try await store.media(of: tripID)
        XCTAssertEqual(saved.count, 6)
    }

    @MainActor
    func testSimulatedTripUsesTheMatcher() throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let session = TripSession.insertSimulated(trip, into: container.mainContext)
        let items = session.sortedMediaItems
        XCTAssertEqual(items.map(\.localIdentifier), trip.media.map(\.identifier))
        XCTAssertEqual(items.filter { $0.locationSource == .interpolatedFromRoute }.count, 2)
        let distances = items.compactMap(\.routeDistance)
        XCTAssertEqual(distances.count, 6)
        XCTAssertEqual(distances, distances.sorted())
    }
}
