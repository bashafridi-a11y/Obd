import Foundation

/// Search space for the K-Line auto-probe (profile key `kLineProbe`).
public struct KLineProbeConfig: Codable, Sendable, Hashable {
    /// ELM protocols in order: "4" ISO 14230 5-baud, "3" ISO 9141-2 5-baud, "5" ISO 14230 fast init.
    public var protocols: [String] = ["4", "3", "5"]
    /// ATIB values: "96" = 9600 baud (Toyota M-OBD), "10" = 10400 baud (standard).
    public var baudRates: [String] = ["96", "10"]
    /// 5-baud init target addresses (ATIIA), tried in order after BUS INIT: ...ERROR.
    public var initAddresses: [String] = ["13", "10", "01"]
    /// Header candidates (format/priority, target, source).
    public var headers: [String] = ["81 13 F1", "82 13 F0", "68 6A F1"]
    /// Request that must produce a positive reply to lock in.
    public var probeRequest: String = "21 01"
    /// Expected start of the positive reply payload.
    public var expectResponse: String = "61 01"
    /// ATST value while probing (hex x 4 ms). FF ≈ 1 s.
    public var responseTimeout: String = "FF"
    /// Wait after a failed init before the next one (KWP2000 W5 ≥ 300 ms).
    public var settleMs: Int = 400
    /// Timeout for ATSI/ATFI (5-baud address byte alone takes 2 s).
    public var initTimeoutMs: Int = 12_000
    /// Tried once per probe run, after an init succeeded but no header answered `probeRequest`.
    /// Each candidate carries its own header (length in the format byte matches the request)
    /// and request, so a different target address or service can be found.
    public var discovery: [KLineCandidate] = KLineProbeConfig.defaultDiscovery
    /// Candidates sent per bus init. The ECU drops a silent session after P3max (~5 s),
    /// so the probe re-initialises between batches.
    public var discoveryBatch: Int = 3

    public static let defaultDiscovery: [KLineCandidate] = [
        .init("82 13 F0", "01 00"),   // owners' Land Cruiser 100 setting: standard OBD, tester F0
        .init("82 13 F1", "01 00"),
        .init("81 13 F1", "3E"),      // TesterPresent: 1 data byte, so format 0x81 is exact
        .init("82 13 F1", "21 01"),   // Toyota live-data block with the length set to 2
        .init("82 10 F1", "21 01"),   // engine ECU at 0x10
        .init("81 10 F1", "3E"),
        .init("82 11 F1", "21 01"),
        .init("82 13 F1", "10 81"),   // StartDiagnosticSession (default)
        .init("82 13 F1", "1A 80"),   // ReadEcuIdentification
        .init("C1 33 F1", "3E"),      // functional address
        .init("80 13 F1", "21 01"),   // length 0: adapter fills it in
    ]

    public init() {}

    // Every key is optional in JSON; missing keys keep the defaults above.
    enum CodingKeys: String, CodingKey {
        case protocols, baudRates, initAddresses, headers, probeRequest, expectResponse,
             responseTimeout, settleMs, initTimeoutMs, discovery, discoveryBatch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = KLineProbeConfig()
        protocols = try c.decodeIfPresent([String].self, forKey: .protocols) ?? d.protocols
        baudRates = try c.decodeIfPresent([String].self, forKey: .baudRates) ?? d.baudRates
        initAddresses = try c.decodeIfPresent([String].self, forKey: .initAddresses) ?? d.initAddresses
        headers = try c.decodeIfPresent([String].self, forKey: .headers) ?? d.headers
        probeRequest = try c.decodeIfPresent(String.self, forKey: .probeRequest) ?? d.probeRequest
        expectResponse = try c.decodeIfPresent(String.self, forKey: .expectResponse) ?? d.expectResponse
        responseTimeout = try c.decodeIfPresent(String.self, forKey: .responseTimeout) ?? d.responseTimeout
        settleMs = try c.decodeIfPresent(Int.self, forKey: .settleMs) ?? d.settleMs
        initTimeoutMs = try c.decodeIfPresent(Int.self, forKey: .initTimeoutMs) ?? d.initTimeoutMs
        discovery = try c.decodeIfPresent([KLineCandidate].self, forKey: .discovery) ?? d.discovery
        discoveryBatch = try c.decodeIfPresent(Int.self, forKey: .discoveryBatch) ?? d.discoveryBatch
    }
}

/// One header + request pair tried by the post-init discovery.
public struct KLineCandidate: Codable, Sendable, Hashable {
    public var header: String
    public var request: String
    public init(_ header: String, _ request: String) {
        self.header = header
        self.request = request
    }
}

