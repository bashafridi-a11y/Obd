import Foundation

/// Codable mirror of `Resources/Profiles/schema/vehicle-profile.schema.json`.
/// Profiles are pure data: adding a vehicle means adding a JSON file, not code.
public struct VehicleProfile: Codable, Sendable, Identifiable, Hashable {
    public enum Family: String, Codable, Sendable {
        case toyotaMOBD = "toyota_mobd"
        case obd2
        case udsEV = "uds_ev"
    }

    public var schemaVersion: Int
    public var id: String
    public var name: String
    public var family: Family
    public var vehicle: VehicleInfo?
    public var adapter: AdapterSetup?
    public var connection: Connection
    /// Toyota/legacy K-Line auto-probe search space; used when all variants fail
    /// and by the Raw Terminal's 1-click probe.
    public var kLineProbe: KLineProbeConfig?
    public var timing: Timing?
    public var keepAlive: KeepAlive?
    public var ecus: [ECU]?
    public var requests: [Request]
    public var derived: [Signal]?
    public var dtc: DTCConfig?
    /// Learns outside air pressure from a manifold-pressure signal, so derived signals can
    /// show boost (`{ambient_pressure}`). Diesels have no throttle: MAP at idle ≈ ambient.
    public var ambientPressure: AmbientPressure?
    /// Service resets, learning and calibration routines (Diagnostics → Special functions).
    public var specialFunctions: [SpecialFunction]?

    // MARK: Nested types

    /// A workshop routine. Only guided procedures ship: the app never sends write or actuation
    /// commands it has not seen work on the real vehicle.
    public struct SpecialFunction: Codable, Sendable, Hashable, Identifiable {
        public enum Availability: String, Codable, Sendable {
            /// Done by hand, the app walks through the steps.
            case guide
            /// The vehicle does not have the system.
            case notFitted
            /// The vehicle has it, but the app cannot reach the module yet.
            case unavailable
        }
        public var id: String
        public var name: String
        public var category: String
        public var availability: Availability
        public var summary: String
        public var steps: [String]?
        public var warnings: [String]?
    }

    public struct AmbientPressure: Codable, Sendable, Hashable {
        /// Absolute manifold pressure signal id (kPa).
        public var source: String
        /// Only readings taken below this engine speed count (needs `engine_rpm`; default 1000).
        public var idleBelowRpm: Double?
    }

    public struct VehicleInfo: Codable, Sendable, Hashable {
        public var make: String?
        public var model: String?
        public var years: String?
        public var engine: String?
        public var fuel: String?
        public var notes: String?
    }

    public struct Command: Codable, Sendable, Hashable {
        public var cmd: String
        public var expect: String?
        public var timeoutMs: Int?
        public var delayAfterMs: Int?
        public var optional: Bool?
        public var note: String?

        public init(_ cmd: String, expect: String? = nil, timeoutMs: Int? = nil,
                    delayAfterMs: Int? = nil, optional: Bool? = nil, note: String? = nil) {
            self.cmd = cmd; self.expect = expect; self.timeoutMs = timeoutMs
            self.delayAfterMs = delayAfterMs; self.optional = optional; self.note = note
        }
    }

    public struct AdapterSetup: Codable, Sendable, Hashable {
        public var reset: Command?
        public var commands: [Command]?
    }

    public struct Connection: Codable, Sendable, Hashable {
        public var variants: [Variant]
    }

    public struct Variant: Codable, Sendable, Hashable {
        public var name: String
        /// ELM327 protocol number as used by ATSP ("0"..."C").
        public var `protocol`: String
        public var setup: [Command]
        public var busInit: Command?
        public var postInit: [Command]?
        /// Request id (preferred) or raw hex command.
        public var probe: String?
    }

    public struct Timing: Codable, Sendable, Hashable {
        public var defaultTimeoutMs: Int?
        public var interRequestDelayMs: Int?
        public var maxConsecutiveFailures: Int?
        public var reinitBackoffMs: [Int]?
    }

    public struct KeepAlive: Codable, Sendable, Hashable {
        public enum Mode: String, Codable, Sendable { case none, app, adapter }
        public var mode: Mode
        public var command: String?
        public var intervalMs: Int?
        public var idleThresholdMs: Int?
        public var acceptNoData: Bool?
        public var adapterWakeupMessage: String?
        public var adapterWakeupPeriod: String?
    }

    public struct ECU: Codable, Sendable, Hashable, Identifiable {
        public struct FlowControl: Codable, Sendable, Hashable {
            public var header: String?
            public var data: String?
            public var mode: Int?
        }
        public var id: String
        public var name: String?
        public var header: String
        public var receiveFilter: String?
        public var flowControl: FlowControl?
        public var session: String?
    }

    public struct Request: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String?
        public var ecu: String?
        public var command: String
        public var echoBytes: Int?
        public var pollMs: Int?
        public var timeoutMs: Int?
        public var minLength: Int?
        public var signals: [Signal]?

