import Foundation

// MARK: - Fuel flow

public enum FuelType: String, Codable, Sendable, CaseIterable {
    case gasoline, diesel, e85, lpg

    /// Stoichiometric air/fuel ratio (mass).
    public var stoichiometricAFR: Double {
        switch self { case .gasoline: return 14.7; case .diesel: return 14.5; case .e85: return 9.8; case .lpg: return 15.5 }
    }
    /// Density in g/L at ~15 °C.
    public var density: Double {
        switch self { case .gasoline: return 745; case .diesel: return 832; case .e85: return 785; case .lpg: return 540 }
    }
}

/// How instantaneous fuel flow is obtained, best source first.
public enum FuelFlowSource: Sendable, Equatable {
    /// Mode 01 PID 5E engine fuel rate, L/h (most accurate, newer vehicles).
    case fuelRatePID(litresPerHour: Double)
    /// Diesel injection quantity per stroke per cylinder (e.g. Toyota Mode 21 injection volume).
    case injectionVolume(mm3PerStroke: Double, rpm: Double, cylinders: Int)
    /// MAF-based. Valid for spark ignition near stoichiometry; pass commanded λ (PID 44) if known.
    /// Never use for diesel without λ: diesels run lean and MAF would overstate fuel 2-4×.
    case massAirFlow(gramsPerSecond: Double, fuel: FuelType, lambda: Double?)
}

public enum FuelEconomy {
    /// Instantaneous fuel flow in L/h, or nil when the source cannot give a valid figure.
    public static func litresPerHour(_ source: FuelFlowSource) -> Double? {
        switch source {
        case .fuelRatePID(let lph):
            return max(0, lph)
        case .injectionVolume(let q, let rpm, let cyl):
            // 4-stroke: each cylinder injects once every two revolutions.
            let mm3PerMinute = q * Double(cyl) * rpm / 2
            return max(0, mm3PerMinute * 60 / 1_000_000)
        case .massAirFlow(let maf, let fuel, let lambda):
            if fuel == .diesel && lambda == nil { return nil }
            let afr = fuel.stoichiometricAFR * (lambda ?? 1)
            return max(0, maf / afr / fuel.density * 3600)
        }
    }

    /// L/100 km; nil below walking pace (idle consumption is reported in L/h instead).
    public static func litresPer100km(litresPerHour lph: Double, speedKmh: Double) -> Double? {
        guard speedKmh > 3 else { return nil }
        return lph / speedKmh * 100
    }

    public static func mpgUS(fromLitresPer100km l: Double) -> Double { l > 0 ? 235.214583 / l : 0 }
    public static func mpgUK(fromLitresPer100km l: Double) -> Double { l > 0 ? 282.480936 / l : 0 }
    public static func kmPerLitre(fromLitresPer100km l: Double) -> Double { l > 0 ? 100 / l : 0 }
}

// MARK: - Trip computer

/// Integrates speed and fuel flow over time (trapezoidal rule). Feed it on every poll.
public struct TripComputer: Sendable, Equatable {
    public private(set) var distanceKm: Double = 0
    public private(set) var fuelLitres: Double = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var idleDuration: TimeInterval = 0
    public private(set) var maxSpeedKmh: Double = 0
    public var fuelPricePerLitre: Double?
    /// Updates further apart than this are treated as a gap (adapter dropped, app suspended)
    /// and not integrated, rather than extrapolating across them.
    public var maxGap: TimeInterval = 10

    private var last: (time: Date, speed: Double, lph: Double)?

    public init(fuelPricePerLitre: Double? = nil) { self.fuelPricePerLitre = fuelPricePerLitre }

    public mutating func update(speedKmh: Double, litresPerHour: Double?, at time: Date = Date()) {
        let lph = litresPerHour ?? last?.lph ?? 0
        if let l = last {
            let dt = time.timeIntervalSince(l.time)
            // Ignore gaps (adapter dropped, app suspended) instead of extrapolating across them.
            if dt > 0, dt <= maxGap {
                distanceKm += (l.speed + speedKmh) / 2 * dt / 3600
                fuelLitres += (l.lph + lph) / 2 * dt / 3600
                duration += dt
                if speedKmh < 1 && l.speed < 1 { idleDuration += dt }
            }
        }
        maxSpeedKmh = max(maxSpeedKmh, speedKmh)
        last = (time, speedKmh, lph)
    }

    public mutating func reset() {
        let gap = maxGap
        self = TripComputer(fuelPricePerLitre: fuelPricePerLitre)
        maxGap = gap
    }

    public var averageSpeedKmh: Double { duration > 0 ? distanceKm / (duration / 3600) : 0 }
    public var averageLitresPer100km: Double? { distanceKm > 0.1 ? fuelLitres / distanceKm * 100 : nil }
    public var cost: Double? { fuelPricePerLitre.map { $0 * fuelLitres } }

    public static func == (a: TripComputer, b: TripComputer) -> Bool {
        a.distanceKm == b.distanceKm && a.fuelLitres == b.fuelLitres && a.duration == b.duration
    }
}

// MARK: - Data logger

/// Records signal samples and exports a wide CSV (one column per signal, forward-filled),
/// the format spreadsheet and plotting tools expect.
public actor DataLogger {
    public let rowInterval: Duration
    private var columns: [String] = []
    private var columnIndex: [String: Int] = [:]
    private var current: [Double?] = []
    private var rows: [(Date, [Double?])] = []
    private var lastRowAt: Date?
    private var task: Task<Void, Never>?

    public init(rowInterval: Duration = .milliseconds(250)) { self.rowInterval = rowInterval }

    /// Subscribes to a session's sample stream until `stop()`.
    public func start(_ session: ELM327SessionManager) async {
        task?.cancel()
        let stream = await session.samples()
        task = Task { [weak self] in
            for await s in stream { await self?.record(s) }
        }
    }

    public func stop() { task?.cancel(); task = nil }

    public func record(_ s: SignalSample) {
        if columnIndex[s.signalID] == nil {
            columnIndex[s.signalID] = columns.count
            columns.append(s.unit.map { "\(s.signalID) [\($0)]" } ?? s.signalID)
            current.append(nil)
            rows = rows.map { ($0.0, $0.1 + [nil]) }
        }
        current[columnIndex[s.signalID]!] = s.value
        let interval = Double(rowInterval.components.seconds) + Double(rowInterval.components.attoseconds) / 1e18
        if lastRowAt == nil || s.timestamp.timeIntervalSince(lastRowAt!) >= interval {
            rows.append((s.timestamp, current))
            lastRowAt = s.timestamp
        }
    }

    public var rowCount: Int { rows.count }

    public func csv() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out = "time," + columns.map(Self.escape).joined(separator: ",") + "\n"
        for (t, vals) in rows {
            out += f.string(from: t) + "," + vals.map { $0.map { String($0) } ?? "" }.joined(separator: ",") + "\n"
        }
        return out
    }

    public func write(to url: URL) throws {
        try csv().write(to: url, atomically: true, encoding: .utf8)
    }

    static func escape(_ s: String) -> String {
        s.contains(",") || s.contains("\"") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }
}
