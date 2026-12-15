import Foundation
import SwiftData
import GeoReelCore

/// One accepted GPS fix of a trip.
@Model
final class RoutePoint {
    var latitude: Double
    var longitude: Double
    /// Meters above mean sea level.
    var altitude: Double
    /// m/s; negative when the fix had none.
    var speed: Double
    var horizontalAccuracy: Double
    var timestamp: Date
    var trip: TripSession?

    init(latitude: Double, longitude: Double, altitude: Double, speed: Double,
         horizontalAccuracy: Double, timestamp: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.speed = speed
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
    }

    convenience init(sample: RouteSample) {
        self.init(latitude: sample.coordinate.latitude, longitude: sample.coordinate.longitude,
                  altitude: sample.altitude, speed: sample.speed,
                  horizontalAccuracy: sample.horizontalAccuracy, timestamp: sample.timestamp)
    }

    var coordinate: GeoCoordinate { GeoCoordinate(latitude: latitude, longitude: longitude) }

    var sample: RouteSample {
        RouteSample(coordinate: coordinate, altitude: altitude, speed: speed,
                    horizontalAccuracy: horizontalAccuracy, timestamp: timestamp)
    }
}
