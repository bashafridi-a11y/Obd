import XCTest
@testable import OBDKit

/// Scripted adapter: emulates a full v1.5 clone, a stripped v2.1 clone and a Toyota ECU that
/// only answers ATSP4 + ATIB96 + ATIIA13 + ATKW0 with header 81 13 F1.
final class ScriptedAdapter: ELMExecutor, @unchecked Sendable {
    let lock = NSLock()
    var banner: String
    var unsupported: Set<String>
    var sent: [String] = []
    var protocolNumber = "0", baud = "10", address = "33", header = "", kwCheck = true, up = false
    /// (header, request) → reply payload the simulated ECU sends.
    var answers: [String: [UInt8]] = ["8113F1/2101": [0x61, 0x01, 0x0A, 0x8C]]

    init(banner: String, unsupported: Set<String> = []) {
        self.banner = banner
        self.unsupported = unsupported
    }

    func at(_ command: String, timeout: Duration) async throws -> ELMReply {
        lock.withLock { atSync(command) }
    }

    private func atSync(_ command: String) -> ELMReply {
        let c = ELMSettings.normalize(command)
        sent.append(c)
        if unsupported.contains(where: { c.hasPrefix($0) }) || c.hasPrefix("ST") { return ELMReply(lines: ["?"]) }
        switch c {
        case "ATI": return ELMReply(lines: [banner])
        case "AT@1": return ELMReply(lines: ["OBDII to RS232 Interpreter"])
        case "ATRV": return ELMReply(lines: ["12.6V"])
        case "ATDPN": return ELMReply(lines: [protocolNumber])
        case "ATKW0": kwCheck = false
        case "ATKW": return ELMReply(lines: [up ? "1:D0 2:8F" : "NO DATA"])
        case "ATD": kwCheck = true; baud = "10"; address = "33"
        case "ATSI":
            up = protocolNumber == "4" && baud == "96" && address == "13" && !kwCheck
            return ELMReply(lines: [up ? "BUS INIT: ...OK" : "BUS INIT: ...ERROR"])
        case "ATFI": return ELMReply(lines: ["BUS INIT: ...ERROR"])
        default:
            if c.hasPrefix("ATSP") { protocolNumber = String(c.dropFirst(4)); up = false }
            if c.hasPrefix("ATIB") { baud = String(c.dropFirst(4)) }
            if c.hasPrefix("ATIIA") { address = String(c.dropFirst(5)) }
            if c.hasPrefix("ATSH") { header = String(c.dropFirst(4)) }
        }
        return ELMReply(lines: ["OK"])
    }

    func request(_ hex: String, timeout: Duration) async throws -> ELMReply {
        lock.withLock { requestSync(hex) }
    }

    private func requestSync(_ hex: String) -> ELMReply {
        let req = ELMSettings.normalize(hex)
        sent.append(req)
        guard up, let payload = answers[header + "/" + req] else { return ELMReply(lines: ["NO DATA"]) }
        var b: [UInt8] = [0x80 | UInt8(payload.count), 0xF1, 0x13] + payload
        b.append(b.reduce(0, &+))
        return ELMReply(lines: [Hex.string(b)])
    }

    func messages(of reply: ELMReply) async -> [ECUMessage] {
        var issues: [String] = []
        return FrameParser.messages(from: reply.dataLines, bus: .kLine, headersOn: true, issues: &issues)
    }

    func note(_ text: String) async {}
}

final class CloneAndKLineTests: XCTestCase {
    func testFullV15CloneClassification() async throws {
        let caps = try await AdapterProfiler().profile(using: ScriptedAdapter(banner: "ELM327 v1.5"))
        XCTAssertEqual(caps.chip, .fullELMCompatible)
        XCTAssertEqual(caps.firmwareVersion, "1.5")
        XCTAssertTrue(caps.summary.contains("PIC18F25K80"))
        XCTAssertFalse(caps.quirks.skipBaud9600)
    }

