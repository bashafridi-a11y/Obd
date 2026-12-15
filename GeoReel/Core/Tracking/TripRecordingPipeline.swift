import Foundation

/// What the recorder screen shows.
public struct TrackingSnapshot: Equatable, Sendable {
    public var statistics: RouteStatistics
    /// Smoothed position.
    public var coordinate: GeoCoordinate?
    public var currentSpeed: Double
    public var isMoving: Bool
    public var isPaused: Bool
    public var acceptedFixCount: Int
    public var rejectedFixCounts: [FixFilter.Rejection: Int]

    public static let empty = TrackingSnapshot(statistics: .empty, coordinate: nil, currentSpeed: 0, isMoving: false,
                                               isPaused: false, acceptedFixCount: 0, rejectedFixCounts: [:])

    public var rejectedFixCount: Int { rejectedFixCounts.values.reduce(0, +) }
}

/// Filter → Kalman → live statistics → batches to persist. Pure and synchronous, so the whole
/// recording path is tested on Linux; `LocationTrackingService` only feeds it and saves batches.
///
/// Raw accepted fixes are what gets persisted; the Kalman estimate is only for display and stats.
public struct TripRecordingPipeline: Sendable {
    public struct Output: Sendable {
        /// nil when the fix was ignored because recording is paused.
        public var decision: FixFilter.Decision?
        /// Accepted fixes to save now, oldest first; nil when the batch isn't due.
        public var batch: [RouteSample]?
    }

    public let mode: TripMode
    public var maximumBatchCount = 50
    public var maximumBatchInterval: TimeInterval = 30
    /// Normalized innovation above which a fix is `offTrack`.
    public var innovationGate = 4.0
    /// After this many consecutive off-track fixes the track itself must have changed (a missed
    /// turn, a ferry): accept and restart smoothing.
    public var reanchorAfterOffTrack = 5

    public private(set) var filter: FixFilter
    public private(set) var statistics = LiveTripStatistics()
    public private(set) var lastEstimate: KalmanFilter2D.Estimate?
    private var kalman: KalmanFilter2D?
    private var pending: [RouteSample] = []
    private var acceptedCount = 0
    private var rejections: [FixFilter.Rejection: Int] = [:]
    public private(set) var isPaused = false
    /// Completed pauses, in order. A pause still open when recording stops is dropped: the trip
    /// simply ends at its last fix.
    public private(set) var pauses: [DateInterval] = []
    private var pauseStart: Date?
    private var resumedSinceLastFix = false
    private var consecutiveOffTrack = 0

    public init(mode: TripMode) {
        self.mode = mode
        filter = FixFilter(mode: mode)
        statistics.minimumDistanceStep = mode.distanceStepMeters
    }

    public mutating func process(_ fix: ReceivedFix) -> Output {
        if isPaused { return Output(decision: nil, batch: nil) }
        var forceRestart = false
        let sample = fix.sample
        if !resumedSinceLastFix, sample.horizontalAccuracy >= 0, sample.horizontalAccuracy <= filter.maximumAccuracy,
           sample.timestamp > (filter.lastAccepted?.timestamp ?? .distantPast),
           let surprise = kalman?.normalizedInnovation(for: sample), surprise > innovationGate {
            consecutiveOffTrack += 1
            if consecutiveOffTrack < reanchorAfterOffTrack {
                rejections[.offTrack, default: 0] += 1
                return Output(decision: .rejected(.offTrack), batch: nil)
            }
            forceRestart = true
        }
        consecutiveOffTrack = 0
        var decision = filter.evaluate(fix)
        if forceRestart, decision == .accepted { decision = .acceptedReanchored }
        switch decision {
        case .rejected(let reason):
            rejections[reason, default: 0] += 1
            return Output(decision: decision, batch: nil)
        case .accepted, .acceptedReanchored:
            // After a re-anchor or a pause the gap counts as no distance, moving time or climb.
            let restart = decision == .acceptedReanchored || kalman == nil || resumedSinceLastFix
            resumedSinceLastFix = false
            if restart {
                kalman = KalmanFilter2D(origin: fix.sample.coordinate, accelerationNoise: mode.accelerationNoise)
            }
            let estimate = kalman!.update(with: fix.sample)
            lastEstimate = estimate
            statistics.add(raw: fix.sample, estimate: estimate, restart: restart)
            acceptedCount += 1
            // Close the batch first if this fix would stretch it past the interval (the fix that
            // would have landed exactly on the boundary may have been rejected).
            var batch: [RouteSample]?
            if let first = pending.first, fix.sample.timestamp.timeIntervalSince(first.timestamp) > maximumBatchInterval {
                batch = flush()
            }
            pending.append(fix.sample)
            if batch == nil, pending.count >= maximumBatchCount
                || fix.sample.timestamp.timeIntervalSince(pending[0].timestamp) >= maximumBatchInterval {
                batch = flush()
            }
            return Output(decision: decision, batch: batch)
        }
    }

    /// Stops taking fixes. Returns the pending batch so it can be saved before the user walks away.
    public mutating func pause(at date: Date) -> [RouteSample] {
        guard !isPaused else { return [] }
        isPaused = true
        pauseStart = date
        return flush()
    }

    public mutating func resume(at date: Date) {
        guard isPaused, let start = pauseStart else { return }
        isPaused = false
        pauseStart = nil
        pauses.append(DateInterval(start: start, end: max(start, date)))
        resumedSinceLastFix = true
    }

    /// Everything accepted but not yet handed out; call when recording stops.
    public mutating func flush() -> [RouteSample] {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    public var snapshot: TrackingSnapshot {
        TrackingSnapshot(statistics: statistics.statistics, coordinate: lastEstimate?.coordinate,
                         currentSpeed: statistics.currentSpeed, isMoving: statistics.isMoving && !isPaused,
                         isPaused: isPaused, acceptedFixCount: acceptedCount, rejectedFixCounts: rejections)
    }
}
