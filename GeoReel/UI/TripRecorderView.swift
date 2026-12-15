import SwiftUI
import GeoReelCore

/// Start/stop a recording and watch live numbers.
struct TripRecorderView: View {
    @Environment(LocationTrackingService.self) private var tracking
    @Environment(PermissionsManager.self) private var permissions
    @Environment(\.dismiss) private var dismiss
    @State private var mode: TripMode = .driving
    @State private var title = ""
    @State private var startError: String?
    @State private var showingWaypointPrompt = false
    @State private var waypointName = ""

    var body: some View {
        NavigationStack {
            Form {
                if tracking.state == .idle {
                    setupSection
                } else {
                    liveSection
                }
                if let message = startError ?? tracking.lastError {
                    Section { Text(message).foregroundStyle(.red) }
                }
            }
            .navigationTitle(tracking.state == .idle ? "New trip" : tracking.isPaused ? "Paused" : "Recording")
            .alert("Mark this spot", isPresented: $showingWaypointPrompt) {
                TextField("Name", text: $waypointName)
                Button("Save") {
                    let name = waypointName
                    Task {
                        do { try await tracking.markWaypoint(name: name) } catch { startError = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }

    private var setupSection: some View {
        Section {
            TextField("Trip name", text: $title)
            Picker("Travelling by", selection: $mode) {
                Label("Car", systemImage: "car").tag(TripMode.driving)
                Label("Bike", systemImage: "bicycle").tag(TripMode.cycling)
                Label("Foot", systemImage: "figure.walk").tag(TripMode.walking)
            }
            if !permissions.canTrackInBackground {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Allow location \"Always\" so the route keeps recording with the screen off.")
                        .font(.footnote)
                    Button("Allow location access") { permissions.requestLocation() }
                }
            }
            Button("Start recording", systemImage: "record.circle") {
                Task {
                    do {
                        startError = nil
                        let name = title.isEmpty ? Date.now.formatted(date: .abbreviated, time: .shortened) : title
                        try await tracking.start(title: name, mode: mode)
                    } catch {
                        startError = "Couldn't start: \(error.localizedDescription)"
                    }
                }
            }
            .disabled(permissions.locationStatus == .denied || permissions.locationStatus == .restricted)
        }
    }

    private var liveSection: some View {
        let snapshot = tracking.snapshot
        let stats = snapshot.statistics
        return Group {
            Section {
                LabeledContent("Distance", value: Measurement(value: stats.distanceMeters, unit: UnitLength.meters)
                    .formatted(.measurement(width: .abbreviated, usage: .road)))
                LabeledContent("Time", value: Duration.seconds(stats.duration).formatted(.time(pattern: .hourMinuteSecond)))
                LabeledContent("Moving time", value: Duration.seconds(stats.movingTime).formatted(.time(pattern: .hourMinuteSecond)))
                LabeledContent("Speed", value: Measurement(value: snapshot.currentSpeed, unit: UnitSpeed.metersPerSecond)
                    .formatted(.measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0)))))
                LabeledContent("Climb", value: Measurement(value: stats.elevationGainMeters, unit: UnitLength.meters)
                    .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0)))))
                LabeledContent("Fixes kept / dropped", value: "\(snapshot.acceptedFixCount) / \(snapshot.rejectedFixCount)")
                LabeledContent("Waypoints", value: "\(tracking.waypointCount)")
            }
            Section {
                if tracking.isPaused {
                    Button("Resume", systemImage: "play.circle") { tracking.resume() }
                } else {
                    Button("Pause", systemImage: "pause.circle") { tracking.pause() }
                }
                Button("Mark this spot", systemImage: "mappin.and.ellipse") {
                    waypointName = ""
                    showingWaypointPrompt = true
                }
                .disabled(snapshot.coordinate == nil || tracking.state == .finishing)
            }
            Section {
                Button("Stop and save", systemImage: "stop.circle", role: .destructive) {
                    Task {
                        await tracking.stop()
                        dismiss()
                    }
                }
                .disabled(tracking.state == .finishing)
            }
        }
    }
}
