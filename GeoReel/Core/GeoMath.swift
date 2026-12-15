import Foundation

/// Spherical-earth geodesy helpers. Accurate to ~0.3% (haversine), which is ample for trip
/// statistics and camera paths.
public enum GeoMath {
    /// IUGG mean earth radius.
    public static let earthRadiusMeters: Double = 6_371_008.8

    /// Great-circle (haversine) distance in meters.
    public static func distance(from a: GeoCoordinate, to b: GeoCoordinate) -> Double {
        let phi1 = radians(a.latitude), phi2 = radians(b.latitude)
        let dPhi = phi2 - phi1
        let dLambda = radians(b.longitude - a.longitude)
        let h = sin(dPhi / 2) * sin(dPhi / 2) + cos(phi1) * cos(phi2) * sin(dLambda / 2) * sin(dLambda / 2)
        return 2 * earthRadiusMeters * asin(min(1, sqrt(h)))
    }

    /// Initial bearing from `a` towards `b`, in degrees clockwise from true north, in [0, 360).
    public static func initialBearing(from a: GeoCoordinate, to b: GeoCoordinate) -> Double {
        let phi1 = radians(a.latitude), phi2 = radians(b.latitude)
        let dLambda = radians(b.longitude - a.longitude)
        let y = sin(dLambda) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        let bearing = degrees(atan2(y, x))
        let normalized = (bearing + 360).truncatingRemainder(dividingBy: 360)
        return normalized == 360 ? 0 : normalized
    }

    /// Linear interpolation between two nearby coordinates (fraction 0 = `a`, 1 = `b`),
    /// taking the short way across the antimeridian.
    public static func interpolate(from a: GeoCoordinate, to b: GeoCoordinate, fraction t: Double) -> GeoCoordinate {
        var dLon = b.longitude - a.longitude
        if dLon > 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
        var lon = a.longitude + dLon * t
        if lon > 180 { lon -= 360 } else if lon < -180 { lon += 360 }
        return GeoCoordinate(latitude: a.latitude + (b.latitude - a.latitude) * t, longitude: lon)
    }

    /// Sum of segment lengths in meters.
    public static func pathLength(_ coordinates: [GeoCoordinate]) -> Double {
        guard coordinates.count > 1 else { return 0 }
        var total = 0.0
        for i in 1..<coordinates.count { total += distance(from: coordinates[i - 1], to: coordinates[i]) }
        return total
    }

    @inline(__always) static func radians(_ degrees: Double) -> Double { degrees * .pi / 180 }
    @inline(__always) static func degrees(_ radians: Double) -> Double { radians * 180 / .pi }
}
