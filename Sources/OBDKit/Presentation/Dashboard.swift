import Foundation

// MARK: - Gauge description

/// Static description of one dashboard gauge, built from a profile signal.
public struct GaugeSpec: Sendable, Hashable, Identifiable, Codable {
    public enum Style: String, Codable, Sendable, CaseIterable {
        case dial, bar, digital, graph
    }

    public var id: String            // signal id
    public var name: String
    public var unit: String?
    public var range: ClosedRange<Double>
    public var decimals: Int
    public var verified: Bool
    public var style: Style
    public var warnAbove: Double?
    public var warnBelow: Double?

    public init(id: String, name: String, unit: String?, range: ClosedRange<Double>, decimals: Int,
                verified: Bool, style: Style = .dial, warnAbove: Double? = nil, warnBelow: Double? = nil) {
        self.id = id; self.name = name; self.unit = unit; self.range = range; self.decimals = decimals
        self.verified = verified; self.style = style; self.warnAbove = warnAbove; self.warnBelow = warnBelow
    }

    public init(signal s: VehicleProfile.Signal, style: Style? = nil) {
        let fallback = Self.defaultRange(unit: s.unit, id: s.id)
        let lo = s.min ?? fallback.lowerBound
        var hi = s.max ?? fallback.upperBound
        if hi <= lo { hi = lo + 1 }
        let warn = Self.defaultWarnings(id: s.id, unit: s.unit)
        self.init(id: s.id, name: s.name, unit: s.unit, range: lo...hi, decimals: s.decimals ?? 0,
                  verified: s.verified ?? false, style: style ?? Self.defaultStyle(unit: s.unit),
                  warnAbove: warn.above, warnBelow: warn.below)
    }

    /// Fraction 0...1 of the range, clamped.
    public func fraction(_ value: Double) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0, value.isFinite else { return 0 }
        return Swift.min(1, Swift.max(0, (value - range.lowerBound) / span))
    }

    public func isWarning(_ value: Double) -> Bool {
        if let a = warnAbove, value > a { return true }
        if let b = warnBelow, value < b { return true }
        return false
    }

    static func defaultRange(unit: String?, id: String) -> ClosedRange<Double> {
        switch unit {
        case "rpm": return 0...(id.contains("diesel") ? 5000 : 8000)
        case "km/h": return 0...200
        case "°C": return -40...150
        case "%": return 0...100
        case "V": return 8...16
        case "kPa": return 0...255
        case "g/s": return 0...300
        case "kW": return -100...300
        case "A": return -400...400
        case "L/h": return 0...30
        case "°": return -64...64
        default: return 0...100
        }
    }

    static func defaultStyle(unit: String?) -> Style {
        switch unit {
        case "rpm", "km/h", "kPa", "kW": return .dial
        case "%", "°C": return .bar
        default: return .digital
        }
    }

    /// Sensible alarm defaults for well-known signals; the user can edit them.
    static func defaultWarnings(id: String, unit: String?) -> (above: Double?, below: Double?) {
        switch id {
        case "coolant_temp": return (105, nil)
        case "battery_voltage", "module_voltage": return (15.0, 11.8)
        case "intake_air_temp", "iat": return (70, nil)
        case "batt_temp_max": return (50, nil)
        case "cell_delta_mv": return (100, nil)
        default: return (nil, nil)
        }
    }
}

/// Builds the gauge catalogue for a profile: every request signal plus derived signals.
public enum GaugeCatalog {
    public static func specs(for profile: VehicleProfile) -> [GaugeSpec] {
        var seen = Set<String>()
        var out: [GaugeSpec] = []
        let signals = profile.requests.flatMap { $0.signals ?? [] } + (profile.derived ?? [])
        for s in signals where seen.insert(s.id).inserted {
            out.append(GaugeSpec(signal: s))
        }
        return out
    }

    /// Default first page: up to `count` signals, preferring the classic dashboard set.
    public static func defaultLayout(for profile: VehicleProfile, count: Int = 6) -> DashboardLayout {
        let preferred = ["engine_rpm", "vehicle_speed", "coolant_temp", "boost", "boost_map", "map", "engine_load",
                         "injection_volume", "accel_pedal", "throttle_pos", "battery_voltage", "module_voltage",
                         "soc_bms", "hv_power", "hv_voltage", "cell_delta_mv", "batt_temp_max", "fuel_rate"]
        let all = specs(for: profile)
        let ids = Set(all.map(\.id))
        var chosen = preferred.filter(ids.contains)
        for s in all where chosen.count < count && !chosen.contains(s.id) { chosen.append(s.id) }
        return DashboardLayout(profileID: profile.id, pages: [Array(chosen.prefix(count))])
    }
}

