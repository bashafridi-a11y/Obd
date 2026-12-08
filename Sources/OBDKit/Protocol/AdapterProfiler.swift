import Foundation

/// Minimal command surface shared by the session manager, the adapter profiler and
/// the Toyota K-Line initializer. Implemented by `ELM327SessionManager` (with its
/// settings mirror and pacing) and by test mocks.
public protocol ELMExecutor: Sendable {
    /// Adapter command (AT/ST). Returns the classified reply; '?' is a reply, not an error.
    func at(_ command: String, timeout: Duration) async throws -> ELMReply
    /// Bus request (hex), with the profile's inter-request gap applied.
    func request(_ hex: String, timeout: Duration) async throws -> ELMReply
    /// Frame/ISO-TP parse of a reply using the current bus kind and header setting.
    func messages(of reply: ELMReply) async -> [ECUMessage]
    /// Structured progress/log line.
    func note(_ text: String) async
}

// MARK: - Capabilities

/// What the connected adapter really is and what it can do, established by probing
/// rather than trusting the ATI banner (clones print whatever they like).
public struct AdapterCapabilities: Sendable, Equatable {

    public enum ChipClass: String, Sendable, Equatable {
        /// OBDLink / STN11xx / STN21xx: answers STI, full ELM327 command set plus ST extensions.
        case stn
        /// Banner says ELM327 and every command the engine uses works. Includes the common
        /// "v1.5" PIC18F25K80 boards, which behave like a full v1.4b command set.
        case fullELMCompatible
        /// Clone firmware with commands missing (typically banners "v2.1"/"v1.5" on cheap
        /// boards). Works for basic OBD-II; K-Line tuning and CAN filtering need fallbacks.
        case strippedClone
        /// Did not identify as ELM327 at all.
        case unknown
    }

    /// Features the engine uses, each backed by one probe command.
    public enum Feature: String, Sendable, CaseIterable {
        case isoBaud9600 = "ATIB96"          // Toyota M-OBD 9600 baud K-Line
        case slowInitAddress = "ATIIA33"     // 5-baud init target address
        case keyWordCheckOff = "ATKW0"       // accept non-standard key bytes
        case wakeupInterval = "ATSW92"       // set/disable ELM periodic wakeup
        case wakeupMessage = "ATWM686AF10100" // custom wakeup message
        case keyBytes = "ATKW"               // read KW1/KW2 after init
        case slowInitCommand = "ATSI"        // explicit slow init (probed only on demand: needs a bus)
        case canReceiveAddress = "ATCRA"     // CAN rx filter (no arg = reset, harmless)
        case canFilterMask = "ATCF7E8"       // older filter/mask pair (fallback for ATCRA)
        case flowControlHeader = "ATFCSH7E0"
        case flowControlData = "ATFCSD300000"
        case flowControlMode = "ATFCSM0"
        case canAutoFormat = "ATCAF1"
        case adaptiveTiming = "ATAT1"
        case spacesOff = "ATS0"
        case headersOn = "ATH1"
        case protocolClose = "ATPC"
        case describeProtocolNumber = "ATDPN"
        case readVoltage = "ATRV"

        /// Features worth probing up front (ATSI/ATKW need a live K-Line session).
        static var probed: [Feature] { allCases.filter { $0 != .slowInitCommand && $0 != .keyBytes } }

        /// Missing these marks a "stripped" clone.
        static let core: Set<Feature> = [.isoBaud9600, .slowInitAddress, .keyWordCheckOff, .canReceiveAddress,
                                         .flowControlHeader, .flowControlData, .flowControlMode, .protocolClose]
    }

    public var banner = ""                 // ATI
    public var deviceDescription: String?  // AT@1
    public var stnIdentity: String?        // STI / STDI
    public var firmwareVersion: String?    // parsed "1.5", "2.1", ...
    public var voltage: String?
    public var supported: Set<Feature> = []
    public var unsupported: Set<Feature> = []
    public var chip: ChipClass = .unknown
    public var quirks = AdapterQuirks()

    public var isSTN: Bool { chip == .stn }

    public func supports(_ f: Feature) -> Bool { !unsupported.contains(f) }

    /// Human-readable verdict for the adapter screen.
    public var summary: String {
        switch chip {
        case .stn:
            return "STN-based adapter (\(stnIdentity ?? banner)). Full feature set."
        case .fullELMCompatible:
            let v = firmwareVersion.map { " v\($0)" } ?? ""
            let cloneNote = firmwareVersion == "1.5"
                ? " ELM Electronics never shipped v1.5: this is clone firmware (usually PIC18F25K80) with a complete command set."
                : ""
            return "ELM327-compatible\(v), all required commands present.\(cloneNote)"
        case .strippedClone:
            let missing = unsupported.map(\.rawValue).sorted().joined(separator: ", ")
            let baud = unsupported.contains(.isoBaud9600)
                ? " It cannot switch the K-Line to 9600 baud, which Toyota M-OBD engines such as the 1HD-FTE need."
                : ""
            return "Clone adapter with a reduced command set (missing: \(missing)). Fallbacks active.\(baud)"
        case .unknown:
            return "Unrecognised adapter (\(banner.isEmpty ? "no banner" : banner))."
        }
    }
}

