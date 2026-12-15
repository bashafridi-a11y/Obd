import Foundation
import SwiftData
import GeoReelCore

/// Where a media item's coordinate came from.
enum MediaLocationSource: String, Codable {
    /// The asset's own GPS (`PHAsset.location` / EXIF).
    case embedded
    /// No GPS on the asset: position on the route at the capture time.
    case interpolatedFromRoute
    case unknown
}

/// A photo or video from the library, placed on the trip timeline.
@Model
final class TripMediaItem {
    /// `PHAsset.localIdentifier`.
    var localIdentifier: String
    var assetTypeRaw: String
    var latitude: Double?
    var longitude: Double?
    var locationSourceRaw: String
    var timestamp: Date
    /// Chronological position within the trip (0-based).
    var orderIndex: Int
    /// Video length in seconds; nil for photos.
    var duration: Double?
    /// Index into the trip's time-sorted route the item is pinned to.
    var routePointIndex: Int?
    var trip: TripSession?

    init(localIdentifier: String, kind: MediaKind, timestamp: Date, orderIndex: Int, duration: Double? = nil) {
        self.localIdentifier = localIdentifier
        self.assetTypeRaw = kind.rawValue
        self.timestamp = timestamp
        self.orderIndex = orderIndex
        self.duration = duration
        self.locationSourceRaw = MediaLocationSource.unknown.rawValue
    }

    var assetType: MediaKind { MediaKind(rawValue: assetTypeRaw) ?? .photo }

    var locationSource: MediaLocationSource { MediaLocationSource(rawValue: locationSourceRaw) ?? .unknown }

    var coordinate: GeoCoordinate? {
        guard let latitude, let longitude else { return nil }
        return GeoCoordinate(latitude: latitude, longitude: longitude)
    }

    func setCoordinate(_ coordinate: GeoCoordinate?, source: MediaLocationSource) {
        latitude = coordinate?.latitude
        longitude = coordinate?.longitude
        locationSourceRaw = (coordinate == nil ? MediaLocationSource.unknown : source).rawValue
    }
}
