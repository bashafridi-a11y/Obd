import Foundation

/// A point in normalized Web Mercator space: x 0…1 west→east from −180°, y 0…1 north→south.
/// This is MapKit's `MKMapPoint` divided by `MKMapSize.world`, so a rectangle here maps 1:1 onto
/// an `MKMapRect` and onto the pixels of a snapshot of that rect.
public struct MercatorPoint: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// An axis-aligned rectangle in normalized Web Mercator space (origin = north-west corner).
public struct MercatorRect: Hashable, Codable, Sendable {
    public var origin: MercatorPoint
    public var width: Double
    public var height: Double

    public init(origin: MercatorPoint, width: Double, height: Double) {
        self.origin = origin
        self.width = width
        self.height = height
    }

    public var midX: Double { origin.x + width / 2 }
    public var midY: Double { origin.y + height / 2 }
}

public enum WebMercator {
    /// Latitude limit of the projection (as in MapKit).
    public static let maxLatitude = 85.05112878
    /// Equatorial circumference in meters.
    public static let earthCircumference = 2 * Double.pi * 6_378_137.0

    public static func project(_ coordinate: GeoCoordinate) -> MercatorPoint {
        let latitude = min(max(coordinate.latitude, -maxLatitude), maxLatitude) * .pi / 180
        let x = (coordinate.longitude + 180) / 360
        let y = (1 - log(tan(latitude) + 1 / cos(latitude)) / .pi) / 2
        return MercatorPoint(x: x, y: y)
    }

    public static func unproject(_ point: MercatorPoint) -> GeoCoordinate {
        let longitude = point.x * 360 - 180
        let n = Double.pi * (1 - 2 * point.y)
        let latitude = atan(sinh(n)) * 180 / .pi
        return GeoCoordinate(latitude: latitude, longitude: longitude)
    }

    /// Meters on the ground per normalized Mercator unit at a latitude.
    public static func metersPerUnit(atLatitude latitude: Double) -> Double {
        earthCircumference * cos(latitude * .pi / 180)
    }
}

/// A point or rectangle in pixel space, origin top-left, y down (as in UIKit and `CGContext`
/// after flipping).
public struct PixelPoint: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func distance(to other: PixelPoint) -> Double {
        ((x - other.x) * (x - other.x) + (y - other.y) * (y - other.y)).squareRoot()
    }

    static func lerp(_ a: PixelPoint, _ b: PixelPoint, _ t: Double) -> PixelPoint {
        PixelPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }
}

public struct PixelRect: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func contains(_ point: PixelPoint) -> Bool {
        point.x >= x && point.x <= maxX && point.y >= y && point.y <= maxY
    }

    public func contains(_ other: PixelRect, tolerance: Double = 1e-6) -> Bool {
        other.x >= x - tolerance && other.y >= y - tolerance
            && other.maxX <= maxX + tolerance && other.maxY <= maxY + tolerance
    }
}
