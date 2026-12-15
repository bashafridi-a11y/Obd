import SwiftData

enum GeoReelSchema {
    static var models: [any PersistentModel.Type] { [TripSession.self, RoutePoint.self, TripMediaItem.self] }

    static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        try ModelContainer(for: Schema(models), configurations: ModelConfiguration(isStoredInMemoryOnly: inMemory))
    }
}