/// One combination tried by the probe.
public struct KLineAttempt: Sendable, Hashable, CustomStringConvertible {
    public var protocolNumber: String
    public var baud: String
    public var initAddress: String?   // nil for fast init (target comes from the header)
    public var header: String

    public var initKind: String { protocolNumber == "5" ? "fast init" : "5-baud init" }
    public var description: String {
        "ATSP\(protocolNumber) \(baud == "96" ? "9600" : "10400") baud, \(initKind)"
            + (initAddress.map { " @0x\($0)" } ?? "") + ", header \(header)"
    }
}

public struct KeyBytes: Sendable, Hashable, CustomStringConvertible {
    public let kw1: UInt8
    public let kw2: UInt8

    /// ISO 9141-2: 08 08 / 94 94. ISO 14230: KW2 = 0x8F. Anything else is non-standard
    /// (common on Toyota M-OBD); ATKW0 is then required or the ELM rejects the init.
    public var interpretation: String {
        switch (kw1, kw2) {
        case (0x08, 0x08), (0x94, 0x94): return "ISO 9141-2"
        case (_, 0x8F): return "ISO 14230-4 KWP2000"
        default: return "non-standard (manufacturer-specific)"
        }
    }

    public var description: String { String(format: "KW1=%02X KW2=%02X (", kw1, kw2) + interpretation + ")" }

    /// Parses ATKW output ("1:8F 2:EF", "1:8F2:EF").
    public static func parse(_ text: String) -> KeyBytes? {
        let u = text.uppercased().filter { !$0.isWhitespace }
        guard let r1 = u.range(of: "1:"), let r2 = u.range(of: "2:"),
              let a = UInt8(u[r1.upperBound...].prefix(2), radix: 16),
              let b = UInt8(u[r2.upperBound...].prefix(2), radix: 16) else { return nil }
        return KeyBytes(kw1: a, kw2: b)
    }
}

public enum KLineProbeEvent: Sendable {
    case started(totalInits: Int)
    case initAttempt(KLineAttempt)
    case initResult(KLineAttempt, ok: Bool, detail: String)
    case keyBytes(KeyBytes)
    case probeReply(header: String, lines: [String])
    /// Post-init discovery: the ECU answered `request` under `header` (positive or 7F negative).
    case discoveryReply(header: String, request: String, payload: [UInt8])
    case locked(KLineProbeResult)
    case exhausted
}

public struct KLineProbeResult: Sendable, Hashable {
    public let attempt: KLineAttempt
    public let keyBytes: KeyBytes?
    public let probePayload: [UInt8]
    public let source: String
    /// The request that answered; the saved variant probes with it on reconnect.
    public var probeRequest: String = "21 01"

    /// Persistable connection variant, so the next connect goes straight to the winner.
    public func asVariant(responseTimeout: String = "FF", probe: String? = nil) -> VehicleProfile.Variant {
        let probe = probe ?? probeRequest
        var setup: [VehicleProfile.Command] = [
            .init("ATSP" + attempt.protocolNumber, expect: "OK"),
            .init("ATIB" + attempt.baud, expect: "OK", optional: attempt.baud == "10"),
        ]
        if let a = attempt.initAddress { setup.append(.init("ATIIA" + a, expect: "OK")) }
        setup += [
            .init("ATSH " + attempt.header, expect: "OK"),
            .init("ATKW0", expect: "OK", optional: true),
            .init("ATSW00", expect: "OK", optional: true),
            .init("ATST" + responseTimeout, expect: "OK", optional: true),
        ]
        return VehicleProfile.Variant(
            name: "Auto-probed: \(attempt)",
            protocol: attempt.protocolNumber,
            setup: setup,
            busInit: .init(attempt.protocolNumber == "5" ? "ATFI" : "ATSI", expect: "OK", timeoutMs: 12_000),
            postInit: nil,
            probe: probe)
    }
}

