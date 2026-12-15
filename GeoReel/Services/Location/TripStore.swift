import Foundation
import SwiftData
import GeoReelCore

/// Background SwiftData writer for recordings. Only `PersistentIdentifier`s and Core value types
/// cross into or out of it.
///
/// Create it off the main actor (`TripStore.make(container:)`): on iOS 17 a `ModelActor`
/// initialized on the main thread runs its context there.
@ModelActor
actor TripStore {
    enum StoreError: Error { case tripNotFound }

    static func make(container: ModelContainer) async -> TripStore {
        await Task.detached { TripStore(modelContainer: container) }.value
    }

    func createTrip(title: String, mode: TripMode, startDate: Date) throws -> PersistentIdentifier {
        let trip = TripSession(title: title, startDate: startDate, status: .recording)
        trip.mode = mode
        modelContext.insert(trip)
        try modelContext.save()
        return trip.persistentModelID
    }

    /// Appends one batch and refreshes the cached statistics in a single save.
    func append(_ samples: [RouteSample], statistics: RouteStatistics, to tripID: PersistentIdentifier) throws {
        let trip = try trip(tripID)
        for sample in samples {
            let point = RoutePoint(sample: sample)
            modelContext.insert(point)
            // Set the to-one side: appending to `trip.routePoints` would fault in the whole route.
            point.trip = trip
        }
        trip.apply(statistics)
        try modelContext.save()
    }

    func finish(_ tripID: PersistentIdentifier, endDate: Date, statistics: RouteStatistics,
                pauses: [DateInterval] = []) throws {
        let trip = try trip(tripID)
        trip.endDate = endDate
        trip.status = .finished
        trip.apply(statistics)
        trip.pauseIntervals = pauses
        try modelContext.save()
    }

    func addWaypoint(_ waypoint: Waypoint, to tripID: PersistentIdentifier) throws {
        let trip = try trip(tripID)
        let model = TripWaypoint(waypoint)
        modelContext.insert(model)
        model.trip = trip
        try modelContext.save()
    }

    /// Saves a GPX import as a finished trip.
    func importTrip(_ imported: ImportedTrip, title: String) throws -> PersistentIdentifier {
        let trip = TripSession(title: title, startDate: imported.startDate, endDate: imported.endDate, status: .finished)
        trip.mode = imported.mode
        trip.pauseIntervals = imported.pauses
        trip.apply(imported.statistics)
        modelContext.insert(trip)
        for (index, sample) in imported.samples.enumerated() {
            let point = RoutePoint(sample: sample)
            modelContext.insert(point)
            point.trip = trip
            // Keep the context's pending changes bounded on long tracks.
            if index % 5_000 == 4_999 { try modelContext.save() }
        }
        for waypoint in imported.waypoints {
            let model = TripWaypoint(waypoint)
            modelContext.insert(model)
            model.trip = trip
        }
        try modelContext.save()
        return trip.persistentModelID
    }

    func waypoints(of tripID: PersistentIdentifier) throws -> [Waypoint] {
        try trip(tripID).sortedWaypoints.map(\.waypoint)
    }

    func pauses(of tripID: PersistentIdentifier) throws -> [DateInterval] {
        try trip(tripID).pauseIntervals
    }

    /// What `MediaMatcher` needs: the time-ordered route and the pauses.
    func mediaMatchInput(of tripID: PersistentIdentifier) throws -> (route: [RouteSample], pauses: [DateInterval]) {
        let trip = try trip(tripID)
        return (trip.routeSamples, trip.pauseIntervals)
    }

    /// Makes the trip's media exactly `matched`: items already on the trip (same
    /// `localIdentifier`) are updated in place, new ones inserted, the rest deleted.
    func replaceMedia(_ matched: [MatchedMedia], of tripID: PersistentIdentifier) throws {
        let trip = try trip(tripID)
        var existing = Dictionary(trip.mediaItems.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        for match in matched {
            if let item = existing.removeValue(forKey: match.asset.id) {
                item.assetTypeRaw = match.asset.kind.rawValue
                item.timestamp = match.timestamp
                item.orderIndex = match.orderIndex
                item.duration = match.asset.duration
                item.setCoordinate(match.coordinate, source: match.locationSource)
                item.routePointIndex = match.routeIndex
                item.routeDistance = match.routeDistance
                item.isLivePhoto = match.asset.isLivePhoto
            } else {
                let item = TripMediaItem(match)
                modelContext.insert(item)
                item.trip = trip
            }
        }
        for item in existing.values { modelContext.delete(item) }
        try modelContext.save()
    }

    /// Media of a trip in trip order (tests).
    func media(of tripID: PersistentIdentifier) throws -> [MediaAssetDescriptor] {
        try trip(tripID).sortedMediaItems.map(\.assetDescriptor)
    }

    /// Route samples of a trip, time-ordered (tests and debugging).
    func routeSamples(of tripID: PersistentIdentifier) throws -> [RouteSample] {
        try trip(tripID).routeSamples
    }

    func statistics(of tripID: PersistentIdentifier) throws -> (status: TripStatus, distance: Double, endDate: Date?) {
        let trip = try trip(tripID)
        return (trip.status, trip.distanceMeters, trip.endDate)
    }

    private func trip(_ id: PersistentIdentifier) throws -> TripSession {
        guard let trip = modelContext.model(for: id) as? TripSession else { throw StoreError.tripNotFound }
        return trip
    }
}
