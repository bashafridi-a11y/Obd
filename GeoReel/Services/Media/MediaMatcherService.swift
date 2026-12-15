import Foundation
import SwiftData
import GeoReelCore

/// Finds the trip's photos and videos in a `MediaLibrary` and stores them on the trip.
///
/// Nothing here runs on the main actor: the route is read and the result written by `TripStore`,
/// the library is queried in a detached task and matching runs in this nonisolated async
/// function. Only the `Summary` value goes back to the UI.
struct MediaMatcherService: Sendable {
    struct Summary: Sendable, Equatable {
        var matched = 0
        var withEmbeddedGPS = 0
        var interpolated = 0
        var excluded: [MediaMatchResult.Exclusion: Int] = [:]

        var message: String {
            guard matched > 0 else { return "No photos or videos were taken during this trip." }
            var text = "Placed \(matched) item\(matched == 1 ? "" : "s") on the route"
            if interpolated > 0 { text += " (\(interpolated) without GPS, positioned by capture time)" }
            text += "."
            let skipped = (excluded[.screenshot] ?? 0) + (excluded[.farFromRoute] ?? 0)
            if skipped > 0 { text += " Skipped \(skipped) screenshot\(skipped == 1 ? "" : "s") or far-away item\(skipped == 1 ? "" : "s")." }
            return text
        }
    }

    let container: ModelContainer
    var library: any MediaLibrary = PhotoKitMediaLibrary()
    var matcher = MediaMatcher()

    func matchMedia(for tripID: PersistentIdentifier) async throws -> Summary {
        let store = await TripStore.make(container: container)
        let input = try await store.mediaMatchInput(of: tripID)
        guard let window = matcher.window(for: input.route) else { return Summary() }
        let assets = try await library.assets(createdIn: window)
        let result = matcher.match(assets, route: input.route, pauses: input.pauses)
        try await store.replaceMedia(result.matched, of: tripID)

        var summary = Summary()
        summary.matched = result.matched.count
        summary.withEmbeddedGPS = result.matched.filter { $0.locationSource == .embedded }.count
        summary.interpolated = result.matched.filter { $0.locationSource == .interpolatedFromRoute }.count
        for (_, reason) in result.excluded { summary.excluded[reason, default: 0] += 1 }
        return summary
    }
}