    func testStrippedV21Clone() async throws {
        let adapter = ScriptedAdapter(banner: "ELM327 v2.1",
                                      unsupported: ["ATIB", "ATIIA", "ATKW", "ATCRA", "ATFCS", "ATPC", "ATWM"])
        let caps = try await AdapterProfiler().profile(using: adapter)
        XCTAssertEqual(caps.chip, .strippedClone)
        XCTAssertTrue(caps.quirks.skipBaud9600)
        XCTAssertFalse(caps.quirks.softwareCANFilter)   // ATCF/ATCM still present: hardware filter fallback
        XCTAssertGreaterThan(caps.quirks.minCommandGap, .zero)
        // Profiling must end with ATD so probes leave no state behind.
        XCTAssertTrue(adapter.sent.contains("ATD"))
    }

    /// Real v2.1 clone from a Land Cruiser log: it answers ATIB96 with "KBusBaud=10400 OK"
    /// and ATKW0 with the key bytes, and never actually changes either.
    func testCloneThatFakesBaudAndKeyWordCommands() async throws {
        final class FakingClone: ELMExecutor, @unchecked Sendable {
            let base = ScriptedAdapter(banner: "ELM327 v2.1")
            func at(_ command: String, timeout: Duration) async throws -> ELMReply {
                let c = ELMSettings.normalize(command)
                if c.hasPrefix("ATIB") { return ELMReply(lines: ["KBusBaud=10400 OK"]) }
                if c == "ATKW0" { return ELMReply(lines: ["1:-- 2:--"]) }
                return try await base.at(command, timeout: timeout)
            }
            func request(_ hex: String, timeout: Duration) async throws -> ELMReply {
                try await base.request(hex, timeout: timeout)
            }
            func messages(of reply: ELMReply) async -> [ECUMessage] { await base.messages(of: reply) }
            func note(_ text: String) async {}
        }
        let caps = try await AdapterProfiler().profile(using: FakingClone())
        XCTAssertEqual(caps.chip, .strippedClone)
        XCTAssertFalse(caps.supports(.isoBaud9600))
        XCTAssertFalse(caps.supports(.keyWordCheckOff))
        XCTAssertTrue(caps.quirks.skipBaud9600)
        XCTAssertTrue(caps.summary.contains("9600 baud"))
        XCTAssertFalse(AdapterProfiler.fakesAcceptance(.isoBaud9600, "KBusBaud=9600 OK"))
        XCTAssertFalse(AdapterProfiler.fakesAcceptance(.isoBaud9600, "OK"))
    }

    func testFeatureMappingForFallbacks() {
        XCTAssertEqual(ELM327SessionManager.feature(for: "ATCRA 7EC"), .canReceiveAddress)
        XCTAssertEqual(ELM327SessionManager.feature(for: "AT IB 96"), .isoBaud9600)
        XCTAssertEqual(ELM327SessionManager.feature(for: "ATIB10"), .isoBaud9600)   // 10400 is the default anyway
        XCTAssertEqual(ELM327SessionManager.feature(for: "ATKW"), .keyBytes)
        XCTAssertNil(ELM327SessionManager.feature(for: "ATCFC1"))
        XCTAssertNil(ELM327SessionManager.feature(for: "ATSH 81 13 F1"))
    }

    func testToyotaAutoProbeLocksAfterAddressFallback() async throws {
        let adapter = ScriptedAdapter(banner: "ELM327 v1.5")
        let caps = try await AdapterProfiler().profile(using: adapter)
        var cfg = KLineProbeConfig()
        cfg.initAddresses = ["01", "10", "13"]
        cfg.settleMs = 0
        let events = EventBox()
        let result = try await ToyotaKLineInitializer(config: cfg, capabilities: caps)
            .run(using: adapter) { events.append($0) }
        let r = try XCTUnwrap(result)
        XCTAssertEqual(r.attempt.protocolNumber, "4")
        XCTAssertEqual(r.attempt.baud, "96")
        XCTAssertEqual(r.attempt.initAddress, "13")
        XCTAssertEqual(r.attempt.header, "81 13 F1")
        XCTAssertEqual(r.keyBytes, KeyBytes(kw1: 0xD0, kw2: 0x8F))
        XCTAssertEqual(events.failedInits, 2)          // 0x01 and 0x10 got BUS INIT: ...ERROR
        XCTAssertFalse(adapter.sent.contains("0100"))  // never standard discovery on M-OBD
        XCTAssertEqual(r.asVariant().busInit?.cmd, "ATSI")
    }