/// Toyota / legacy K-Line connection finder.
///
/// Tries the profile's `probeRequest` first. Standard `01 00` is only sent if the profile
/// asks for it or by the discovery pass (a 2003 1HD-FTE ignored Mode 21 but owners
/// read Mode 01 with header 82 13 F0). For each
/// protocol × baud × init address it performs one bus init, reads the key bytes,
/// and then tries every header against the probe request (`21 01`) on that live
/// session, because a header change needs no re-init. The first positive
/// `61 01` locks the combination in.
///
///     for protocol in [4, 3, 5]
///       for baud in [96, 10]          (96 skipped when the adapter lacks ATIB96)
///         for address in [13, 10, 01] (fast init: once per header instead)
///           ATPC, ATSP, ATIB, ATIIA, ATKW0, ATSW00, ATST, ATSH
///           ATSI / ATFI  → BUS INIT: ...OK | ...ERROR (wait W5, next address)
///           ATKW         → KW1/KW2
///           for header in headers: ATSH h, 21 01 → 61 01 ? lock : next
///           once per run, if the init worked but nothing answered:
///             discovery batches (re-init each): ATSH h, request → 40+SID ? lock : (7F ? remember)
public struct ToyotaKLineInitializer: Sendable {
    public let config: KLineProbeConfig
    public let capabilities: AdapterCapabilities

    public init(config: KLineProbeConfig = .init(), capabilities: AdapterCapabilities) {
        self.config = config
        self.capabilities = capabilities
    }

    /// Ordered init plan. Each element is one bus init; `headers` are tried on it.
    public func plan() -> [(attempt: KLineAttempt, headers: [String])] {
        var out: [(attempt: KLineAttempt, headers: [String])] = []
        let bauds = config.baudRates.filter { !($0 == "96" && capabilities.quirks.skipBaud9600) }
        let addresses = capabilities.supports(.slowInitAddress) ? config.initAddresses : [config.initAddresses.first ?? "33"]
        for p in config.protocols {
            for baud in bauds {
                if p == "5" {
                    for h in config.headers {
                        out.append((attempt: KLineAttempt(protocolNumber: p, baud: baud, initAddress: nil, header: h), headers: [h]))
                    }
                } else {
                    for a in addresses {
                        out.append((attempt: KLineAttempt(protocolNumber: p, baud: baud, initAddress: a,
                                                      header: config.headers.first ?? "81 13 F1"),
                                headers: config.headers))
                    }
                }
            }
        }
        return out
    }

    public func run(using x: ELMExecutor,
                    progress: @Sendable (KLineProbeEvent) -> Void = { _ in }) async throws -> KLineProbeResult? {
        let steps = plan()
        progress(.started(totalInits: steps.count))
        let expect = Hex.bytes(config.expectResponse) ?? [0x61]
        var discoveryDone = false

        for (attempt, headers) in steps {
            try Task.checkCancellation()
            progress(.initAttempt(attempt))
            await x.note("K-Line probe: \(attempt)")

            let (initialised, detail) = try await initialise(attempt, using: x)
            progress(.initResult(attempt, ok: initialised, detail: detail))
            guard initialised else {
                try await Task.sleep(for: .milliseconds(config.settleMs))   // W5 before the next init
                continue
            }

            // --- key bytes ---
            var kb: KeyBytes?
            if capabilities.supports(.keyBytes) || capabilities.chip != .strippedClone {
                let r = try await x.at("ATKW", timeout: .seconds(1))
                kb = KeyBytes.parse(ToyotaKLineInitializer.text(r))
                if let kb { progress(.keyBytes(kb)); await x.note("key bytes \(kb)") }
            }

            // --- try headers on the live session ---
            var implicitInitFailed = false
            for h in headers {
                try Task.checkCancellation()
                if h != attempt.header { _ = try await x.at("ATSH " + h, timeout: .seconds(1)) }
                let reply = try await x.request(config.probeRequest, timeout: .milliseconds(config.initTimeoutMs))
                progress(.probeReply(header: h, lines: reply.raw?.lines ?? reply.dataLines))
                if reply.status == .busInitError { implicitInitFailed = true; break }   // next address

                for m in await x.messages(of: reply) where m.payload.starts(with: expect) {
                    var locked = attempt
                    locked.header = h
                    let result = KLineProbeResult(attempt: locked, keyBytes: kb, probePayload: m.payload,
                                                  source: m.source, probeRequest: config.probeRequest)
                    progress(.locked(result))
                    await x.note("K-Line locked: \(locked) \(kb.map { "\($0)" } ?? "")")
                    return result
                }
            }

            // --- the ECU woke up but ignored every header: search targets and services once ---
            if !discoveryDone && !implicitInitFailed && !config.discovery.isEmpty {
                discoveryDone = true
                if let result = try await discover(after: attempt, keyBytes: kb, using: x, progress: progress) {
                    return result
                }
            }
            try await Task.sleep(for: .milliseconds(config.settleMs))
        }
        progress(.exhausted)
        return nil
    }

