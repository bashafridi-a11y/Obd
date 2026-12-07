import Foundation

/// One raw bus frame from a monitor (ATMA) line. Not ISO-TP reassembled: the sniffer
/// shows frames exactly as they cross the bus.
public struct SnifferFrame: Sendable, Equatable {
    /// CAN id ("7E8", "18DAF110") or K-Line header "target→source" ("F1←13" shown as "13>F1").
    public var id: String
    public var data: [UInt8]
    public var checksumValid: Bool?

    /// Parses a monitor line. Needs headers on (ATH1); with spaces off (ATS0) the CAN id
    /// length comes from the bus kind.
    public static func parse(_ line: String, bus: BusKind) -> SnifferFrame? {
        let u = line.uppercased().trimmingCharacters(in: .whitespaces)
        guard !u.isEmpty, ELMReply.isDataLine(u), !u.contains(":") else { return nil }
        let parts = u.split(separator: " ")
        let compact = u.filter { $0 != " " }

        let canIDLength: Int?
        switch bus {
        case .can11: canIDLength = 3
        case .can29: canIDLength = 8
        case .unknown:
            if parts.count > 1, parts[0].count == 3 || parts[0].count == 8 { canIDLength = parts[0].count }
            else { canIDLength = nil }
        case .kLine, .j1850: canIDLength = nil
        }

        if let n = canIDLength {
            guard compact.count > n, (compact.count - n) % 2 == 0,
                  let data = Hex.bytes(String(compact.dropFirst(n))) else { return nil }
            return SnifferFrame(id: String(compact.prefix(n)), data: data, checksumValid: nil)
        }

        // K-Line / J1850: fmt/priority, target, source, data..., checksum
        guard let bytes = Hex.bytes(compact), bytes.count >= 4 else { return nil }
        let body = Array(bytes[3..<(bytes.count - 1)])
        let sum = bytes.dropLast().reduce(UInt8(0)) { $0 &+ $1 }
        let id = String(format: "%02X>%02X", bytes[2], bytes[1])
        return SnifferFrame(id: id, data: body, checksumValid: bus == .j1850 ? nil : sum == bytes.last)
    }
}

/// Per-id row: the latest bytes, which bytes changed, and how often the frame repeats.
public struct SnifferRow: Sendable, Equatable, Identifiable {
    public let id: String
    public private(set) var data: [UInt8]
    /// Bytes that differ from the previous frame with this id.
    public private(set) var changed: [Bool]
    /// How many times each byte position has changed since the row appeared; high counts
    /// point at live sensor values, zero at constants.
    public private(set) var changeCounts: [Int]
    public private(set) var count: Int
    public private(set) var firstSeen: Date
    public private(set) var lastSeen: Date
    /// Smoothed repetition rate.
    public private(set) var rateHz: Double
    public private(set) var badChecksums: Int

    init(_ f: SnifferFrame, at t: Date) {
        id = f.id; data = f.data
        changed = Array(repeating: false, count: f.data.count)
        changeCounts = Array(repeating: 0, count: f.data.count)
        count = 1; firstSeen = t; lastSeen = t; rateHz = 0
        badChecksums = f.checksumValid == false ? 1 : 0
    }

    mutating func update(_ f: SnifferFrame, at t: Date) {
        let n = Swift.max(data.count, f.data.count)
        var ch = Array(repeating: false, count: f.data.count)
        if changeCounts.count < n { changeCounts += Array(repeating: 0, count: n - changeCounts.count) }
        for i in 0..<f.data.count where i >= data.count || data[i] != f.data[i] {
            ch[i] = true
            changeCounts[i] += 1
        }
        let dt = t.timeIntervalSince(lastSeen)
        if dt > 0 {
            let inst = 1 / dt
            rateHz = rateHz == 0 ? inst : rateHz + 0.2 * (inst - rateHz)
        }
        data = f.data; changed = ch; count += 1; lastSeen = t
        if f.checksumValid == false { badChecksums += 1 }
    }

    /// Byte positions that changed at least once, i.e. candidate signals.
    public var activeBytes: [Int] { changeCounts.indices.filter { changeCounts[$0] > 0 } }
}

/// Aggregates monitor lines into one row per frame id (classic "CAN sniffer" view).
public struct SnifferState: Sendable, Equatable {
    public var bus: BusKind
    public private(set) var rows: [String: SnifferRow] = [:]
    public private(set) var totalFrames = 0
    public private(set) var unparsedLines = 0
    public private(set) var bufferOverflows = 0
    /// Ids hidden by the user (e.g. chatty frames).
    public var muted: Set<String> = []
    /// Optional id filter (prefix match, case-insensitive).
    public var filter = ""

    public init(bus: BusKind) { self.bus = bus }

    public mutating func ingest(_ line: String, at t: Date = Date()) {
        let u = line.uppercased()
        if u.contains("BUFFER FULL") { bufferOverflows += 1; return }
        if u == "STOPPED" || u == "OK" || u.isEmpty || u.hasPrefix("SEARCHING") { return }
        guard let f = SnifferFrame.parse(line, bus: bus) else { unparsedLines += 1; return }
        totalFrames += 1
        if var r = rows[f.id] { r.update(f, at: t); rows[f.id] = r } else { rows[f.id] = SnifferRow(f, at: t) }
    }

    /// Visible rows sorted by id.
    public var visibleRows: [SnifferRow] {
        let f = filter.uppercased().trimmingCharacters(in: .whitespaces)
        return rows.values
            .filter { !muted.contains($0.id) && (f.isEmpty || $0.id.hasPrefix(f)) }
            .sorted { $0.id < $1.id }
    }

    public mutating func clear() {
        rows.removeAll(); totalFrames = 0; unparsedLines = 0; bufferOverflows = 0
    }

    /// Analyzer-compatible export (`tools/obd_log_analyzer.py analyze`).
    public static func logLine(_ line: String, at t: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: t) + " RX " + line
    }
}