        /// Request bytes parsed from `command`.
        public var commandBytes: [UInt8] { Hex.bytes(command) ?? [] }
        public var serviceID: UInt8? { commandBytes.first }
        /// Number of request bytes after the SID echoed in a positive reply.
        public var resolvedEchoBytes: Int { echoBytes ?? max(0, commandBytes.count - 1) }
    }

    public struct Signal: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        public var unit: String?
        public var formula: String
        public var min: Double?
        public var max: Double?
        public var decimals: Int?
        public var verified: Bool?
        public var note: String?

        public init(id: String, name: String, unit: String? = nil, formula: String, min: Double? = nil,
                    max: Double? = nil, decimals: Int? = nil, verified: Bool? = nil, note: String? = nil) {
            self.id = id; self.name = name; self.unit = unit; self.formula = formula; self.min = min
            self.max = max; self.decimals = decimals; self.verified = verified; self.note = note
        }
    }

    public struct DTCOperation: Codable, Sendable, Hashable {
        public enum Format: String, Codable, Sendable { case obd03, kwp13, kwp18, uds19, ack }
        public var ecu: String?
        public var command: String
        public var format: Format
        public var note: String?
    }

    public struct DTCConfig: Codable, Sendable, Hashable {
        public var read: [DTCOperation]?
        public var readPending: [DTCOperation]?
        public var clear: [DTCOperation]?
    }

    // MARK: Lookup helpers

    public func ecu(id: String?) -> ECU? {
        guard let id else { return nil }
        return ecus?.first { $0.id == id }
    }

    public func request(id: String) -> Request? {
        requests.first { $0.id == id }
    }

    public var resolvedTiming: ResolvedTiming {
        ResolvedTiming(
            defaultTimeout: .milliseconds(timing?.defaultTimeoutMs ?? 2000),
            interRequestDelay: .milliseconds(timing?.interRequestDelayMs ?? 0),
            maxConsecutiveFailures: timing?.maxConsecutiveFailures ?? 4,
            reinitBackoff: (timing?.reinitBackoffMs ?? [1000, 3000, 8000]).map { .milliseconds($0) }
        )
    }

    public struct ResolvedTiming: Sendable {
        public var defaultTimeout: Duration
        public var interRequestDelay: Duration
        public var maxConsecutiveFailures: Int
        public var reinitBackoff: [Duration]
    }
}

// MARK: - Loading

public enum ProfileStore {
    public enum LoadError: Error, CustomStringConvertible {
        case unsupportedSchema(Int)
        case unknownECU(request: String, ecu: String)
        case duplicateID(String)
        case invalidHex(request: String)

        public var description: String {
            switch self {
            case .unsupportedSchema(let v): return "Unsupported profile schemaVersion \(v)"
            case .unknownECU(let r, let e): return "Request '\(r)' references unknown ECU '\(e)'"
            case .duplicateID(let id): return "Duplicate request/signal id '\(id)'"
            case .invalidHex(let r): return "Request '\(r)' has an invalid hex command"
            }
        }
    }

    public static func decode(_ data: Data) throws -> VehicleProfile {
        let profile = try JSONDecoder().decode(VehicleProfile.self, from: data)
        try validate(profile)
        return profile
    }

    /// Profiles shipped inside the package bundle.
    public static func bundledProfiles() -> [VehicleProfile] {
        guard let dir = Bundle.module.url(forResource: "Profiles", withExtension: nil),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return [] }
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? decode(Data(contentsOf: $0)) }
            .sorted { $0.name < $1.name }
    }

    /// Semantic checks the JSON schema cannot express.
    public static func validate(_ p: VehicleProfile) throws {
        guard p.schemaVersion == 1 else { throw LoadError.unsupportedSchema(p.schemaVersion) }
        var ids = Set<String>()
        for r in p.requests {
            guard ids.insert(r.id).inserted else { throw LoadError.duplicateID(r.id) }
            guard Hex.bytes(r.command) != nil else { throw LoadError.invalidHex(request: r.id) }
            if let e = r.ecu, p.ecu(id: e) == nil { throw LoadError.unknownECU(request: r.id, ecu: e) }
        }
        var signalIDs = Set<String>()
        for s in p.requests.flatMap({ $0.signals ?? [] }) + (p.derived ?? []) {
            guard signalIDs.insert(s.id).inserted else { throw LoadError.duplicateID(s.id) }
        }
    }
}

// MARK: - Hex helpers

public enum Hex {
    /// Parses "22 01 01", "220101" or "22-01-01". Returns nil on odd length / non-hex.
    public static func bytes(_ string: String) -> [UInt8]? {
        let digits = string.unicodeScalars.filter { !CharacterSet.whitespaces.contains($0) && $0 != "-" && $0 != ":" }
        guard digits.count % 2 == 0, !digits.isEmpty else { return digits.isEmpty ? [] : nil }
        var out = [UInt8](); out.reserveCapacity(digits.count / 2)
        var it = digits.makeIterator()
        while let hi = it.next(), let lo = it.next() {
            guard let h = nibble(hi), let l = nibble(lo) else { return nil }
            out.append(h << 4 | l)
        }
        return out
    }

    @inline(__always)
    static func nibble(_ c: Unicode.Scalar) -> UInt8? {
        switch c.value {
        case 0x30...0x39: return UInt8(c.value - 0x30)
        case 0x41...0x46: return UInt8(c.value - 0x41 + 10)
        case 0x61...0x66: return UInt8(c.value - 0x61 + 10)
        default: return nil
        }
    }

    public static func string(_ bytes: some Sequence<UInt8>, separator: String = " ") -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: separator)
    }
}