/// User-arranged gauge pages, persisted per profile.
public struct DashboardLayout: Codable, Sendable, Equatable {
    /// CarPlay shows at most this many gauges: a glanceable list, not a full dashboard.
    public static let carPlayLimit = 8

    public var profileID: String
    public var pages: [[String]]
    public var styleOverrides: [String: GaugeSpec.Style] = [:]
    /// Gauges chosen for CarPlay, in order. Empty means "follow the first dashboard page".
    public var carPlay: [String] = []

    public init(profileID: String, pages: [[String]], styleOverrides: [String: GaugeSpec.Style] = [:],
                carPlay: [String] = []) {
        self.profileID = profileID; self.pages = pages; self.styleOverrides = styleOverrides
        self.carPlay = carPlay
    }

    // Keys added later are optional, so layouts saved by older builds still load.
    enum CodingKeys: String, CodingKey { case profileID, pages, styleOverrides, carPlay }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profileID = try c.decode(String.self, forKey: .profileID)
        pages = try c.decode([[String]].self, forKey: .pages)
        styleOverrides = try c.decodeIfPresent([String: GaugeSpec.Style].self, forKey: .styleOverrides) ?? [:]
        carPlay = try c.decodeIfPresent([String].self, forKey: .carPlay) ?? []
    }

    /// What CarPlay shows: the custom choice, or else the first page.
    public var carPlaySignalIDs: [String] {
        Array((carPlay.isEmpty ? (pages.first ?? []) : carPlay).prefix(Self.carPlayLimit))
    }

    /// Every signal shown on any page or on CarPlay, in display order (drives what gets polled).
    public var allSignalIDs: [String] {
        var seen = Set<String>()
        return (pages.flatMap { $0 } + carPlay).filter { seen.insert($0).inserted }
    }

    /// Adds or removes a CarPlay gauge. Starting from "follow page 1", the first edit copies
    /// that page so the user edits what they already see. Returns false when the list is full.
    @discardableResult
    public mutating func toggleCarPlay(_ id: String) -> Bool {
        if carPlay.isEmpty { carPlay = carPlaySignalIDs }
        if let i = carPlay.firstIndex(of: id) {
            carPlay.remove(at: i)
            return true
        }
        guard carPlay.count < Self.carPlayLimit else { return false }
        carPlay.append(id)
        return true
    }

    public mutating func moveCarPlay(from: IndexSet, to: Int) {
        if carPlay.isEmpty { carPlay = carPlaySignalIDs }
        let moving = from.sorted().map { carPlay[$0] }
        for i in from.sorted(by: >) { carPlay.remove(at: i) }
        let dest = to - from.filter { $0 < to }.count
        carPlay.insert(contentsOf: moving, at: Swift.max(0, Swift.min(dest, carPlay.count)))
    }

    /// Drops ids the profile no longer defines (signals get renamed between profile versions).
    public func pruned(keeping valid: Set<String>) -> DashboardLayout {
        var l = self
        l.pages = pages.map { $0.filter(valid.contains) }
        l.carPlay = carPlay.filter(valid.contains)
        l.styleOverrides = styleOverrides.filter { valid.contains($0.key) }
        return l
    }

    public mutating func toggle(_ id: String, page: Int = 0) {
        while pages.count <= page { pages.append([]) }
        if let i = pages[page].firstIndex(of: id) { pages[page].remove(at: i) } else { pages[page].append(id) }
    }

    public mutating func move(page: Int, from: IndexSet, to: Int) {
        guard pages.indices.contains(page) else { return }
        var items = pages[page]
        let moving = from.sorted().map { items[$0] }
        for i in from.sorted(by: >) { items.remove(at: i) }
        let dest = to - from.filter { $0 < to }.count
        items.insert(contentsOf: moving, at: Swift.max(0, Swift.min(dest, items.count)))
        pages[page] = items
    }
}

