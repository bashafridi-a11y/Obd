import Foundation

/// Ramer–Douglas–Peucker simplification in meters, so a 10 000-fix drive becomes a light
/// polyline for `MKPolyline` and camera paths without visibly changing its shape.
public enum PolylineSimplifier {
    /// Indices of the points to keep (always includes the first and last).
    public static func simplifiedIndices(of coordinates: [GeoCoordinate], toleranceMeters: Double) -> [Int] {
        guard coordinates.count > 2 else { return Array(coordinates.indices) }
        // Local equirectangular projection around the first point: plenty for city-to-region spans.
        let origin = coordinates[0]
        let metersPerDegreeLat = GeoMath.earthRadiusMeters * .pi / 180
        let metersPerDegreeLon = metersPerDegreeLat * cos(GeoMath.radians(origin.latitude))
        let points: [(x: Double, y: Double)] = coordinates.map {
            var dLon = $0.longitude - origin.longitude
            if dLon > 180 { dLon -= 360 } else if dLon < -180 { dLon += 360 }
            return (dLon * metersPerDegreeLon, ($0.latitude - origin.latitude) * metersPerDegreeLat)
        }

        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]          // iterative: no recursion-depth limit on long trips
        while let (start, end) = stack.popLast() {
            guard end > start + 1 else { continue }
            var maxDistance = -1.0, maxIndex = start
            for i in (start + 1)..<end {
                let d = segmentDistance(points[i], points[start], points[end])
                if d > maxDistance { maxDistance = d; maxIndex = i }
            }
            if maxDistance > toleranceMeters {
                keep[maxIndex] = true
                stack.append((start, maxIndex))
                stack.append((maxIndex, end))
            }
        }
        return keep.indices.filter { keep[$0] }
    }

    public static func simplify(_ samples: [RouteSample], toleranceMeters: Double) -> [RouteSample] {
        simplifiedIndices(of: samples.map(\.coordinate), toleranceMeters: toleranceMeters).map { samples[$0] }
    }

    /// Distance from `p` to the segment `a`–`b` (not the infinite line, so loops back to the start
    /// are handled).
    private static func segmentDistance(_ p: (x: Double, y: Double), _ a: (x: Double, y: Double), _ b: (x: Double, y: Double)) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
