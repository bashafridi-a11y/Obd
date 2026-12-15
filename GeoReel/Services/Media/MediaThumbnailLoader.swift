import Foundation
import Photos
import UIKit

/// Small thumbnails of library assets for the map and the media strip.
///
/// Images are requested at the displayed size only (never full resolution), iCloud originals are
/// downloaded on demand with progress, and the cache is dropped on a memory warning.
actor MediaThumbnailLoader {
    static let shared = MediaThumbnailLoader()

    private let manager = PHCachingImageManager()
    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 300
    }

    /// - Parameter progress: iCloud download progress (0…1), called on an arbitrary thread.
    /// - Returns: nil when the asset no longer exists or cannot be read (e.g. limited access).
    func thumbnail(for localIdentifier: String, pointSize: CGSize, scale: CGFloat,
                   progress: (@Sendable (Double) -> Void)? = nil) async -> UIImage? {
        let targetSize = CGSize(width: pointSize.width * scale, height: pointSize.height * scale)
        let key = "\(localIdentifier)@\(Int(targetSize.width))x\(Int(targetSize.height))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            return nil
        }

        let options = PHImageRequestOptions()
        // One callback with the final image (no degraded first pass), so the continuation
        // resumes exactly once.
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        if let progress {
            options.progressHandler = { value, _, _, _ in progress(value) }
        }

        let image: UIImage? = await withCheckedContinuation { continuation in
            manager.requestImage(for: asset, targetSize: targetSize, contentMode: .aspectFill,
                                 options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    func purge() {
        cache.removeAllObjects()
        manager.stopCachingImagesForAllAssets()
    }
}
