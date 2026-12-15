import Foundation

/// Decides which raw fixes become part of the route.
public struct FixFilter: Sendable {
    public enum Rejection: String, Equatable, Sendable, CaseIterable {
        /// `horizontalAccuracy < 0`: CoreLocation marks the fix invalid.
        case invalid
        /// Worse than `maximumAccuracy`.
        case inaccurate
        /// Received more than `maximumAge` after it was measured (a cached fix).
        case stale
        /// Not newer than the last accepted fix.
        case outOfOrder
        /// Reaching it from the last accepted fix needs more than `maximumSpeed`.
        case implausibleJump
        /// Within the mode's minimum distance of the last accepted fix.
        case tooClose
        /// Too far from where the smoothed track predicts (see `TripRecordingPipeline.innovationGate`);
        /// catches outliers that report a good accuracy, or none (imported GPX).
        case offTrack
    }

    public enum Decision: Equatable, Sendable {
        case accepted
        /// Accepted after `reanchorAfterJumps` consecutive implausible jumps: the earlier anchor was
        /// the outlier (a bad first fix, or a long tunnel). Smoothing must restart here.
        case acceptedReanchored
        case rejected(Rejection)

        public var isAccepted: Bool {
            switch self {
            case .accepted, .acceptedReanchored: true
            case .rejected: false
            }
        }
    }

    public var maximumAccuracy: Double = 25
    public var maximumAge: TimeInterval = 10
    /// m/s; 85 m/s ≈ 306 km/h.
    public var maximumSpeed: Double = 85
    public var minimumDistance: Double
    public var reanchorAfterJumps = 5

    public private(set) var lastAccepted: RouteSample?
    private var consecutiveJumps = 0

    public init(mode: TripMode) {
        minimumDistance = mode.minimumDistanceMeters
    }

    public mutating func evaluate(_ fix: ReceivedFix) -> Decision {
        let sample = fix.sample
        if sample.horizontalAccuracy < 0 || !sample.coordinate.isValid { return .rejected(.invalid) }
        if sample.horizontalAccuracy > maximumAccuracy { return .rejected(.inaccurate) }
        if fix.receivedAt.timeIntervalSince(sample.timestamp) > maximumAge { return .rejected(.stale) }

        guard let last = lastAccepted else {
            lastAccepted = sample
            return .accepted
        }
        let dt = sample.timestamp.timeIntervalSince(last.timestamp)
        if dt <= 0 { return .rejected(.outOfOrder) }

        let distance = GeoMath.distance(from: last.coordinate, to: sample.coordinate)
        // Allow for both fixes' uncertainty before calling a jump implausible.
        let slack = last.horizontalAccuracy + sample.horizontalAccuracy
        if max(0, distance - slack) / dt > maximumSpeed {
            consecutiveJumps += 1
            guard consecutiveJumps >= reanchorAfterJumps else { return .rejected(.implausibleJump) }
            consecutiveJumps = 0
            lastAccepted = sample
            return .acceptedReanchored
        }
        consecutiveJumps = 0
        if distance < minimumDistance { return .rejected(.tooClose) }
        lastAccepted = sample
        return .accepted
    }
}
