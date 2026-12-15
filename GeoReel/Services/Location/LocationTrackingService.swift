import Foundation
import Observation
import SwiftData
import GeoReelCore

/// Records trips: provider fixes → `TripRecordingPipeline` (filter, Kalman, live stats) →
/// batched saves through `TripStore`. The work runs in a detached task; the main actor only
/// receives snapshots for the UI.
@MainActor
@Observable
final class LocationTrackingService {
    enum State: Equatable {
        case idle
        case recording(PersistentIdentifier)
        case finishing
    }

    private(set) var state: State = .idle
    private(set) var snapshot: TrackingSnapshot = .empty
    private(set) var mode: TripMode = .driving
    private(set) var lastError: String?

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let provider: any LocationProvider
    @ObservationIgnored private var recordingTask: Task<Void, Never>?

    init(container: ModelContainer, provider: any LocationProvider = LiveLocationProvider()) {
        self.container = container
        self.provider = provider
    }

    var isRecording: Bool { if case .recording = state { true } else { false } }

    @discardableResult
    func start(title: String, mode: TripMode, startDate: Date = .now) async throws -> PersistentIdentifier {
        guard state == .idle else { throw RecordingError.alreadyRecording }
        let store = await TripStore.make(container: container)
        let tripID = try await store.createTrip(title: title, mode: mode, startDate: startDate)
        self.mode = mode
        snapshot = .empty
        lastError = nil
        state = .recording(tripID)

        let fixes = provider.fixes(for: mode)
        recordingTask = Task.detached { [weak self] in
            var pipeline = TripRecordingPipeline(mode: mode)
            var lastPublished = Date.distantPast
            for await fix in fixes {
                let output = pipeline.process(fix)
                if let batch = output.batch {
                    let statistics = pipeline.statistics.statistics
                    do { try await store.append(batch, statistics: statistics, to: tripID) } catch { await self?.report(error) }
                }
                // At most ~4 UI updates a second, whatever the fix or replay rate.
                let elapsed = fix.receivedAt.timeIntervalSince(lastPublished)
                if output.decision.isAccepted, elapsed >= 0.25 || elapsed < 0 {
                    lastPublished = fix.receivedAt
                    let snapshot = pipeline.snapshot
                    await self?.publish(snapshot)
                }
            }
            // The stream ended (stopped, or a replay ran out): save the remainder and close the trip.
            // Deliberately not cancellation-aware: these saves must complete after `stop()` cancels.
            let rest = pipeline.flush()
            let statistics = pipeline.statistics.statistics
            let endDate = pipeline.statistics.lastTimestamp ?? startDate
            do {
                if !rest.isEmpty { try await store.append(rest, statistics: statistics, to: tripID) }
                try await store.finish(tripID, endDate: endDate, statistics: statistics)
            } catch {
                await self?.report(error)
            }
            let final = pipeline.snapshot
            await self?.publish(final)
        }
        return tripID
    }

    /// Stops recording; returns once every accepted fix is saved and the trip is finished.
    func stop() async {
        guard let task = recordingTask else { return }
        state = .finishing
        task.cancel()
        await task.value
        recordingTask = nil
        state = .idle
    }

    /// Waits for a finite provider (a replay) to run out, then finishes like `stop()`.
    func waitUntilProviderFinishes() async {
        guard let task = recordingTask else { return }
        await task.value
        recordingTask = nil
        state = .idle
    }

    private func publish(_ snapshot: TrackingSnapshot) {
        self.snapshot = snapshot
    }

    private func report(_ error: any Error) {
        lastError = "Couldn't save the route: \(error.localizedDescription)"
    }

    enum RecordingError: Error { case alreadyRecording }
}
