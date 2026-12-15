import XCTest
import SwiftData
import GeoReelCore
@testable import GeoReel

@MainActor
final class LocationTrackingServiceTests: XCTestCase {
    /// Full Step 2 path: noisy 1 Hz replay → service → pipeline → TripStore batches → finished trip.
    func testRecordsNoisyReplayEndToEnd() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let trip = NoisyTripFixture.oneHertz()
        let service = LocationTrackingService(container: container, provider: ReplayLocationProvider(samples: trip.noisy))

        let tripID = try await service.start(title: "Replay", mode: .driving, startDate: trip.noisy[0].timestamp)
        XCTAssertTrue(service.isRecording)
        await service.waitUntilProviderFinishes()
        XCTAssertEqual(service.state, .idle)
        XCTAssertNil(service.lastError)

        let store = await TripStore.make(container: container)
        let saved = try await store.routeSamples(of: tripID)
        XCTAssertEqual(saved.count, trip.noisy.count - trip.outlierIndices.count)
        XCTAssertEqual(saved.count, service.snapshot.acceptedFixCount)
        let outlierTimes = Set(trip.outlierIndices.map { trip.noisy[$0].timestamp })
        XCTAssertTrue(Set(saved.map(\.timestamp)).isDisjoint(with: outlierTimes))

        let summary = try await store.statistics(of: tripID)
        XCTAssertEqual(summary.status, .finished)
        XCTAssertEqual(summary.endDate, saved.last?.timestamp)
        let truth = GeoMath.pathLength(trip.clean.map(\.coordinate))
        XCTAssertEqual(summary.distance, truth, accuracy: truth * 0.02)
    }

    func testStopSavesEverythingAcceptedSoFar() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let samples = Array(NoisyTripFixture.oneHertz(outlierRate: 0).noisy.prefix(2_000))
        let service = LocationTrackingService(container: container,
                                              provider: ReplayLocationProvider(samples: samples, interval: .milliseconds(1)))
        let tripID = try await service.start(title: "Stopped", mode: .driving)
        try await Task.sleep(for: .milliseconds(300))
        await service.stop()
        XCTAssertEqual(service.state, .idle)

        let store = await TripStore.make(container: container)
        let saved = try await store.routeSamples(of: tripID)
        XCTAssertGreaterThan(saved.count, 0)
        XCTAssertLessThan(saved.count, samples.count, "stop() should end the recording early")
        XCTAssertEqual(saved.count, service.snapshot.acceptedFixCount, "nothing accepted may be lost on stop")
        let status = try await store.statistics(of: tripID).status
        XCTAssertEqual(status, .finished)
    }

    func testCannotStartTwice() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let service = LocationTrackingService(container: container,
                                              provider: ReplayLocationProvider(samples: MockTripFixture.trip.samples, interval: .seconds(1)))
        try await service.start(title: "A", mode: .walking)
        do {
            try await service.start(title: "B", mode: .walking)
            XCTFail("second start should throw")
        } catch {}
        await service.stop()
    }

    /// Step 2 acceptance: 30 000 fixes in 50-fix batches save in under 3 s.
    func testThirtyThousandFixesSaveUnderThreeSeconds() async throws {
        let container = try GeoReelSchema.makeContainer(inMemory: true)
        let store = await TripStore.make(container: container)
        let start = Date(timeIntervalSince1970: 1_751_468_400)
        let tripID = try await store.createTrip(title: "Long", mode: .driving, startDate: start)
        let samples = (0..<30_000).map { i in
            RouteSample(coordinate: GeoCoordinate(latitude: 40 + Double(i) * 1e-5, longitude: -105), altitude: 2_000,
                        speed: 10, horizontalAccuracy: 5, timestamp: start + Double(i))
        }
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            for batchStart in stride(from: 0, to: samples.count, by: 50) {
                let batch = Array(samples[batchStart..<min(batchStart + 50, samples.count)])
                try await store.append(batch, statistics: .empty, to: tripID)
            }
        }
        print("TripStore: 30000 fixes saved in \(elapsed)")
        XCTAssertLessThan(elapsed, .seconds(3))
        let count = try await store.routeSamples(of: tripID).count
        XCTAssertEqual(count, 30_000)
    }
}
