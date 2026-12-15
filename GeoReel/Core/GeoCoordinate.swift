import Foundation
#if canImport(CoreLocation)
import CoreLocation
#endif

/// A WGS-84 coordinate. Platform-neutral stand-in for `CLLocationCoordinate2D`, so route math
/// compiles and is unit-tested on Linux as well as on Apple platforms.
public struct GeoCoordinate: Hashable, Codable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite
            && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }
}

/// One GPS fix along a trip. Field conventions follow `CLLocation`: a negative `speed` or
/// `horizontalAccuracy` means the value is unavailable.
public struct RouteSample: Hashable, Codable, Sendable {
    public var coordinate: GeoCoordinate
    /// Meters above mean sea level.
    public var altitude: Double
    /// Meters per second; negative when unavailable.
    public var speed: Double
    /// Meters; negative when the fix is invalid.
    public var horizontalAccuracy: Double
    public var timestamp: Date

    public init(coordinate: GeoCoordinate, altitude: Double, speed: Double = -1,
                horizontalAccuracy: Double = 5, timestamp: Date) {
        self.coordinate = coordinate
        self.altitude = altitude
        self.speed = speed
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
    }
}

public enum MediaKind: String, Codable, CaseIterable, Sendable {
    case photo
    case video
}

#if canImport(CoreLocation)
public extension GeoCoordinate {
    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

public extension RouteSample {
    init(_ location: CLLocation) {
        self.init(coordinate: GeoCoordinate(location.coordinate),
                  altitude: location.altitude,
                  speed: location.speed,
                  horizontalAccuracy: location.horizontalAccuracy,
                  timestamp: location.timestamp)
    }

    var clLocation: CLLocation {
        CLLocation(coordinate: coordinate.clCoordinate, altitude: altitude,
                   horizontalAccuracy: horizontalAccuracy, verticalAccuracy: -1,
                   course: -1, speed: speed, timestamp: timestamp)
    }
}
#endif