/// Timing/behaviour adjustments. Defaults are set per chip class and can be
/// overridden by the user (clones vary from batch to batch).
public struct AdapterQuirks: Sendable, Equatable {
    /// Minimum gap between the prompt and the next command. Some Wi-Fi clones drop
    /// bytes when commands arrive back-to-back.
    public var minCommandGap: Duration = .zero
    /// Added to every timeout (slow clone firmware, BLE notify latency).
    public var extraTimeout: Duration = .zero
    /// ATZ can take 1-3 s on clones.
    public var resetTimeout: Duration = .seconds(3)
    /// Use spaces-off (ATS0) only when supported and not flaky.
    public var allowSpacesOff = true
    /// Fall back to software ECU filtering when ATCRA/ATCF are missing.
    public var softwareCANFilter = false
    /// Skip 9600-baud K-Line attempts (ATIB96 missing).
    public var skipBaud9600 = false

    public static func defaults(for chip: AdapterCapabilities.ChipClass) -> AdapterQuirks {
        var q = AdapterQuirks()
        switch chip {
        case .stn:
            q.resetTimeout = .seconds(2)
        case .fullELMCompatible:
            q.minCommandGap = .milliseconds(5)
            q.extraTimeout = .milliseconds(100)
        case .strippedClone, .unknown:
            q.minCommandGap = .milliseconds(30)
            q.extraTimeout = .milliseconds(300)
            q.resetTimeout = .seconds(5)
        }
        return q
    }
}

// MARK: - Profiler

/// Identifies the adapter and probes the command set. Run right after ATZ and
/// before profile configuration; it finishes with ATD so probes leave no state behind.
public struct AdapterProfiler: Sendable {
    public init() {}

    public func profile(using x: ELMExecutor) async throws -> AdapterCapabilities {
        var caps = AdapterCapabilities()
        let t: Duration = .milliseconds(1200)

        // Echo off first so probe replies are clean even on clones that ignore echo removal.
        _ = try await x.at("ATE0", timeout: t)

        let ati = try await x.at("ATI", timeout: t)
        caps.banner = Self.text(ati)
        caps.firmwareVersion = Self.version(in: caps.banner)

        let desc = try await x.at("AT@1", timeout: t)
        if desc.status == nil { caps.deviceDescription = Self.text(desc) }

        for cmd in ["STI", "STDI"] {
            let r = try await x.at(cmd, timeout: t)
            if r.status == nil, !Self.text(r).isEmpty {
                caps.stnIdentity = Self.text(r)
                break
            }
        }

        for f in AdapterCapabilities.Feature.probed {
            let r = try await x.at(f.rawValue, timeout: t)
            let ok = (r.status == nil || r.status == .noData)   // ATRV/ATDPN reply with data, not OK
                && !Self.fakesAcceptance(f, Self.text(r))
            if ok { caps.supported.insert(f) } else { caps.unsupported.insert(f) }
        }
        // ATCF was only a fallback probe; it is irrelevant if ATCRA works.
        if caps.supported.contains(.canReceiveAddress) { caps.unsupported.remove(.canFilterMask) }

        if caps.supports(.readVoltage) {
            let v = try await x.at("ATRV", timeout: t)
            caps.voltage = Self.text(v)
        }

        // Restore defaults after probing (ATIB/ATKW/ATSW/ATWM/CRA changes), then echo off again.
        _ = try await x.at("ATD", timeout: .seconds(2))
        _ = try await x.at("ATE0", timeout: t)

        caps.chip = Self.classify(caps)
        caps.quirks = AdapterQuirks.defaults(for: caps.chip)
        caps.quirks.skipBaud9600 = !caps.supports(.isoBaud9600)
        caps.quirks.softwareCANFilter = !caps.supports(.canReceiveAddress) && !caps.supports(.canFilterMask)
        caps.quirks.allowSpacesOff = caps.supports(.spacesOff)
        await x.note("adapter: \(caps.summary)")
        return caps
    }

    /// Some clones answer a command they do not implement with something other than "?".
    /// v2.1 clones reply "KBusBaud=10400 OK" to ATIB96 and stay at 10400 baud, and print
    /// the key bytes ("1:-- 2:--") for ATKW0 instead of turning the check off.
    static func fakesAcceptance(_ f: AdapterCapabilities.Feature, _ text: String) -> Bool {
        let u = text.uppercased().replacingOccurrences(of: " ", with: "")
        switch f {
        case .isoBaud9600:
            if let r = u.range(of: "KBUSBAUD=") {
                return !u[r.upperBound...].hasPrefix("9600")
            }
            return false
        case .keyWordCheckOff:
            return u.contains("1:") && u.contains("2:")
        default:
            return false
        }
    }

    static func classify(_ c: AdapterCapabilities) -> AdapterCapabilities.ChipClass {
        if c.stnIdentity != nil { return .stn }
        guard c.banner.uppercased().contains("ELM327") || c.banner.uppercased().contains("OBD") else { return .unknown }
        let missingCore = AdapterCapabilities.Feature.core.intersection(c.unsupported)
        return missingCore.isEmpty ? .fullELMCompatible : .strippedClone
    }

    static func text(_ r: ELMReply) -> String {
        (r.info + r.dataLines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    static func version(in banner: String) -> String? {
        guard let r = banner.range(of: #"v(\d+\.\d+[a-z]?)"#, options: .regularExpression) else { return nil }
        return String(banner[r].dropFirst())
    }
}
