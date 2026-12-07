import Foundation

/// Timestamped TX/RX journal.
///
/// Text export format (one entry per line, consumed by tools/obd_log_analyzer.py):
///
///     2026-12-07T10:15:02.123Z TX 21 01
///     2026-12-07T10:15:02.301Z RX 83 F1 13 61 01 0A 8C 5A ... 4E
///     2026-12-07T10:15:03.000Z REF engine_rpm=850
///     2026-12-07T10:15:03.000Z NOTE engine idling, A/C off
///     2026-12-07T10:15:03.000Z EV session state ready
///
/// `REF` lines carry ground-truth values (read from the dash, a scan tool, a
/// multimeter) and let the analyzer fit scale/offset formulas.
public struct TrafficEntry: Sendable, Hashable, Identifiable {
    public enum Direction: String, Sendable { case tx = "TX", rx = "RX", event = "EV", note = "NOTE", ref = "REF" }
    public let id: UInt64
    public let timestamp: Date
    public let direction: Direction
    public let text: String
}

public actor TrafficLog {
    public let capacity: Int
    private var entries: [TrafficEntry] = []
    private var nextID: UInt64 = 0
    private var subscribers: [UUID: AsyncStream<TrafficEntry>.Continuation] = [:]

    public init(capacity: Int = 50_000) { self.capacity = capacity }

    public func record(_ direction: TrafficEntry.Direction, _ text: String, at date: Date = Date()) {
        let e = TrafficEntry(id: nextID, timestamp: date, direction: direction, text: text)
        nextID &+= 1
        entries.append(e)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        for c in subscribers.values { c.yield(e) }
    }

    public func snapshot() -> [TrafficEntry] { entries }

    public func clear() { entries.removeAll() }

    /// Live feed for the Raw Terminal view.
    public func subscribe() -> AsyncStream<TrafficEntry> {
        let id = UUID()
        var continuation: AsyncStream<TrafficEntry>.Continuation!
        let stream = AsyncStream(bufferingPolicy: .bufferingNewest(1000)) { continuation = $0 }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        subscribers[id] = continuation
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    public func exportText() -> String {
        entries.map(Self.format).joined(separator: "\n") + "\n"
    }

    public static func format(_ e: TrafficEntry) -> String {
        "\(timestampFormatter.string(from: e.timestamp)) \(e.direction.rawValue) \(e.text)"
    }

    // ISO8601DateFormatter is documented as thread-safe.
    static let timestampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
