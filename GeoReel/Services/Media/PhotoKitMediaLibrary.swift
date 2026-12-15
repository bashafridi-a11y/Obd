import Foundation
import Photos
import GeoReelCore

enum MediaLibraryError: Error {
    /// No read access (denied, restricted or not asked yet).
    case notAuthorized
}

/// `MediaLibrary` over the user's photo library. Only metadata is read here: no image or video
/// data is loaded, so a fetch of thousands of assets stays cheap.
struct PhotoKitMediaLibrary: MediaLibrary {
    func assets(createdIn interval: DateInterval) async throws -> [MediaAssetDescriptor] {
        try await Task.detached(priority: .userInitiated) {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited else { throw MediaLibraryError.notAuthorized }

            let options = PHFetchOptions()
            options.predicate = NSPredicate(
                format: "creationDate >= %@ AND creationDate <= %@ AND (mediaType == %@ OR mediaType == %@)",
                interval.start as NSDate, interval.end as NSDate,
                NSNumber(value: PHAssetMediaType.image.rawValue), NSNumber(value: PHAssetMediaType.video.rawValue))
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            // Own library and synced albums; shared-album copies are reduced in size and lose GPS.
            options.includeAssetSourceTypes = [.typeUserLibrary, .typeiTunesSynced]

            let result = PHAsset.fetchAssets(with: options)
            var descriptors: [MediaAssetDescriptor] = []
            descriptors.reserveCapacity(result.count)
            for index in 0..<result.count {
                descriptors.append(MediaAssetDescriptor(result.object(at: index)))
            }
            return descriptors
        }.value
    }
}

extension MediaAssetDescriptor {
    init(_ asset: PHAsset) {
        var location: GeoCoordinate?
        if let clLocation = asset.location, clLocation.horizontalAccuracy >= 0 {
            location = GeoCoordinate(clLocation.coordinate)
        }
        self.init(id: asset.localIdentifier,
                  kind: asset.mediaType == .video ? .video : .photo,
                  creationDate: asset.creationDate,
                  location: location,
                  duration: asset.mediaType == .video ? asset.duration : nil,
                  isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
                  isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot))
    }
}
