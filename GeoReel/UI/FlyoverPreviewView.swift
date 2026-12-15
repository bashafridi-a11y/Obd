import SwiftUI
import AVKit
import GeoReelCore

/// Renders the trip's map flyover and plays it. The file lives in the temporary directory and is
/// deleted when the sheet closes (the reel export renders its own copy).
struct FlyoverPreviewView: View {
    let trip: TripSession

    @Environment(\.dismiss) private var dismiss
    @State private var style: MapTimelapseStyle = .standard
    @State private var duration: Double = 6
    @State private var phase: Phase = .idle
    @State private var player: AVPlayer?
    @State private var fileURL: URL?
    @State private var renderTask: Task<Void, Never>?

    private enum Phase: Equatable {
        case idle
        case snapshot
        case rendering(Double)
        case done
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                preview
                    .aspectRatio(9 / 16, contentMode: .fit)
                    .frame(maxHeight: .infinity)
                    .background(.black, in: RoundedRectangle(cornerRadius: 12))
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                Picker("Map", selection: $style) {
                    ForEach(MapTimelapseStyle.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Length", selection: $duration) {
                    Text("4 s").tag(4.0)
                    Text("6 s").tag(6.0)
                    Text("10 s").tag(10.0)
                }
                .pickerStyle(.segmented)

                Button(isRendering ? "Cancel" : "Render flyover", systemImage: isRendering ? "xmark" : "film") {
                    isRendering ? cancel() : render()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .navigationTitle("Map flyover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if let fileURL, phase == .done {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: fileURL)
                    }
                }
            }
        }
        .onDisappear {
            cancel()
            cleanUp()
        }
    }

    private var isRendering: Bool {
        switch phase {
        case .snapshot, .rendering: true
        default: false
        }
    }

    @ViewBuilder private var preview: some View {
        switch phase {
        case .idle:
            ContentUnavailableView("Flyover", systemImage: "map",
                                   description: Text("A \(Int(duration))-second map animation of the route with your photo spots."))
        case .snapshot:
            ProgressView("Loading map…").tint(.white).foregroundStyle(.white)
        case .rendering(let progress):
            ProgressView(value: progress) { Text("Rendering") } currentValueLabel: {
                Text(progress, format: .percent.precision(.fractionLength(0)))
            }
            .tint(.white).foregroundStyle(.white).padding(32)
        case .done:
            if let player { VideoPlayer(player: player) }
        case .failed(let message):
            ContentUnavailableView("Couldn't render", systemImage: "exclamationmark.triangle",
                                   description: Text(message))
        }
    }

    private func render() {
        cleanUp()
        let route = trip.routeSamples
        let pauses = trip.pauseIntervals
        let pins = trip.sortedMediaItems.compactMap { item -> TimelapsePin? in
            guard let coordinate = item.coordinate else { return nil }
            return TimelapsePin(id: item.localIdentifier, coordinate: coordinate,
                                routeDistance: item.routeDistance ?? 0, kind: item.assetType)
        }
        let style = style
        let configuration = MapTimelapseConfiguration(duration: duration)
        phase = .snapshot

        renderTask = Task {
            let plan = await Task.detached(priority: .userInitiated) {
                MapTimelapsePlan(route: route, pauses: pauses, pins: pins, configuration: configuration)
            }.value
            guard let plan else {
                phase = .failed("This trip has no route points.")
                return
            }
            do {
                for try await event in MapTimelapseRenderer.shared.render(plan, style: style) {
                    switch event {
                    case .snapshotReady: phase = .rendering(0)
                    case .progress(let value): phase = .rendering(value)
                    case .finished(let url):
                        fileURL = url
                        let player = AVPlayer(url: url)
                        self.player = player
                        phase = .done
                        player.play()
                    }
                }
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func cancel() {
        renderTask?.cancel()
        renderTask = nil
        if isRendering { phase = .idle }
    }

    private func cleanUp() {
        player?.pause()
        player = nil
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
    }
}

extension MapTimelapseRenderer {
    /// One renderer for the app so snapshot requests and GPU work are serialized.
    static let shared = MapTimelapseRenderer()
}
