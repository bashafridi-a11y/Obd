import XCTest
import GeoReelCore

final class FixFilterTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func fix(north: Double, at t: TimeInterval, accuracy: Double = 5, received: TimeInterval? = nil) -> ReceivedFix {
        let sample = RouteSample(coordinate: GeoCoordinate(latitude: north / 111_195, longitude: 0), altitude: 0,
                                 horizontalAccuracy: accuracy, timestamp: t0 + t)
        return ReceivedFix(sample: sample, receivedAt: t0 + (received ?? t))
    }

    func testRejectionReasons() {
        var filter = FixFilter(mode: .driving)
        XCTAssertEqual(filter.evaluate(fix(north: 0, at: 0, accuracy: -1)), .rejected(.invalid))
        XCTAssertEqual(filter.evaluate(fix(north: 0, at: 0, accuracy: 26)), .rejected(.inaccurate))
        XCTAssertEqual(filter.evaluate(fix(north: 0, at: 0, received: 11)), .rejected(.stale))
        XCTAssertEqual(filter.evaluate(fix(north: 0, at: 0, accuracy: 25, received: 10)), .accepted)
        XCTAssertEqual(filter.evaluate(fix(north: 10, at: 0)), .rejected(.outOfOrder))
        XCTAssertEqual(filter.evaluate(fix(north: 500, at: 1)), .rejected(.implausibleJump))
        XCTAssertEqual(filter.evaluate(fix(north: 30, at: 1)), .accepted)      // 30 m/s is fine
        XCTAssertEqual(filter.lastAccepted?.timestamp, t0 + 1)
    }

    func testJumpAllowsForReportedAccuracy() {
        var filter = FixFilter(mode: .driving)
        _ = filter.evaluate(fix(north: 0, at: 0, accuracy: 20))
        // 120 m in 1 s, but with ±20 m on both fixes only 80 m is certain.
        XCTAssertEqual(filter.evaluate(fix(north: 120, at: 1, accuracy: 20)), .accepted)
    }

    func testMinimumDistanceOnFootButNotInACar() {
        var walking = FixFilter(mode: .walking)
        XCTAssertEqual(walking.evaluate(fix(north: 0, at: 0)), .accepted)
        XCTAssertEqual(walking.evaluate(fix(north: 3, at: 1)), .rejected(.tooClose))
        XCTAssertEqual(walking.evaluate(fix(north: 6, at: 2)), .accepted)
        var driving = FixFilter(mode: .driving)
        XCTAssertEqual(driving.evaluate(fix(north: 0, at: 0)), .accepted)
        XCTAssertEqual(driving.evaluate(fix(north: 0, at: 1)), .accepted)
    }

    func testReanchorsWhenTheFirstFixWasTheOutlier() {
        var filter = FixFilter(mode: .driving)
        XCTAssertEqual(filter.evaluate(fix(north: 5_000, at: 0)), .accepted)   // bad first fix
        for t in 1...4 { XCTAssertEqual(filter.evaluate(fix(north: Double(t) * 10, at: Double(t))), .rejected(.implausibleJump)) }
        XCTAssertEqual(filter.evaluate(fix(north: 50, at: 5)), .acceptedReanchored)
        XCTAssertEqual(filter.evaluate(fix(north: 60, at: 6)), .accepted)
    }
}

final class KalmanFilter2DTests: XCTestCase {
    func testConvergesToConstantVelocityAndReducesNoise() {
        var rng = SeededGenerator(seed: 7)
        let origin = GeoCoordinate(latitude: 40, longitude: -105)
        var kalman = KalmanFilter2D(origin: origin, accelerationNoise: 2.5)
        let metersPerDegree = GeoMath.earthRadiusMeters * .pi / 180
        var rawError = 0.0, smoothError = 0.0
        var velocities: [(east: Double, north: Double)] = []
        for t in 0..<300 {
            let truthNorth = 15.0 * Double(t)       // 15 m/s due north
            let truth = GeoCoordinate(latitude: origin.latitude + truthNorth / metersPerDegree, longitude: origin.longitude)
            let measured = GeoCoordinate(latitude: truth.latitude + 5 * rng.gaussian() / metersPerDegree,
                                         longitude: truth.longitude + 5 * rng.gaussian() / (metersPerDegree * cos(0.698)))
            let estimate = kalman.update(with: RouteSample(coordinate: measured, altitude: 0, horizontalAccuracy: 5,
                                                           timestamp: Date(timeIntervalSince1970: Double(t))))
            if t >= 20 {
                rawError += GeoMath.distance(from: measured, to: truth)
                smoothError += GeoMath.distance(from: estimate.coordinate, to: truth)
            }
            if t >= 200 { velocities.append((estimate.velocityEast, estimate.velocityNorth)) }
        }
        XCTAssertLessThan(smoothError, rawError * 0.75, "smoothing should cut position error")
        // A single 1 Hz velocity estimate swings by a few m/s with 5 m noise; its mean must be unbiased.
        let n = Double(velocities.count)
        XCTAssertEqual(velocities.map(\.north).reduce(0, +) / n, 15, accuracy: 0.5)
        XCTAssertEqual(velocities.map(\.east).reduce(0, +) / n, 0, accuracy: 0.5)
    }