    func testDiscoveryFindsHeaderWithCorrectLength() async throws {
        let adapter = ScriptedAdapter(banner: "ELM327 v1.5")
        adapter.answers = ["8213F1/2101": [0x61, 0x01, 0x0A, 0x8C]]   // 81 13 F1 + 21 01 gets NO DATA
        let caps = try await AdapterProfiler().profile(using: adapter)
        var cfg = KLineProbeConfig()
        cfg.settleMs = 0
        let result = try await ToyotaKLineInitializer(config: cfg, capabilities: caps).run(using: adapter)
        let r = try XCTUnwrap(result)
        XCTAssertEqual(r.attempt.header, "82 13 F1")
        XCTAssertEqual(r.probeRequest, "21 01")
        XCTAssertEqual(r.attempt.initAddress, "13")
        XCTAssertEqual(r.asVariant().setup.first { $0.cmd.hasPrefix("ATSH") }?.cmd, "ATSH 82 13 F1")
    }

    func testDiscoveryLocksOnNegativeReplyAndReinitsBetweenBatches() async throws {
        let adapter = ScriptedAdapter(banner: "ELM327 v1.5")
        adapter.answers = ["8213F1/1A80": [0x7F, 0x1A, 0x11]]   // only "service not supported"
        let caps = try await AdapterProfiler().profile(using: adapter)
        var cfg = KLineProbeConfig()
        cfg.settleMs = 0
        let events = EventBox()
        let result = try await ToyotaKLineInitializer(config: cfg, capabilities: caps)
            .run(using: adapter) { events.append($0) }
        let r = try XCTUnwrap(result)
        XCTAssertEqual(r.attempt.header, "82 13 F1")
        XCTAssertEqual(r.probeRequest, "1A 80")
        XCTAssertEqual(r.probePayload.first, 0x7F)
        // 1 init for the header pass + 1 per further discovery batch (11 / 3 = 4 batches) + re-open.
        XCTAssertEqual(adapter.sent.filter { $0 == "ATSI" }.count, 5)
    }

    func testKWPHeaderLengthFollowsRequest() {
        XCTAssertEqual(ELM327SessionManager.kwpHeader("82 13 F0", forDataLength: 1), "81 13 F0")
        XCTAssertEqual(ELM327SessionManager.kwpHeader("8213F0", forDataLength: 4), "84 13 F0")
        XCTAssertEqual(ELM327SessionManager.kwpHeader("C2 33 F1", forDataLength: 1), "C1 33 F1")
        XCTAssertNil(ELM327SessionManager.kwpHeader("82 13 F0", forDataLength: 2))   // already right
        XCTAssertNil(ELM327SessionManager.kwpHeader("80 13 F1", forDataLength: 2))   // adapter fills it in
        XCTAssertNil(ELM327SessionManager.kwpHeader("68 6A F1", forDataLength: 1))   // ISO 9141, no length
    }

    func testPlanSkips9600BaudOnStrippedClone() {
        var caps = AdapterCapabilities()
        caps.unsupported = [.isoBaud9600]
        caps.quirks.skipBaud9600 = true
        let plan = ToyotaKLineInitializer(capabilities: caps).plan()
        XCTAssertFalse(plan.contains { $0.attempt.baud == "96" })
        XCTAssertTrue(plan.contains { $0.attempt.protocolNumber == "5" && $0.attempt.initAddress == nil })
    }
}

final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [KLineProbeEvent] = []
    func append(_ e: KLineProbeEvent) { lock.lock(); events.append(e); lock.unlock() }
    var failedInits: Int {
        lock.lock(); defer { lock.unlock() }
        return events.filter { if case .initResult(_, false, _) = $0 { return true }; return false }.count
    }
}
