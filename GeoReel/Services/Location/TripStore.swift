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

    func finish(_ tripID: PersistentIdentifier, endDate: Date, statistics: RouteStatistics) throws {
        let trip = try trip(tripID)
        trip.endDate = endDate
        trip.status = .finished
        trip.apply(statistics)
        try modelContext.save()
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
