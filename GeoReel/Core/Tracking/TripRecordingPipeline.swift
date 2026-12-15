import Foundation

/// What the recorder screen shows.
public struct TrackingSnapshot: Equatable, Sendable {
    public var statistics: RouteStatistics
    /// Smoothed position.
    public var coordinate: GeoCoordinate?
    public var currentSpeed: Double
    public var isMoving: Bool
    public var acceptedFixCount: Int
    public var rejectedFixCounts: [FixFilter.Rejection: Int]

    public static let empty = TrackingSnapshot(statistics: .empty, coordinate: nil, currentSpeed: 0, isMoving: false,
                                               acceptedFixCount: 0, rejectedFixCounts: [:])

    public var rejectedFixCount: Int { rejectedFixCounts.values.reduce(0, +) }
}

/// Filter → Kalman → live statistics → batches to persist. Pure and synchronous, so the whole
/// recording path is tested on Linux; `LocationTrackingService` only feeds it and saves batches.
///
/// Raw accepted fixes are what gets persisted; the Kalman estimate is only for display and stats.
public struct TripRecordingPipeline: Sendable {
    public struct Output: Sendable {
        public var decision: FixFilter.Decision
        /// Accepted fixes to save now, oldest first; nil when the batch isn't due.
        public var batch: [RouteSample]?
    }

    public let mode: TripMode
    public var maximumBatchCount = 50
    public var maximumBatchInterval: TimeInterval = 30

    public private(set) var filter: FixFilter
    public private(set) var statistics = LiveTripStatistics()
    public private(set) var lastEstimate: KalmanFilter2D.Estimate?
    private var kalman: KalmanFilter2D?
    private var pending: [RouteSample] = []
    private var acceptedCount = 0
    private var rejections: [FixFilter.Rejection: Int] = [:]

    public init(mode: TripMode) {
        self.mode = mode
        filter = FixFilter(mode: mode)
        statistics.minimumDistanceStep = mode.distanceStepMeters
    }

    public mutating func process(_ fix: ReceivedFix) -> Output {
        let decision = filter.evaluate(fix)
        switch decision {
        case .rejected(let reason):
            rejections[reason, default: 0] += 1
            return Output(decision: decision, batch: nil)
        case .accepted, .acceptedReanchored:
            let restart = decision == .acceptedReanchored || kalman == nil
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

    /// Everything accepted but not yet handed out; call when recording stops.
    public mutating func flush() -> [RouteSample] {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    public var snapshot: TrackingSnapshot {
        TrackingSnapshot(statistics: statistics.statistics, coordinate: lastEstimate?.coordinate,
                         currentSpeed: statistics.currentSpeed, isMoving: statistics.isMoving,
                         acceptedFixCount: acceptedCount, rejectedFixCounts: rejections)
    }
}
