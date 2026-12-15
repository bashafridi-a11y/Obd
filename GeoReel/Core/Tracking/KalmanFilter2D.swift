import Foundation

/// Constant-velocity Kalman filter on a local east/north plane in meters.
///
/// With independent axes and diagonal noise the 4-state filter separates exactly into two 2-state
/// (position, velocity) filters, which is what this runs. Measurement noise comes from each fix's
/// `horizontalAccuracy`; process noise is white acceleration of `accelerationNoise` m/s².
public struct KalmanFilter2D: Sendable {
    public struct Estimate: Equatable, Sendable {
        public var coordinate: GeoCoordinate
        public var velocityEast: Double
        public var velocityNorth: Double
        public var timestamp: Date
        public var speed: Double { hypot(velocityEast, velocityNorth) }
    }

    struct Axis: Sendable {
        var position: Double
        var velocity = 0.0
        var p00: Double, p01 = 0.0, p11: Double

        init(position: Double, positionVariance: Double, velocityVariance: Double) {
            self.position = position
            p00 = positionVariance
            p11 = velocityVariance
        }

        mutating func predict(dt: Double, q: Double) {
            position += velocity * dt
            let dt2 = dt * dt
            p00 += 2 * dt * p01 + dt2 * p11 + q * dt2 * dt2 / 4
            p01 += dt * p11 + q * dt2 * dt / 2
            p11 += q * dt2
        }

        mutating func update(measurement z: Double, variance r: Double) {
            let s = p00 + r
            let k0 = p00 / s, k1 = p01 / s
            let innovation = z - position
            position += k0 * innovation
            velocity += k1 * innovation
            p11 -= k1 * p01
            p01 *= (1 - k0)
            p00 *= (1 - k0)
        }
    }

    public let origin: GeoCoordinate
    public let accelerationNoise: Double
    private let metersPerDegreeLatitude = GeoMath.earthRadiusMeters * .pi / 180
    private let metersPerDegreeLongitude: Double
    private var east: Axis?
    private var north: Axis?
    private var lastTimestamp: Date?

    public init(origin: GeoCoordinate, accelerationNoise: Double) {
        self.origin = origin
        self.accelerationNoise = accelerationNoise
        metersPerDegreeLongitude = metersPerDegreeLatitude * cos(GeoMath.radians(origin.latitude))
    }

    /// How surprising `sample` is: the Mahalanobis distance between it and the predicted position,
    /// combining prediction and measurement uncertainty (√χ² with 2 degrees of freedom; above 4
    /// happens for well under 0.1 % of genuine fixes). nil before the first fix.
    public func normalizedInnovation(for sample: RouteSample) -> Double? {
        guard var e = east, var n = north, let last = lastTimestamp else { return nil }
        let dt = sample.timestamp.timeIntervalSince(last)
        if dt > 0 {
            let q = accelerationNoise * accelerationNoise
            e.predict(dt: dt, q: q)
            n.predict(dt: dt, q: q)
        }
        let (x, y) = project(sample.coordinate)
        let r = max(1, sample.horizontalAccuracy) * max(1, sample.horizontalAccuracy)
        let dx = x - e.position, dy = y - n.position
        return sqrt(dx * dx / (e.p00 + r) + dy * dy / (n.p00 + r))
    }

    public mutating func update(with sample: RouteSample) -> Estimate {
        let (x, y) = project(sample.coordinate)
        let r = max(1, sample.horizontalAccuracy) * max(1, sample.horizontalAccuracy)
        if var e = east, var n = north, let last = lastTimestamp {
            let dt = sample.timestamp.timeIntervalSince(last)
            if dt > 0 {
                let q = accelerationNoise * accelerationNoise
                e.predict(dt: dt, q: q)
                n.predict(dt: dt, q: q)
            }
            e.update(measurement: x, variance: r)
            n.update(measurement: y, variance: r)
            east = e
            north = n
        } else {
            // Unknown velocity at the first fix: a wide prior (±30 m/s) lets it converge in a few fixes.
            east = Axis(position: x, positionVariance: r, velocityVariance: 900)
            north = Axis(position: y, positionVariance: r, velocityVariance: 900)
        }
        lastTimestamp = sample.timestamp
        return Estimate(coordinate: unproject(east!.position, north!.position),
                        velocityEast: east!.velocity, velocityNorth: north!.velocity, timestamp: sample.timestamp)
    }

    func project(_ c: GeoCoordinate) -> (Double, Double) {
        var dLon = c.longitude - origin.longitude
        if dLon > 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
        return (dLon * metersPerDegreeLongitude, (c.latitude - origin.latitude) * metersPerDegreeLatitude)
    }

    func unproject(_ x: Double, _ y: Double) -> GeoCoordinate {
        var lon = origin.longitude + x / metersPerDegreeLongitude
        if lon > 180 { lon -= 360 } else if lon < -180 { lon += 360 }
        return GeoCoordinate(latitude: origin.latitude + y / metersPerDegreeLatitude, longitude: lon)
    }
}
