import Foundation
import SwiftData
import GeoReelCore

/// A spot the user marked while recording, or a GPX waypoint from an import.
@Model
final class TripWaypoint {
    var id: UUID
    var name: String
    var note: String?
    var latitude: Double
    var longitude: Double
    var altitude: Double?
    var timestamp: Date?
    var trip: TripSession?

    init(_ waypoint: Waypoint) {
        id = waypoint.id
        name = waypoint.name
        note = waypoint.note
        latitude = waypoint.coordinate.latitude
        longitude = waypoint.coordinate.longitude
        altitude = waypoint.altitude
        timestamp = waypoint.timestamp
    }

    var waypoint: Waypoint {
        Waypoint(id: id, name: name, note: note, coordinate: GeoCoordinate(latitude: latitude, longitude: longitude),
                 altitude: altitude, timestamp: timestamp)
    }
}
