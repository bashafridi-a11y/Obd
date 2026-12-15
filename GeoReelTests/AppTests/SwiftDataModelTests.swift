import XCTest
import SwiftData
import GeoReelCore
@testable import GeoReel

/// Runs through xcodebuild only (needs SwiftData and the app module).
@MainActor
final class SwiftDataModelTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }

    override func setUpWithError() throws {
        container = try GeoReelSchema.makeContainer(inMemory: true)
    }

    func testInsertSimulatedTripPersistsRouteMediaAndStats() throws {
        let trip = TripSession.insertSimulated(MockTripFixture.trip, into: context)
        try context.save()

        let fetched = try XCTUnwrap(try context.fetch(FetchDescriptor<TripSession>()).first)
        XCTAssertEqual(fetched.id, trip.id)
        XCTAssertEqual(fetched.routePoints.count, 50)
        XCTAssertEqual(fetched.mediaItems.count, 6)
        XCTAssertEqual(fetched.routeSamples, MockTripFixture.trip.samples)
        XCTAssertEqual(fetched.distanceMeters, RouteStatistics(samples: MockTripFixture.trip.samples).distanceMeters, accuracy: 1e-6)
        XCTAssertEqual(fetched.status, .finished)
    }

    func testMediaOrderedAndLocated() throws {
        let trip = TripSession.insertSimulated(MockTripFixture.trip, into: context)
        let media = trip.sortedMediaItems
        XCTAssertEqual(media.map(\.orderIndex), Array(0..<6))
        XCTAssertEqual(media.map(\.timestamp), media.map(\.timestamp).sorted())
        XCTAssertTrue(media.allSatisfy { $0.coordinate != nil && $0.routePointIndex != nil })
        XCTAssertEqual(media.filter { $0.locationSource == .interpolatedFromRoute }.count, 2)
        XCTAssertEqual(media.filter { $0.locationSource == .embedded }.count, 4)
        XCTAssertEqual(media.filter { $0.assetType == .video }.compactMap(\.duration).count, 2)
    }

    func testDeletingTripCascades() throws {
        let trip = TripSession.insertSimulated(MockTripFixture.trip, into: context)
        try context.save()
        context.delete(trip)
        try context.save()
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RoutePoint>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<TripMediaItem>()), 0)
    }

    func testCaptionBundleRoundTripsThroughData() throws {
        let trip = TripSession(title: "T", startDate: .now)
        context.insert(trip)
        let bundle = SocialCaptionBundle(generatedAt: Date(timeIntervalSince1970: 0), source: .offlineTemplate,
                                         captions: [PlatformCaption(platform: .tiktok, caption: "Up and over", hashtags: ["roadtrip"])])
        trip.captionBundle = bundle
        XCTAssertEqual(trip.captionBundle, bundle)
    }
}
