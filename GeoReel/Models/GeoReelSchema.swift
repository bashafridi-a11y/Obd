import Foundation
import SwiftData

enum GeoReelSchema {
    static var models: [any PersistentModel.Type] { [TripSession.self, RoutePoint.self, TripMediaItem.self, TripWaypoint.self] }

    static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        if !inMemory {
            // The default store lives in Application Support, which a fresh install doesn't have yet;
            // without it Core Data logs a failed open and a recovery on first launch.
            try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        }
        return try ModelContainer(for: Schema(models), configurations: ModelConfiguration(isStoredInMemoryOnly: inMemory))
    }
}