    func testFirstEstimateIsTheFix() {
        let c = GeoCoordinate(latitude: 10, longitude: 179.9999)
        var kalman = KalmanFilter2D(origin: c, accelerationNoise: 1)
        let e = kalman.update(with: RouteSample(coordinate: c, altitude: 0, timestamp: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual(e.coordinate.latitude, c.latitude, accuracy: 1e-12)
        XCTAssertEqual(e.coordinate.longitude, c.longitude, accuracy: 1e-9)
        XCTAssertEqual(e.speed, 0)
    }
}

final class TripRecordingPipelineTests: XCTestCase {
    private static let noisy = NoisyTripFixture.oneHertz()

    private func run(_ samples: [RouteSample], mode: TripMode = .driving) -> (TripRecordingPipeline, [[RouteSample]]) {
        var pipeline = TripRecordingPipeline(mode: mode)
        var batches: [[RouteSample]] = []
        for sample in samples {
            if let batch = pipeline.process(ReceivedFix(sample: sample, receivedAt: sample.timestamp)).batch { batches.append(batch) }
        }
        let rest = pipeline.flush()
        if !rest.isEmpty { batches.append(rest) }
        return (pipeline, batches)
    }

    /// Step 2 acceptance: noisy 1 Hz replay with 5 % outliers → distance within 2 % of the clean route,
    /// for several noise seeds so passing isn't luck.
    func testNoisyReplayDistanceWithinTwoPercent() {
        for seed: UInt64 in [42, 1, 2, 3, 4] {
            let trip = seed == 42 ? Self.noisy : NoisyTripFixture.oneHertz(seed: seed)
            let truth = GeoMath.pathLength(trip.clean.map(\.coordinate))
            let measured = run(trip.noisy).0.statistics.distanceMeters
            XCTAssertEqual(measured, truth, accuracy: truth * 0.02, "seed \(seed): measured \(measured) vs \(truth)")
        }
        let trip = Self.noisy
        let truth = GeoMath.pathLength(trip.clean.map(\.coordinate))
        // Without smoothing and stationary gating the raw fixes overshoot badly; keep that visible.
        let rawAccepted = trip.noisy.enumerated().filter { !trip.outlierIndices.contains($0.offset) }.map(\.element.coordinate)
        XCTAssertGreaterThan(GeoMath.pathLength(rawAccepted), truth * 1.05)
    }

    func testOutliersRejectedAndGoodFixesKept() {
        let trip = Self.noisy
        let (pipeline, batches) = run(trip.noisy)
        let saved = batches.flatMap { $0 }
        let savedTimes = Set(saved.map(\.timestamp))
        let outlierTimes = Set(trip.outlierIndices.map { trip.noisy[$0].timestamp })
        XCTAssertTrue(savedTimes.isDisjoint(with: outlierTimes), "\(savedTimes.intersection(outlierTimes).count) outliers saved")
        XCTAssertEqual(saved.count, trip.noisy.count - trip.outlierIndices.count)
        XCTAssertEqual(pipeline.snapshot.acceptedFixCount, saved.count)
        XCTAssertEqual(pipeline.snapshot.rejectedFixCount, trip.outlierIndices.count)
        XCTAssertGreaterThan(pipeline.snapshot.rejectedFixCounts[.inaccurate] ?? 0, 0)
        // Far-off fixes claiming good accuracy are caught by the innovation gate (or the jump test).
        let counts = pipeline.snapshot.rejectedFixCounts
        XCTAssertGreaterThan((counts[.offTrack] ?? 0) + (counts[.implausibleJump] ?? 0), 0)
    }

    func testBatchesRespectCountAndInterval() {
        let (_, batches) = run(Self.noisy.noisy)
        for batch in batches.dropLast() {
            XCTAssertLessThanOrEqual(batch.count, 50)
            let span = batch.last!.timestamp.timeIntervalSince(batch.first!.timestamp)
            XCTAssertLessThanOrEqual(span, 30)
        }
        let all = batches.flatMap { $0 }
        XCTAssertEqual(all.map(\.timestamp), all.map(\.timestamp).sorted())
    }

    func testOtherStatisticsAreSane() {
        let trip = Self.noisy
        let (pipeline, _) = run(trip.noisy)
        let stats = pipeline.statistics.statistics
        let clean = RouteStatistics(samples: trip.clean)
        XCTAssertEqual(stats.duration, clean.duration, accuracy: 1)
        XCTAssertEqual(stats.elevationGainMeters, clean.elevationGainMeters, accuracy: clean.elevationGainMeters * 0.1)
        XCTAssertEqual(stats.maxAltitude ?? 0, clean.maxAltitude ?? 0, accuracy: 10)
        XCTAssertLessThan(stats.maxSpeed, 25)
        XCTAssertEqual(stats.averageSpeed, stats.distanceMeters / stats.duration, accuracy: 1e-9)
    }

    func testStationaryJitterAddsNoDistance() {
        var rng = SeededGenerator(seed: 3)
        let samples = (0..<600).map { t in
            RouteSample(coordinate: GeoCoordinate(latitude: 40 + 5 * rng.gaussian() / 111_195,
                                                  longitude: -105 + 5 * rng.gaussian() / 85_000),
                        altitude: 2_000 + 2 * rng.gaussian(), speed: abs(0.2 * rng.gaussian()),
                        horizontalAccuracy: 8, timestamp: Date(timeIntervalSince1970: Double(t)))
        }
        let (pipeline, _) = run(samples)
        XCTAssertLessThan(pipeline.statistics.distanceMeters, 5)
        XCTAssertLessThan(pipeline.statistics.elevationGainMeters, 10)
    }

    func testReplayProviderFeedsEverySample() async {
        let samples = Array(MockTripFixture.trip.samples.prefix(10))
        var received: [RouteSample] = []
        for await fix in ReplayLocationProvider(samples: samples).fixes(for: .driving) {
            XCTAssertEqual(fix.receivedAt, fix.sample.timestamp)
            received.append(fix.sample)
        }
        XCTAssertEqual(received, samples)
    }
}
