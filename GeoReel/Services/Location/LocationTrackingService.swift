import Foundation
import Observation
import SwiftData
import GeoReelCore

/// Records trips: provider fixes → `TripRecordingPipeline` (filter, Kalman, live stats) →
/// batched saves through `TripStore`. The work runs in a detached task that consumes one event
/// stream (fixes plus pause/resume commands, in order); the main actor only sends commands and
/// receives snapshots for the UI.
@MainActor
@Observable
final class LocationTrackingService {
    enum State: Equatable {
        case idle
        case recording(PersistentIdentifier)
        case finishing
    }

    enum RecordingError: LocalizedError {
        case alreadyRecording
        case notRecording
        case noPositionYet

        var errorDescription: String? {
            switch self {
            case .alreadyRecording: "A trip is already being recorded."
            case .notRecording: "No trip is being recorded."
            case .noPositionYet: "Waiting for the first GPS fix."
            }
        }
    }

    private enum Event: Sendable {
        case fix(ReceivedFix)
        case pause(Date)
        case resume(Date)
    }

    private(set) var state: State = .idle
    private(set) var snapshot: TrackingSnapshot = .empty
    private(set) var mode: TripMode = .driving
    private(set) var waypointCount = 0
    private(set) var lastError: String?

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let provider: any LocationProvider
    @ObservationIgnored private var store: TripStore?
    @ObservationIgnored private var events: AsyncStream<Event>.Continuation?
    @ObservationIgnored private var forwardingTask: Task<Void, Never>?
    @ObservationIgnored private var recordingTask: Task<Void, Never>?

    init(container: ModelContainer, provider: any LocationProvider = LiveLocationProvider()) {
        self.container = container
        self.provider = provider
    }

    var isRecording: Bool { if case .recording = state { true } else { false } }
    var isPaused: Bool { snapshot.isPaused }

    @discardableResult
    func start(title: String, mode: TripMode, startDate: Date = .now) async throws -> PersistentIdentifier {
        guard state == .idle else { throw RecordingError.alreadyRecording }
        let store = await TripStore.make(container: container)
        let tripID = try await store.createTrip(title: title, mode: mode, startDate: startDate)
        self.store = store
        self.mode = mode
        snapshot = .empty
        waypointCount = 0
        lastError = nil
        state = .recording(tripID)

        let (events, continuation) = AsyncStream.makeStream(of: Event.self)
        self.events = continuation
        let fixes = provider.fixes(for: mode)
        // Fixes join the command stream; when the provider ends (or stop() cancels this task)
        // the stream finishes and the recorder winds up.
        forwardingTask = Task.detached {
            for await fix in fixes { continuation.yield(.fix(fix)) }
            continuation.finish()
        }
        recordingTask = Task.detached { [weak self] in
            var pipeline = TripRecordingPipeline(mode: mode)
            var lastPublished = Date.distantPast

            func save(_ batch: [RouteSample]) async {
                guard !batch.isEmpty else { return }
                let statistics = pipeline.statistics.statistics
                do { try await store.append(batch, statistics: statistics, to: tripID) } catch { await self?.report(error) }
            }

            for await event in events {
                switch event {
                case .fix(let fix):
                    let output = pipeline.process(fix)
                    if let batch = output.batch { await save(batch) }
                    // At most ~4 UI updates a second, whatever the fix or replay rate.
                    let elapsed = fix.receivedAt.timeIntervalSince(lastPublished)
                    if output.decision?.isAccepted == true, elapsed >= 0.25 || elapsed < 0 {
                        lastPublished = fix.receivedAt
                        let snapshot = pipeline.snapshot
                        await self?.publish(snapshot)
                    }
                case .pause(let date):
                    await save(pipeline.pause(at: date))
                    let snapshot = pipeline.snapshot
                    await self?.publish(snapshot)
                case .resume(let date):
                    pipeline.resume(at: date)
                    let snapshot = pipeline.snapshot
                    await self?.publish(snapshot)
                }
            }
            // The stream ended (stopped, or a replay ran out): save the remainder and close the trip.
            // Deliberately not cancellation-aware: these saves must complete.
            await save(pipeline.flush())
            let statistics = pipeline.statistics.statistics
            let endDate = pipeline.statistics.lastTimestamp ?? startDate
            let pauses = pipeline.pauses
            do {
                try await store.finish(tripID, endDate: endDate, statistics: statistics, pauses: pauses)
            } catch {
                await self?.report(error)
            }
            var final = pipeline.snapshot
            final.isPaused = false
            await self?.publish(final)
        }
        return tripID
    }

    func pause(at date: Date = .now) {
        guard isRecording, !snapshot.isPaused else { return }
        snapshot.isPaused = true                 // immediate UI feedback; the recorder confirms
        events?.yield(.pause(date))
    }

    func resume(at date: Date = .now) {
        guard isRecording, snapshot.isPaused else { return }
        snapshot.isPaused = false
        events?.yield(.resume(date))
    }

    /// Marks the current smoothed position as a named waypoint.
    func markWaypoint(name: String, note: String? = nil, at date: Date = .now) async throws {
        guard case .recording(let tripID) = state, let store else { throw RecordingError.notRecording }
        guard let coordinate = snapshot.coordinate else { throw RecordingError.noPositionYet }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let waypoint = Waypoint(name: trimmed.isEmpty ? "Waypoint \(waypointCount + 1)" : trimmed, note: note,
                                coordinate: coordinate, timestamp: date)
        try await store.addWaypoint(waypoint, to: tripID)
        waypointCount += 1
    }

    /// Stops recording; returns once every accepted fix is saved and the trip is finished.
    func stop() async {
        guard let task = recordingTask else { return }
        state = .finishing
        forwardingTask?.cancel()                 // ends the provider stream…
        events?.finish()                         // …and the event stream, after queued events
        await task.value
        reset()
    }

    /// Waits for a finite provider (a replay) to run out, then finishes like `stop()`.
    func waitUntilProviderFinishes() async {
        guard let task = recordingTask else { return }
        await task.value
        reset()
    }

    private func reset() {
        recordingTask = nil
        forwardingTask = nil
        events = nil
        store = nil
        state = .idle
    }

    private func publish(_ snapshot: TrackingSnapshot) {
        self.snapshot = snapshot
    }

    private func report(_ error: any Error) {
        lastError = "Couldn't save the route: \(error.localizedDescription)"
    }
}
