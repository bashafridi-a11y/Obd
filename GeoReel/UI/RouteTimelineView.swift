import SwiftUI
import SwiftData
import MapKit
import Charts
import Photos
import PhotosUI
import GeoReelCore

/// A finished trip: the route on a map coloured by elevation, its photos and videos pinned where
/// they were taken, waypoints, and an elevation profile you can scrub to find a spot on the map.
struct RouteTimelineView: View {
    let trip: TripSession

    @Environment(\.modelContext) private var context
    @Environment(PermissionsManager.self) private var permissions
    @State private var overlay: RouteOverlay?
    @State private var camera: MapCameraPosition = .automatic
    @State private var selectedDistance: Double?
    @State private var selectedMediaID: String?
    @State private var isMatching = false
    @State private var matchMessage: String?
    @State private var showingFlyover = false

    var body: some View {
        VStack(spacing: 0) {
            map
            if let overlay {
                ElevationChart(profile: overlay.profile, selectedDistance: $selectedDistance,
                               mediaDistances: media.compactMap(\.routeDistance))
                    .frame(height: 120)
                    .padding(.horizontal)
                    .padding(.top, 8)
            }
            mediaStrip
        }
        .navigationTitle(trip.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Button("Map flyover", systemImage: "film") { showingFlyover = true }
                    .disabled(overlay == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                if isMatching {
                    ProgressView()
                } else {
                    Menu("Photos", systemImage: "photo.badge.plus") {
                        Button("Find trip photos & videos", systemImage: "magnifyingglass") { findMedia() }
                        if permissions.photoStatus == .limited {
                            Button("Allow more photos…", systemImage: "plus.rectangle.on.rectangle") { presentLimitedPicker() }
                        }
                    }
                }
            }
        }
        .alert("Trip photos", isPresented: Binding(get: { matchMessage != nil }, set: { if !$0 { matchMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(matchMessage ?? "")
        }
        .sheet(isPresented: $showingFlyover) { FlyoverPreviewView(trip: trip) }
        .task(id: trip.persistentModelID) { await loadOverlay() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await MediaThumbnailLoader.shared.purge() }
        }
    }

    private var media: [TripMediaItem] { trip.sortedMediaItems }

    // MARK: - Map

    private var map: some View {
        Map(position: $camera) {
            if let overlay {
                ForEach(overlay.lines) { line in
                    MapPolyline(coordinates: line.coordinates.map(\.clCoordinate))
                        .stroke(ElevationPalette.color(band: line.band, of: overlay.bandCount),
                                style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
                if let start = overlay.start {
                    Marker("Start", systemImage: "flag.fill", coordinate: start.clCoordinate).tint(.green)
                }
                if let end = overlay.end {
                    Marker("Finish", systemImage: "flag.checkered", coordinate: end.clCoordinate).tint(.red)
                }
            }
            ForEach(trip.sortedWaypoints) { waypoint in
                Marker(waypoint.name, systemImage: "mappin", coordinate: waypoint.waypoint.coordinate.clCoordinate)
                    .tint(.orange)
            }
            ForEach(media) { item in
                if let coordinate = item.coordinate {
                    Annotation(item.timestamp.formatted(date: .omitted, time: .shortened),
                               coordinate: coordinate.clCoordinate, anchor: .bottom) {
                        AssetThumbnailView(localIdentifier: item.localIdentifier, kind: item.assetType,
                                           isLivePhoto: item.isLivePhoto, duration: item.duration,
                                           side: selectedMediaID == item.localIdentifier ? 64 : 40)
                            .overlay {
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(item.locationSource == .embedded ? .white : .yellow, lineWidth: 2)
                            }
                            .shadow(radius: 2)
                            .onTapGesture { select(item) }
                    }
                    .annotationTitles(.hidden)
                }
            }
            if let marker = selectedPosition {
                Annotation("", coordinate: marker.coordinate.clCoordinate) {
                    Circle().fill(.blue).stroke(.white, lineWidth: 2).frame(width: 14, height: 14)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, pointsOfInterest: .excludingAll))
        .mapControls {
            MapCompass()
            MapScaleView()
        }
        .overlay(alignment: .topLeading) {
            if let overlay { ElevationLegend(low: overlay.profile.minAltitude, high: overlay.profile.maxAltitude).padding(8) }
        }
    }

    private var selectedPosition: RoutePosition? {
        guard let selectedDistance, let overlay, overlay.timeline.totalDistance > 0 else { return nil }
        return overlay.timeline.position(atDistanceFraction: selectedDistance / overlay.timeline.totalDistance)
    }

    // MARK: - Media strip

    @ViewBuilder private var mediaStrip: some View {
        if media.isEmpty {
            ContentUnavailableView {
                Label("No photos on this trip yet", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("GeoReel looks for photos and videos taken during the trip and pins them to the route.")
            } actions: {
                Button("Find trip photos & videos") { findMedia() }.disabled(isMatching)
            }
            .frame(maxHeight: 200)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(media) { item in
                            AssetThumbnailView(localIdentifier: item.localIdentifier, kind: item.assetType,
                                               isLivePhoto: item.isLivePhoto, duration: item.duration, side: 72)
                                .overlay {
                                    if selectedMediaID == item.localIdentifier {
                                        RoundedRectangle(cornerRadius: 9).stroke(.tint, lineWidth: 3)
                                    }
                                }
                                .overlay(alignment: .topLeading) {
                                    if item.locationSource == .interpolatedFromRoute {
                                        Image(systemName: "location.slash.fill")
                                            .font(.caption2)
                                            .padding(3)
                                            .background(.yellow, in: Circle())
                                            .padding(3)
                                            .accessibilityLabel("No GPS: placed by capture time")
                                    }
                                }
                                .id(item.localIdentifier)
                                .onTapGesture { select(item) }
                        }
                    }
                    .padding()
                }
                .frame(height: 104)
                .onChange(of: selectedMediaID) { _, id in
                    guard let id else { return }
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    // MARK: - Actions

    private func select(_ item: TripMediaItem) {
        selectedMediaID = item.localIdentifier
        selectedDistance = item.routeDistance
        if let coordinate = item.coordinate {
            withAnimation {
                camera = .camera(MapCamera(centerCoordinate: coordinate.clCoordinate, distance: 3_000, pitch: 45))
            }
        }
    }

    private func loadOverlay() async {
        let samples = trip.routeSamples
        let pauses = trip.pauseIntervals
        overlay = await Task.detached(priority: .userInitiated) {
            RouteOverlay(route: samples, pauses: pauses)
        }.value
    }

    private func findMedia() {
        let container = context.container
        let tripID = trip.persistentModelID
        isMatching = true
        Task {
            defer { isMatching = false }
            if !permissions.canReadPhotos { await permissions.requestPhotos() }
            guard permissions.canReadPhotos else {
                matchMessage = "GeoReel needs access to your photo library to find the trip's photos. You can allow it in Settings."
                return
            }
            do {
                let summary = try await MediaMatcherService(container: container).matchMedia(for: tripID)
                matchMessage = summary.message
            } catch {
                matchMessage = "Couldn't read the photo library: \(error.localizedDescription)"
            }
        }
    }

    private func presentLimitedPicker() {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        Task {
            // The handler runs once the picker closes; only the continuation crosses threads.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top) { _ in done.resume() }
            }
            permissions.refresh()
            findMedia()
        }
    }
}

/// Route geometry for the map and chart, built off the main actor.
struct RouteOverlay: Sendable {
    let bandCount = 6
    let lines: [RouteDisplay.Line]
    let profile: ElevationProfile
    let timeline: RouteTimeline
    let start: GeoCoordinate?
    let end: GeoCoordinate?

    init(route: [RouteSample], pauses: [DateInterval]) {
        lines = RouteDisplay.elevationLines(route: route, pauses: pauses, bandCount: bandCount)
        profile = ElevationProfile(samples: route)
        timeline = RouteTimeline(samples: route)
        start = route.first?.coordinate
        end = route.last?.coordinate
    }
}

/// Low = green, high = deep red: reads as "valley to summit" at a glance.
enum ElevationPalette {
    static func color(band: Int, of count: Int) -> Color {
        let t = count > 1 ? Double(band) / Double(count - 1) : 0
        return Color(hue: 0.33 * (1 - t), saturation: 0.85, brightness: 0.85 - 0.15 * t)
    }

    static func gradient(count: Int) -> LinearGradient {
        LinearGradient(colors: (0..<count).map { color(band: $0, of: count) }, startPoint: .leading, endPoint: .trailing)
    }
}

private struct ElevationLegend: View {
    let low: Double?
    let high: Double?

    var body: some View {
        if let low, let high {
            HStack(spacing: 6) {
                Text(format(low))
                RoundedRectangle(cornerRadius: 2).fill(ElevationPalette.gradient(count: 6)).frame(width: 60, height: 6)
                Text(format(high))
            }
            .font(.caption2.monospacedDigit())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
        }
    }

    private func format(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                                                                   numberFormatStyle: .number.precision(.fractionLength(0))))
    }
}

/// Elevation against distance, with the photo positions as ticks and a scrubbable selection.
private struct ElevationChart: View {
    let profile: ElevationProfile
    @Binding var selectedDistance: Double?
    let mediaDistances: [Double]

    var body: some View {
        Chart {
            ForEach(profile.points, id: \.distance) { point in
                AreaMark(x: .value("Distance", point.distance / 1000),
                         yStart: .value("Base", lowerBound),
                         yEnd: .value("Elevation", point.altitude))
                    .foregroundStyle(ElevationPalette.gradient(count: 6).opacity(0.35))
                LineMark(x: .value("Distance", point.distance / 1000), y: .value("Elevation", point.altitude))
                    .foregroundStyle(.primary.opacity(0.7))
            }
            ForEach(mediaDistances, id: \.self) { distance in
                RuleMark(x: .value("Photo", distance / 1000), yStart: .value("Base", lowerBound),
                         yEnd: .value("Tick", lowerBound + (upperBound - lowerBound) * 0.12))
                    .foregroundStyle(.yellow)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
            if let selectedDistance {
                RuleMark(x: .value("Selected", selectedDistance / 1000))
                    .foregroundStyle(.blue)
                    .annotation(position: .top, overflowResolution: .init(x: .fit, y: .disabled)) {
                        if let altitude = profile.altitude(atDistance: selectedDistance) {
                            Text("\(Int(altitude.rounded())) m · \(selectedDistance / 1000, format: .number.precision(.fractionLength(1))) km")
                                .font(.caption2.monospacedDigit())
                                .padding(4)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
            }
        }
        .chartYScale(domain: lowerBound...upperBound)
        .chartXAxisLabel("km")
        .chartXSelection(value: kilometerSelection)
    }

    private var lowerBound: Double { (profile.minAltitude ?? 0) - 20 }
    private var upperBound: Double { max((profile.maxAltitude ?? 0) + 20, lowerBound + 40) }

    private var kilometerSelection: Binding<Double?> {
        Binding(get: { selectedDistance.map { $0 / 1000 } },
                set: { selectedDistance = $0.map { $0 * 1000 } })
    }
}

#Preview {
    let container = try! GeoReelSchema.makeContainer(inMemory: true)
    let trip = TripSession.insertSimulated(SimulatedTripGenerator.trailRidgeRoad(), into: container.mainContext)
    return NavigationStack { RouteTimelineView(trip: trip) }
        .modelContainer(container)
        .environment(PermissionsManager())
}