// MARK: - Live readings

/// Running statistics for one signal, fed from the session's sample stream.
public struct GaugeReading: Sendable, Equatable {
    public private(set) var value: Double
    public private(set) var smoothed: Double
    public private(set) var minSeen: Double
    public private(set) var maxSeen: Double
    public private(set) var updatedAt: Date
    public private(set) var count: Int
    /// Most recent values, oldest first, for sparklines and the graph style.
    public private(set) var history: [Double]

    public init(first value: Double, at date: Date) {
        self.value = value; smoothed = value; minSeen = value; maxSeen = value
        updatedAt = date; count = 1; history = [value]
    }

    /// - Parameters:
    ///   - alpha: exponential smoothing factor for needle movement (1 = none).
    ///   - historyLength: number of points kept for the sparkline.
    public mutating func add(_ v: Double, at date: Date, alpha: Double, historyLength: Int) {
        guard v.isFinite else { return }
        value = v
        smoothed = alpha >= 1 ? v : smoothed + alpha * (v - smoothed)
        minSeen = Swift.min(minSeen, v)
        maxSeen = Swift.max(maxSeen, v)
        updatedAt = date
        count += 1
        history.append(v)
        if history.count > historyLength { history.removeFirst(history.count - historyLength) }
    }

    public mutating func resetStatistics() {
        minSeen = value; maxSeen = value; history = [value]
    }
}

/// Pure dashboard state: readings per signal, staleness and alarm transitions.
/// The SwiftUI store wraps this; it is a value type so it is trivially testable.
public struct DashboardState: Sendable, Equatable {
    public var smoothing: Double = 0.35
    public var historyLength: Int = 120
    /// A reading older than this is shown greyed out (ECU stopped answering, request dropped).
    public var staleAfter: TimeInterval = 5

    public private(set) var readings: [String: GaugeReading] = [:]
    /// Signals currently in warning, for alarm banners / haptics.
    public private(set) var activeWarnings: Set<String> = []

    public init() {}

    public enum Event: Sendable, Equatable {
        case warningRaised(String, Double)
        case warningCleared(String)
    }

    /// Ingests one sample and returns warning transitions (raised/cleared) for it.
    @discardableResult
    public mutating func ingest(_ s: SignalSample, spec: GaugeSpec?) -> [Event] {
        if var r = readings[s.signalID] {
            r.add(s.value, at: s.timestamp, alpha: smoothing, historyLength: historyLength)
            readings[s.signalID] = r
        } else if s.value.isFinite {
            readings[s.signalID] = GaugeReading(first: s.value, at: s.timestamp)
        }
        guard let spec else { return [] }
        let warn = spec.isWarning(s.value)
        if warn, activeWarnings.insert(s.signalID).inserted { return [.warningRaised(s.signalID, s.value)] }
        if !warn, activeWarnings.remove(s.signalID) != nil { return [.warningCleared(s.signalID)] }
        return []
    }

    public func isStale(_ id: String, now: Date = Date()) -> Bool {
        guard let r = readings[id] else { return true }
        return now.timeIntervalSince(r.updatedAt) > staleAfter
    }

    public mutating func resetStatistics() {
        for k in readings.keys { readings[k]?.resetStatistics() }
    }

    public mutating func clear() {
        readings.removeAll()
        activeWarnings.removeAll()
    }
}

// MARK: - Request selection

public enum PollPlanner {
    /// Maps dashboard signal ids to the profile requests that produce them. Derived signals
    /// pull in the requests of the signals their formulas reference.
    public static func requestIDs(for signalIDs: [String], in profile: VehicleProfile) -> [String] {
        var producer: [String: String] = [:]
        for r in profile.requests { for s in r.signals ?? [] where producer[s.id] == nil { producer[s.id] = r.id } }
        let derived = Dictionary((profile.derived ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        var result: [String] = []
        var seen = Set<String>()
        func add(_ signal: String, depth: Int) {
            if let r = producer[signal] {
                if seen.insert(r).inserted { result.append(r) }
            } else if depth < 4, let d = derived[signal], let f = try? Formula(d.formula) {
                for ref in f.referencedSignals.sorted() { add(ref, depth: depth + 1) }
            }
        }
        for id in signalIDs { add(id, depth: 0) }
        return result
    }
}
