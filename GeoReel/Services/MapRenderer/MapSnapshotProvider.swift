import Foundation
import CoreGraphics
import ImageIO
import MapKit
import UIKit
import UniformTypeIdentifiers
import GeoReelCore

/// Map look of the flyover.
enum MapTimelapseStyle: String, CaseIterable, Sendable, Identifiable {
    case standard
    case satellite
    case hybrid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Map"
        case .satellite: "Satellite"
        case .hybrid: "Hybrid"
        }
    }
}

/// Produces the one large map image a flyover is cut from. Faked in tests.
protocol MapSnapshotProviding: Sendable {
    /// An image of exactly `spec.mapRect`; ideally `spec.pixelWidth × spec.pixelHeight` pixels
    /// (the renderer rescales if not). The Apple Maps logo and legal text must be in it.
    func snapshot(for spec: MapSnapshotSpec, style: MapTimelapseStyle) async throws -> CGImage
}

enum MapSnapshotError: Error {
    case noImage
}

/// `MKMapSnapshotter` at 2× scale, so the size in points is half the pixel size and the
/// attribution MapKit draws is crisp.
struct MapKitSnapshotProvider: MapSnapshotProviding {
    var scale: CGFloat = 2

    func snapshot(for spec: MapSnapshotSpec, style: MapTimelapseStyle) async throws -> CGImage {
        let options = MKMapSnapshotter.Options()
        let world = MKMapSize.world
        options.mapRect = MKMapRect(x: spec.mapRect.origin.x * world.width, y: spec.mapRect.origin.y * world.height,
                                    width: spec.mapRect.width * world.width, height: spec.mapRect.height * world.height)
        options.size = CGSize(width: CGFloat(spec.pixelWidth) / scale, height: CGFloat(spec.pixelHeight) / scale)
        let scale = scale
        options.traitCollection = UITraitCollection(mutations: { traits in
            traits.displayScale = scale
            traits.userInterfaceStyle = .light
        })
        options.preferredConfiguration = switch style {
        case .standard: MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
        case .satellite: MKImageryMapConfiguration(elevationStyle: .flat)
        case .hybrid: MKHybridMapConfiguration(elevationStyle: .flat)
        }
        options.pointOfInterestFilter = .excludingAll

        let snapshot = try await MKMapSnapshotter(options: options).start()
        guard let image = snapshot.image.cgImage else { throw MapSnapshotError.noImage }
        return image
    }
}

/// Keeps snapshots as JPEG in Caches, keyed by map rect, size and style: re-rendering a trip's
/// flyover (another length, the reel export) does not ask MapKit again.
struct DiskCachedSnapshotProvider: MapSnapshotProviding {
    let base: any MapSnapshotProviding
    let directory: URL

    init(base: any MapSnapshotProviding = MapKitSnapshotProvider(), directory: URL? = nil) {
        self.base = base
        self.directory = directory
            ?? URL.cachesDirectory.appending(path: "MapSnapshots", directoryHint: .isDirectory)
    }

    func fileURL(for spec: MapSnapshotSpec, style: MapTimelapseStyle) -> URL {
        directory.appending(path: "\(spec.cacheKey)-\(style.rawValue).jpg")
    }

    func snapshot(for spec: MapSnapshotSpec, style: MapTimelapseStyle) async throws -> CGImage {
        let url = fileURL(for: spec, style: style)
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
            return image
        }
        let image = try await base.snapshot(for: spec, style: style)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
            if !CGImageDestinationFinalize(destination) { try? FileManager.default.removeItem(at: url) }
        }
        return image
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}
