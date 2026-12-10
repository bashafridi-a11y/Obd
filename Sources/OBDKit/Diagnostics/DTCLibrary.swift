import Foundation

/// DTC descriptions loaded from JSON (`Resources/Profiles/dtc/*.json`), so manufacturer
/// tables can be added as files like vehicle profiles.
///
/// Format: `{ "source": "...", "make": "toyota", "priority": 50, "codes": { "P1300": "Igniter circuit" } }`
/// `make` is optional: a table with a make is used only for that make. Higher `priority` wins
/// (default 10). Bundled tables: OBDex (CC0) for generic codes, dtc-database (MIT) for
/// manufacturer codes, obd-trouble-codes (MIT) as a last fallback. See CREDITS.md.
public struct DTCLibrary: Sendable {
    struct Table: Sendable {
        var source: String
        var make: String?
        var priority: Int
        var codes: [String: String]
    }

    private var tables: [Table] = []
    private var order = 0

    public init() {}

    /// Makes that share a manufacturer's code tables.
    static let makeGroups: [String: [String]] = [
        "lexus": ["lexus", "toyota"], "scion": ["toyota"], "daihatsu": ["toyota"],
        "infiniti": ["infiniti", "nissan"], "acura": ["acura", "honda"],
        "mercedes": ["mercedes-benz"], "chevy": ["chevrolet", "gm"], "chevrolet": ["chevrolet", "gm"],
        "gmc": ["gmc", "gm"], "buick": ["buick", "gm"], "cadillac": ["cadillac", "gm"],
        "pontiac": ["pontiac", "gm"], "oldsmobile": ["oldsmobile", "gm"], "saturn": ["saturn", "gm"],
        "vw": ["volkswagen"], "skoda": ["volkswagen"], "seat": ["volkswagen"], "cupra": ["volkswagen"],
        "lincoln": ["lincoln", "ford"], "mercury": ["mercury", "ford"],
    ]

    public static func bundled() -> DTCLibrary {
        var lib = DTCLibrary()
        guard let dir = Bundle.module.url(forResource: "Profiles", withExtension: nil)?.appendingPathComponent("dtc"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return lib }
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "json" {
            if let data = try? Data(contentsOf: f) { try? lib.add(json: data) }
        }
        return lib
    }

    public mutating func add(json: Data) throws {
        struct File: Decodable { let source: String; let make: String?; let priority: Int?; let codes: [String: String] }
        let f = try JSONDecoder().decode(File.self, from: json)
        // Equal priority: the table added last wins (so a caller's own table overrides).
        order += 1
        let t = Table(source: f.source, make: f.make?.lowercased(), priority: (f.priority ?? 10) * 1000 + order,
                      codes: f.codes)
        let i = tables.firstIndex { $0.priority < t.priority } ?? tables.count
        tables.insert(t, at: i)
    }

    /// Lowercased table makes that apply to a car's make ("Toyota Motor Corporation" → toyota).
    static func tableMakes(for make: String?) -> [String] {
        guard let m = make?.lowercased(), !m.isEmpty else { return [] }
        for (key, group) in makeGroups where m.contains(key) { return group }
        return [m]
    }

    /// Looks up "P0301" or a UDS code with failure type ("P0A80-1C" falls back to "P0A80").
    /// With `make`, that manufacturer's meaning comes first (P1xxx codes differ between makes).
    public func describe(_ code: String, make: String? = nil) -> (text: String, source: String)? {
        let full = code.uppercased()
        let base = String(full.prefix(5))
        let makes = Self.tableMakes(for: make)
        if !makes.isEmpty {
            for t in tables {
                guard let tm = t.make, makes.contains(where: { $0 == tm || $0.contains(tm) || tm.contains($0) })
                else { continue }
                if let d = t.codes[full] ?? t.codes[base] { return (d, t.source) }
            }
        }
        for t in tables where t.make == nil {
            if let d = t.codes[full] ?? t.codes[base] { return (d, t.source) }
        }
        if base.count == 5, base.dropFirst().first == "1" || base.dropFirst().first == "3" {
            return ("Manufacturer-specific code", "SAE J2012 range")
        }
        return nil
    }
}

/// What a generic trouble code means in practice: description, likely causes, symptoms and
/// repair notes. Bundled from OBDex (github.com/foerbsnavi/OBDex, CC0-1.0); loaded on first use.
public struct DTCDetail: Sendable, Decodable, Hashable {
    public struct Cause: Sendable, Hashable {
        public var likelihood: String
        public var text: String
    }

    public struct Repair: Sendable, Decodable, Hashable {
        public var level: String?
        public var diy: Bool?
        public var eur: [Double]?
        public var hours: [Double]?

        public var summary: String {
            var parts: [String] = []
            if let level { parts.append(level.replacingOccurrences(of: "_", with: " ").capitalized) }
            if let diy { parts.append(diy ? "DIY possible" : "Workshop job") }
            if let h = hours, h.count == 2 { parts.append("\(Self.n(h[0]))–\(Self.n(h[1])) h") }
            if let e = eur, e.count == 2 { parts.append("about €\(Self.n(e[0]))–\(Self.n(e[1]))") }
            return parts.joined(separator: " · ")
        }

        static func n(_ x: Double) -> String { x.rounded() == x ? String(Int(x)) : String(x) }
    }

    public var description: String?
    public var causes: [Cause]
    public var symptoms: [String]
    public var repair: Repair?
    /// e.g. "mil", "limp_mode_possible", "emissions_relevant".
    public var flags: [String]
    public var related: [String]

    enum CodingKeys: String, CodingKey { case d, c, s, r, f, rel }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        description = try c.decodeIfPresent(String.self, forKey: .d)
        causes = (try c.decodeIfPresent([[String]].self, forKey: .c) ?? []).compactMap {
            $0.count == 2 ? Cause(likelihood: $0[0], text: $0[1]) : nil
        }
        symptoms = try c.decodeIfPresent([String].self, forKey: .s) ?? []
        repair = try c.decodeIfPresent(Repair.self, forKey: .r)
        flags = try c.decodeIfPresent([String].self, forKey: .f) ?? []
        related = try c.decodeIfPresent([String].self, forKey: .rel) ?? []
    }

    public var flagText: [String] {
        flags.map {
            switch $0 {
            case "mil": return "Turns on the check-engine light"
            case "emissions_relevant": return "Emissions related"
            case "drive_cycle_required": return "Needs a drive cycle to confirm a repair"
            case "limp_mode_possible": return "Can put the car in limp mode"
            default: return $0.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }
}

public final class DTCDetailLibrary: @unchecked Sendable {
    public static let shared = DTCDetailLibrary()
    public static let source = "OBDex (github.com/foerbsnavi/OBDex), CC0-1.0"

    private let lock = NSLock()
    private var codes: [String: DTCDetail]?
    private let url: URL?

    public init(url: URL?) {
        self.url = url
    }

    convenience init() {
        self.init(url: Bundle.module.url(forResource: "DTCDetails", withExtension: nil)?.appendingPathComponent("obdex.json"))
    }

    /// Details for a code ("P0A80-1C" uses "P0A80"); nil for codes OBDex does not cover.
    public func detail(for code: String) -> DTCDetail? {
        lock.lock(); defer { lock.unlock() }
        if codes == nil {
            struct File: Decodable { let codes: [String: DTCDetail] }
            codes = url.flatMap { try? Data(contentsOf: $0) }
                .flatMap { try? JSONDecoder().decode(File.self, from: $0).codes } ?? [:]
        }
        return codes?[String(code.uppercased().prefix(5))]
    }
}