    /// Configure the adapter for `attempt` and run ATSI/ATFI.
    private func initialise(_ attempt: KLineAttempt, using x: ELMExecutor) async throws -> (Bool, String) {
        _ = try await x.at("ATPC", timeout: .seconds(1))
        _ = try await x.at("ATSP" + attempt.protocolNumber, timeout: .seconds(1))
        if capabilities.supports(.isoBaud9600) || attempt.baud != "96" {
            _ = try await x.at("ATIB" + attempt.baud, timeout: .seconds(1))
        }
        if let a = attempt.initAddress, capabilities.supports(.slowInitAddress) {
            _ = try await x.at("ATIIA" + a, timeout: .seconds(1))
        }
        if capabilities.supports(.keyWordCheckOff) { _ = try await x.at("ATKW0", timeout: .seconds(1)) }
        if capabilities.supports(.wakeupInterval) { _ = try await x.at("ATSW00", timeout: .seconds(1)) }
        _ = try await x.at("ATST" + config.responseTimeout, timeout: .seconds(1))
        _ = try await x.at("ATSH " + attempt.header, timeout: .seconds(1))

        let initCmd = attempt.protocolNumber == "5" ? "ATFI" : "ATSI"
        let initReply = try await x.at(initCmd, timeout: .milliseconds(config.initTimeoutMs))
        let detail = ToyotaKLineInitializer.text(initReply)
        if initReply.status == .unknownCommand {
            // Clone without ATSI/ATFI: the ELM initialises implicitly on the first request.
            return (true, "\(initCmd) unsupported, using implicit init")
        }
        return (initReply.status == nil && (initReply.isOK || detail.uppercased().contains("OK")), detail)
    }

    /// Post-init discovery. Sends `config.discovery` in batches, re-initialising between batches
    /// so each one starts inside the ECU's P3max window. Locks on the first positive reply
    /// (service + 0x40); if only negative replies (7F) came back, locks on the first of those,
    /// since it proves the header reaches the ECU and keeps the session usable from the Terminal.
    private func discover(after attempt: KLineAttempt, keyBytes kb: KeyBytes?, using x: ELMExecutor,
                          progress: @Sendable (KLineProbeEvent) -> Void) async throws -> KLineProbeResult? {
        await x.note("K-Line discovery: ECU woke up but ignored \(config.probeRequest); trying other targets and services")
        let batch = max(1, config.discoveryBatch)
        var negative: KLineProbeResult?
        var first = true

        for start in stride(from: 0, to: config.discovery.count, by: batch) {
            try Task.checkCancellation()
            if !first {
                try await Task.sleep(for: .milliseconds(config.settleMs))
                let (ok, detail) = try await initialise(attempt, using: x)
                progress(.initResult(attempt, ok: ok, detail: detail))
                if !ok { continue }
            }
            first = false

            for c in config.discovery[start..<min(start + batch, config.discovery.count)] {
                try Task.checkCancellation()
                _ = try await x.at("ATSH " + c.header, timeout: .seconds(1))
                let reply = try await x.request(c.request, timeout: .milliseconds(config.initTimeoutMs))
                progress(.probeReply(header: c.header + " · " + c.request, lines: reply.raw?.lines ?? reply.dataLines))
                guard let sid = Hex.bytes(c.request)?.first else { continue }

                for m in await x.messages(of: reply) {
                    guard let lead = m.payload.first, lead == sid &+ 0x40 || lead == 0x7F else { continue }
                    progress(.discoveryReply(header: c.header, request: c.request, payload: m.payload))
                    await x.note("K-Line discovery: \(c.header) \(c.request) → \(Hex.string(m.payload))")
                    var locked = attempt
                    locked.header = c.header
                    let result = KLineProbeResult(attempt: locked, keyBytes: kb, probePayload: m.payload,
                                                  source: m.source, probeRequest: c.request)
                    if lead == 0x7F {
                        if negative == nil { negative = result }
                        continue
                    }
                    progress(.locked(result))
                    await x.note("K-Line locked: \(locked), request \(c.request)")
                    return result
                }
            }
        }
        if let negative {
            // Re-open the session on the winning header so the caller gets a live bus.
            try await Task.sleep(for: .milliseconds(config.settleMs))
            _ = try await initialise(negative.attempt, using: x)
            progress(.locked(negative))
            await x.note("K-Line locked on a negative reply: \(negative.attempt), request \(negative.probeRequest)")
        }
        return negative
    }

    static func text(_ r: ELMReply) -> String {
        (r.info + r.dataLines).joined(separator: " ")
    }
}
