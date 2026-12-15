import SwiftUI
import SwiftData
import GeoReelCore

/// Trip list. The recorder, the route timeline and (Steps 4–6) the reel screens hang off this.
struct RootView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \TripSession.startDate, order: .reverse) private var trips: [TripSession]
    @State private var showingRecorder = false
    @State private var showingImporter = false
    @State private var importMessage: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(trips) { trip in
                    NavigationLink(value: trip) { TripRow(trip: trip) }
                }
                .onDelete { offsets in
                    for index in offsets { context.delete(trips[index]) }
                }
            }
            .overlay {
                if trips.isEmpty {
                    ContentUnavailableView("No trips yet", systemImage: "map",
                                           description: Text("Record a drive, hike or ride to make a reel."))
                }
            }
            .navigationTitle("GeoReel")
            .navigationDestination(for: TripSession.self) { trip in RouteTimelineView(trip: trip) }
            .sheet(isPresented: $showingRecorder) { TripRecorderView() }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.gpx]) { result in
                switch result {
                case .success(let url): importGPX(url)
                case .failure(let error): importMessage = error.localizedDescription
                }
            }
            .alert("GPX import", isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importMessage ?? "")
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Import GPX", systemImage: "square.and.arrow.down") { showingImporter = true }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Record trip", systemImage: "record.circle") { showingRecorder = true }
                }
                #if DEBUG
                ToolbarItem(placement: .secondaryAction) {
                    Button("Load simulated trip", systemImage: "wand.and.stars") {
                        TripSession.insertSimulated(SimulatedTripGenerator.trailRidgeRoad(), into: context)
                    }
                }
                #endif
            }
        }
    }
}

extension RootView {
    private func importGPX(_ url: URL) {
        let container = context.container
        Task {
            do {
                let result = try await GPXImportService.importFile(at: url, container: container)
                var message = "Imported “\(result.title)”: \(result.pointCount) points"
                if result.waypointCount > 0 { message += ", \(result.waypointCount) waypoints" }
                if result.rejectedFixCount > 0 { message += " (\(result.rejectedFixCount) noisy points dropped)" }
                importMessage = message + "."
            } catch {
                importMessage = GPXImportService.message(for: error)
            }
        }
    }
}

private struct TripRow: View {
    let trip: TripSession

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(trip.title).font(.headline)
            HStack(spacing: 12) {
                Label(Measurement(value: trip.distanceMeters, unit: UnitLength.meters)
                        .formatted(.measurement(width: .abbreviated, usage: .road)),
                      systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                Label(Measurement(value: trip.elevationGainMeters, unit: UnitLength.meters)
                        .formatted(.measurement(width: .abbreviated, usage: .asProvided)),
                      systemImage: "mountain.2")
                Label("\(trip.mediaItems.count)", systemImage: "photo.on.rectangle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(trip.startDate, format: .dateTime.day().month().year().hour().minute())
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

#Preview {
    let container = try! GeoReelSchema.makeContainer(inMemory: true)
    TripSession.insertSimulated(SimulatedTripGenerator.trailRidgeRoad(), into: container.mainContext)
    return RootView()
        .modelContainer(container)
        .environment(PermissionsManager())
        .environment(LocationTrackingService(container: container,
                                             provider: ReplayLocationProvider(samples: SimulatedTripGenerator.trailRidgeRoad().samples)))
}
