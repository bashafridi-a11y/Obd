import Foundation
import SwiftData
import UniformTypeIdentifiers
import GeoReelCore

extension UTType {
    static let gpx = UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml
}

/// Imports a GPX file (from Files, another tracking app, a watch export…) as a finished trip.
enum GPXImportService {
    struct Result: Sendable {
        var tripID: PersistentIdentifier
        var title: String
        var pointCount: Int
        var waypointCount: Int
        var rejectedFixCount: Int
    }

    /// Reads, parses and filters off the main actor; `url` may be security-scoped (file importer).
    static func importFile(at url: URL, container: ModelContainer, mode: TripMode? = nil) async throws -> Result {
        let imported = try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            return try GPXTripImporter.importTrack(GPX.decode(data), mode: mode)
        }.value
        let title = imported.name ?? url.deletingPathExtension().lastPathComponent
        let store = await TripStore.make(container: container)
        let tripID = try await store.importTrip(imported, title: title)
        return Result(tripID: tripID, title: title, pointCount: imported.samples.count,
                      waypointCount: imported.waypoints.count, rejectedFixCount: imported.rejectedFixCount)
    }

    static func message(for error: any Error) -> String {
        switch error {
        case GPXError.noPoints: "The file has no track points."
        case GPXError.pointMissingTime: "The track has no timestamps, so it looks like a planned route rather than a recorded trip."
        case GPXError.malformed: "The file isn't valid GPX."
        case GPXImportError.tooFewPoints: "The track has too few usable points."
        default: error.localizedDescription
        }
    }
}
