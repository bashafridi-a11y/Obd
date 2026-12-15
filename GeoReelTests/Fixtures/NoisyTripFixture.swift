import Foundation
import GeoReelCore

/// SplitMix64: tiny, seedable, identical on every platform (unlike `SystemRandomNumberGenerator`).
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Standard normal (Box–Muller).
    mutating func gaussian() -> Double {
        let u1 = max(Double.ulpOfOne, Double.random(in: 0..<1, using: &self))
        let u2 = Double.random(in: 0..<1, using: &self)
        return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
    }
}

/// The Trail Ridge Road fixture as a phone would log it: one fix per second, Gaussian position,
/// altitude and speed noise, plus outliers (half with bad reported accuracy, half far-off jumps
/// that claim to be accurate).
enum NoisyTripFixture {
    struct Trip {
        /// Noise-free 1 Hz positions.
        var clean: [RouteSample]
        /// What the "phone" reports, outliers included, same timestamps.
        var noisy: [RouteSample]
        var outlierIndices: Set<Int>
    }

    static func oneHertz(seed: UInt64 = 42, positionSigma: Double = 5, altitudeSigma: Double = 2,
                         outlierRate: Double = 0.05) -> Trip {
        let timeline = RouteTimeline(samples: MockTripFixture.trip.samples)
        guard let start = timeline.startDate, let end = timeline.endDate else { return Trip(clean: [], noisy: [], outlierIndices: []) }
        let seconds = Int(end.timeIntervalSince(start))

        var clean: [RouteSample] = []
        clean.reserveCapacity(seconds + 1)
        for s in 0...seconds {
            let time = start + Double(s)
            let position = timeline.position(at: time)!
            let speed = clean.last.map { GeoMath.distance(from: $0.coordinate, to: position.coordinate) } ?? 0
            clean.append(RouteSample(coordinate: position.coordinate, altitude: position.altitude, speed: speed,
                                     horizontalAccuracy: 5, timestamp: time))
        }

        var rng = SeededGenerator(seed: seed)
        let metersPerDegree = GeoMath.earthRadiusMeters * .pi / 180
        var outliers = Set<Int>()
        let noisy = clean.enumerated().map { index, sample -> RouteSample in
            let cosLat = cos(sample.coordinate.latitude * .pi / 180)
            func offset(_ north: Double, _ east: Double) -> GeoCoordinate {
                GeoCoordinate(latitude: sample.coordinate.latitude + north / metersPerDegree,
                              longitude: sample.coordinate.longitude + east / (metersPerDegree * cosLat))
            }
            var out = sample
            out.altitude += altitudeSigma * rng.gaussian()
            out.speed = max(0, sample.speed + 0.3 * rng.gaussian())
            if index > 0, Double.random(in: 0..<1, using: &rng) < outlierRate {
                outliers.insert(index)
                let bearing = Double.random(in: 0..<(2 * .pi), using: &rng)
                if index % 2 == 0 {
                    let distance = Double.random(in: 40...300, using: &rng)
                    out.coordinate = offset(distance * cos(bearing), distance * sin(bearing))
                    out.horizontalAccuracy = Double.random(in: 40...150, using: &rng)
                } else {
                    let distance = Double.random(in: 150...800, using: &rng)
                    out.coordinate = offset(distance * cos(bearing), distance * sin(bearing))
                    out.horizontalAccuracy = Double.random(in: 5...10, using: &rng)
                }
            } else {
                out.coordinate = offset(positionSigma * rng.gaussian(), positionSigma * rng.gaussian())
                out.horizontalAccuracy = Double.random(in: 5...12, using: &rng)
            }
            return out
        }
        return Trip(clean: clean, noisy: noisy, outlierIndices: outliers)
    }
}
