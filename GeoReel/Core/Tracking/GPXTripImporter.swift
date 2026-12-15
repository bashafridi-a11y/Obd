import Foundation

/// A trip built from a GPX file, ready to save.
public struct ImportedTrip: Sendable {
    public var name: String?
    public var mode: TripMode
    /// Fixes that passed the same filter as live recording, time-ordered.
    public var samples: [RouteSample]
    public var statistics: RouteStatistics
    /// Gaps between GPX track segments.
    public var pauses: [DateInterval]
    public var waypoints: [Waypoint]
    public var rejectedFixCount: Int

    public var startDate: Date { samples.first?.timestamp ?? .distantPast }
    public var endDate: Date { samples.last?.timestamp ?? .distantPast }
}

public enum GPXImportError: Error, Equatable {
    /// Fewer than two usable time-stamped fixes.
    case tooFewPoints
}

/// Turns a GPX track (from any recorder) into a GeoReel trip by replaying it through
/// `TripRecordingPipeline`, so imported and recorded trips get identical filtering and statistics.
public enum GPXTripImporter {
    /// Guess from the moving pace: ≥ 8 m/s (29 km/h) driving, ≥ 3 m/s (11 km/h) cycling, else walking.
    public static func suggestedMode(for samples: [RouteSample]) -> TripMode {
        let pace = RouteStatistics(samples: samples).movingAverageSpeed
        return pace >= 8 ? .driving : pace >= 3 ? .cycling : .walking
    }

    public static func importTrack(_ track: GPXTrack, mode: TripMode? = nil) throws -> ImportedTrip {
        let mode = mode ?? suggestedMode(for: track.samples)
        var pipeline = TripRecordingPipeline(mode: mode)
        var kept: [RouteSample] = []
        let segmentStarts = Set(track.segmentStartIndices)
        for (index, sample) in track.samples.enumerated() {
            if index > 0, segmentStarts.contains(index) {
                kept += pipeline.pause(at: track.samples[index - 1].timestamp)
                pipeline.resume(at: sample.timestamp)
            }
            // Historical fixes: "received" when measured, so none count as stale.
            if let batch = pipeline.process(ReceivedFix(sample: sample, receivedAt: sample.timestamp)).batch {
                kept += batch
            }
        }
        kept += pipeline.flush()
        guard kept.count >= 2 else { throw GPXImportError.tooFewPoints }
        return ImportedTrip(name: track.name, mode: mode, samples: kept, statistics: pipeline.statistics.statistics,
                            pauses: pipeline.pauses, waypoints: track.waypoints,
                            rejectedFixCount: pipeline.snapshot.rejectedFixCount)
    }
}
