import Foundation

// MARK: - Public types

public struct SignalSample: Sendable, Hashable, Identifiable {
    public let signalID: String
    public let name: String
    public let value: Double
    public let unit: String?
    public let decimals: Int
    public let verified: Bool
    public let requestID: String?
    public let timestamp: Date

    public var id: String { signalID }

    public var formatted: String {
        String(format: "%.\(decimals)f", value) + (unit.map { " " + $0 } ?? "")
    }
}

/// Kept for source compatibility; the probed capability set replaced the old banner-only info.
public typealias AdapterInfo = AdapterCapabilities

public struct ConnectionReport: Sendable, Equatable {
    public var adapter: AdapterInfo
    public var variantName: String
    public var protocolNumber: String
    public var protocolDescription: String
    public var bus: BusKind
    /// K-Line key bytes captured during init (nil for CAN / when ATKW is unavailable).
    public var keyBytes: KeyBytes? = nil
}

public enum SessionError: Error, Sendable, Equatable, CustomStringConvertible {
    case notConnected
    case commandFailed(command: String, reply: String)
    case noVariantConnected([String])
    case unknownRequest(String)
    case decode(requestID: String, DecodeError)
    case invalidFormula(signal: String, FormulaError)
    case unsupportedOperation(String)

    public var description: String {
        switch self {
        case .notConnected: return "Not connected"
        case .commandFailed(let c, let r): return "'\(c)' failed: \(r)"
        case .noVariantConnected(let reasons): return "Could not connect to the vehicle:\n" + reasons.joined(separator: "\n")
        case .unknownRequest(let r): return "Unknown request '\(r)'"
        case .decode(let r, let e): return "\(r): \(e)"
        case .invalidFormula(let s, let e): return "Formula for '\(s)': \(e)"
        case .unsupportedOperation(let s): return s
        }
    }
}

// MARK: - Session manager

/// Owns one adapter connection and runs the profile-driven protocol state machine:
///
///     disconnected
///       └─ connectingTransport ── TCP / BLE link up
///           └─ resettingAdapter ── ATZ (retry once), identity probe
///               └─ configuringAdapter ── profile.adapter.commands (ATE0, ATH1, ...)
///                   └─ initializingBus(variant) ── per variant: setup → busInit (ATSI) → postInit → probe
///                       │   (on failure: ATPC, next variant)
///                       └─ ready ⇄ polling
///                              └─ recovering(n) ── backoff, re-run winning variant (reconnect transport if needed)
///                                     └─ failed
///
/// All bus traffic (polls, keep-alive, DTC, Raw Terminal) is serialised through
/// one bus lock so header switches and their requests are never interleaved.
public actor ELM327SessionManager {

    public enum State: Sendable, Equatable {
        case disconnected
        case connectingTransport
        case resettingAdapter
        case configuringAdapter
        case initializingBus(variant: String, index: Int)
        case ready
        case polling
        case recovering(attempt: Int)
        case failed(String)
    }

    // Dependencies
    public let transport: OBDTransport
    public let log: TrafficLog
    private let channel: ELMCommandChannel

    // Profile + compiled formulas
    public private(set) var profile: VehicleProfile
    private var compiledSignals: [String: [(VehicleProfile.Signal, Formula)]] = [:]
    private var compiledDerived: [(VehicleProfile.Signal, Formula)] = []

    // Observable outputs
    public private(set) var state: State = .disconnected
    public private(set) var report: ConnectionReport?
    public private(set) var latest: [String: SignalSample] = [:]
    private let stateBroadcaster = Broadcaster<State>(buffering: .bufferingNewest(16))
    private let sampleBroadcaster = Broadcaster<SignalSample>(buffering: .bufferingNewest(512))

    // Adapter / bus bookkeeping
    private var settings = ELMSettings()
    public private(set) var capabilities = AdapterCapabilities()
    /// Winner of a K-Line auto-probe, tried first on reconnect/recovery.
    private var learnedVariant: VehicleProfile.Variant?
    private var lastKeyBytes: KeyBytes?
    private var bus: BusKind = .unknown
    private var busSessionValid = false
    private var winningVariant: Int?
    private var activeECU: String?
    private var ecuSessionsOpen: Set<String> = []
    private var lastBusRequest: ContinuousClock.Instant = .now
    private var consecutiveFailures = 0

    // Bus lock (FIFO)
    private var busBusy = false
    private var monitorActive = false
    private var busWaiters: [CheckedContinuation<Void, Never>] = []

    // Background loops
    private var pollTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var transportWatchTask: Task<Void, Never>?

    public init(transport: OBDTransport, profile: VehicleProfile, log: TrafficLog = TrafficLog()) throws {
        self.transport = transport
        self.log = log
        self.channel = ELMCommandChannel(transport: transport, log: log)
        self.profile = profile
        try Self.compile(profile, into: &compiledSignals, derived: &compiledDerived)
    }

    // MARK: Subscriptions

    public func stateUpdates() -> AsyncStream<State> {
        let s = stateBroadcaster.subscribe()
        stateBroadcaster.yield(state)
        return s
    }

    public func samples() -> AsyncStream<SignalSample> { sampleBroadcaster.subscribe() }

    // MARK: Connect / disconnect

    @discardableResult
    public func connect() async throws -> ConnectionReport {
        stopBackgroundLoops()
        setState(.connectingTransport)
        do {
            try await transport.connect()
            await channel.start()
            watchTransport()
            let report = try await withBusLock { try await self.initializeAdapterAndBus() }
            self.report = report
            setState(.ready)
            startKeepAlive()
            return report
        } catch {
            setState(.failed("\(error)"))
            // The adapter is fine when only the vehicle did not answer: keep the link so the
            // Raw Terminal and the K-Line probe can still talk to it.
            if case SessionError.noVariantConnected = error {} else {
                await channel.stop()
                await transport.disconnect()
            }
            throw error
        }
    }

    public func disconnect() async {
        stopBackgroundLoops()
        transportWatchTask?.cancel()
        transportWatchTask = nil
        if busSessionValid {
            _ = try? await channel.send("ATPC", timeout: .seconds(1))   // politely close the bus
        }
        await channel.stop()
        await transport.disconnect()
        busSessionValid = false
        settings = ELMSettings()
        setState(.disconnected)
    }

    /// Swap the vehicle profile on a live adapter (no transport reconnect).
    public func switchProfile(_ newProfile: VehicleProfile) async throws -> ConnectionReport {
        var signals: [String: [(VehicleProfile.Signal, Formula)]] = [:]
        var derived: [(VehicleProfile.Signal, Formula)] = []
        try Self.compile(newProfile, into: &signals, derived: &derived)
        stopBackgroundLoops()
        profile = newProfile
        compiledSignals = signals
        compiledDerived = derived
        winningVariant = nil
        latest.removeAll()
        let report = try await withBusLock { try await self.initializeAdapterAndBus() }
        self.report = report
        setState(.ready)
        startKeepAlive()
        return report
    }

    /// Swap in a profile that only adds or removes requests and signals (the vehicle brain):
    /// no adapter or bus re-initialisation. Restart polling afterwards.
    public func updateSignals(_ newProfile: VehicleProfile) throws {
        var signals: [String: [(VehicleProfile.Signal, Formula)]] = [:]
        var derived: [(VehicleProfile.Signal, Formula)] = []
        try Self.compile(newProfile, into: &signals, derived: &derived)
        profile = newProfile
        compiledSignals = signals
        compiledDerived = derived
    }

    // MARK: Initialisation state machine

    private func initializeAdapterAndBus() async throws -> ConnectionReport {
        busSessionValid = false
        activeECU = nil
        ecuSessionsOpen.removeAll()

        // 1. Reset (retry once: the first byte may only have interrupted a stale ATMA).
        setState(.resettingAdapter)
        let reset = profile.adapter?.reset ?? .init("ATZ", expect: "ELM", timeoutMs: 3000, delayAfterMs: 300)
        capabilities = AdapterCapabilities()   // forget probes from a previous adapter
        do {
            _ = try await run(reset)
        } catch where !Self.isLinkLoss(error) {
            // Clones can take several seconds to reboot, or the first byte only stopped a stale ATMA.
            await log.record(.event, "reset failed (\(error)), retrying with a longer timeout")
            try await Task.sleep(for: .milliseconds(500))
            var slow = reset
            slow.timeoutMs = max(reset.timeoutMs ?? 3000, 6000)
            _ = try await run(slow)
        }

        // 2. Identify the adapter and probe its real command set (clones lie in ATI).
        setState(.configuringAdapter)
        capabilities = try await AdapterProfiler().profile(using: executor)
        await channel.configure(minCommandGap: capabilities.quirks.minCommandGap,
                                extraTimeout: capabilities.quirks.extraTimeout)

        // 3. Adapter configuration from the profile (unsupported commands are skipped or substituted).
        let defaults: [VehicleProfile.Command] = [.init("ATE0", expect: "OK"), .init("ATL0", expect: "OK"),
                                                   .init("ATS1", expect: "OK"), .init("ATH1", expect: "OK")]
        for cmd in profile.adapter?.commands ?? defaults {
            _ = try await run(cmd)
        }

        // 4. Bus variants: learned auto-probe winner, then last winner, then profile order.
        var order: [Int?] = Array(profile.connection.variants.indices)
        if let w = winningVariant, let pos = order.firstIndex(of: w) { order.insert(order.remove(at: pos), at: 0) }
        if learnedVariant != nil { order.insert(nil, at: 0) }

        var failures: [String] = []
        for (attempt, index) in order.enumerated() {
            guard let variant = index.map({ profile.connection.variants[$0] }) ?? learnedVariant else { continue }
            setState(.initializingBus(variant: variant.name, index: index ?? -1))
            await log.record(.event, "trying variant \(index ?? -1): \(variant.name)")
            if attempt > 0 {
                _ = try? await channel.send("ATPC", timeout: .seconds(1))
                settings.apply("ATPC")
            }
            do {
                let report = try await connectVariant(variant)
                if let index { winningVariant = index }
                busSessionValid = true
                consecutiveFailures = 0
                lastBusRequest = .now
                await log.record(.event, "bus ready via '\(variant.name)' (protocol \(report.protocolNumber): \(report.protocolDescription))")
                return report
            } catch where Self.isLinkLoss(error) {
                throw error
            } catch {
                failures.append("• \(variant.name): \(error)")
                await log.record(.event, "variant failed: \(error)")
            }
        }

        // 5. Toyota / legacy K-Line: fall back to the full auto-probe matrix.
        if let probeConfig = profile.kLineProbe ?? (profile.family == .toyotaMOBD ? KLineProbeConfig() : nil) {
            setState(.initializingBus(variant: "K-Line auto-probe", index: -1))
            if let report = try await runKLineProbeLocked(probeConfig, progress: { _ in }) {
                return report
            }
            failures.append("• K-Line auto-probe: no combination answered \(probeConfig.probeRequest)")
        }
        if capabilities.quirks.skipBaud9600,
           profile.connection.variants.contains(where: { v in v.setup.contains { ELMSettings.normalize($0.cmd) == "ATIB96" } }) {
            failures.insert("• Your adapter (\(capabilities.banner.isEmpty ? "unknown" : capabilities.banner)) cannot switch "
                            + "the K-Line to 9600 baud, which this vehicle needs. Use an adapter with a genuine ELM327 "
                            + "or STN chip (for example OBDLink CX).", at: 0)
        }
        throw SessionError.noVariantConnected(failures)
    }

    // MARK: Toyota K-Line auto-probe

    /// 1-click probe for the Raw Terminal: cycles ATSP 4/3/5 × baud × init address × header
    /// until `21 01` returns `61 01`, logging key bytes and raw replies via `progress`.
    /// On success the winner is remembered and the session is ready for polling.
    public func runKLineAutoProbe(config: KLineProbeConfig? = nil,
                                  progress: @escaping @Sendable (KLineProbeEvent) -> Void = { _ in }) async throws -> KLineProbeResult? {
        stopPolling()
        let cfg = config ?? profile.kLineProbe ?? KLineProbeConfig()
        return try await withBusLock {
            if self.capabilities.banner.isEmpty {
                self.capabilities = try await AdapterProfiler().profile(using: self.executor)
                await self.channel.configure(minCommandGap: self.capabilities.quirks.minCommandGap,
                                             extraTimeout: self.capabilities.quirks.extraTimeout)
            }
            _ = try await self.run(.init("ATH1", expect: "OK"))
            let previous = self.learnedVariant
            guard let report = try await self.runKLineProbeLocked(cfg, progress: progress) else {
                self.learnedVariant = previous
                return nil
            }
            self.report = report
            self.setState(.ready)
            self.startKeepAlive()
            return self.lastProbeResult
        }
    }

    private var lastProbeResult: KLineProbeResult?

    private func runKLineProbeLocked(_ cfg: KLineProbeConfig,
                                     progress: @Sendable (KLineProbeEvent) -> Void) async throws -> ConnectionReport? {
        let initializer = ToyotaKLineInitializer(config: cfg, capabilities: capabilities)
        guard let result = try await initializer.run(using: executor, progress: progress) else { return nil }
        lastProbeResult = result
        learnedVariant = result.asVariant(responseTimeout: cfg.responseTimeout)
        lastKeyBytes = result.keyBytes
        bus = .kLine
        busSessionValid = true
        consecutiveFailures = 0
        lastBusRequest = .now
        return ConnectionReport(adapter: capabilities, variantName: learnedVariant?.name ?? "\(result.attempt)",
                                protocolNumber: result.attempt.protocolNumber,
                                protocolDescription: "K-Line \(result.attempt)", bus: .kLine,
                                keyBytes: result.keyBytes)
    }

    private func connectVariant(_ variant: VehicleProfile.Variant) async throws -> ConnectionReport {
        for cmd in variant.setup { _ = try await run(cmd) }
        settings.protocolNumber = variant.protocol
        bus = BusKind(elmProtocol: variant.protocol)

        var keyBytes: KeyBytes?
        if let busInit = variant.busInit {
            // ATSI / ATFI: 5-baud init takes ~2 s for the address byte alone, plus W1-W4 and key bytes.
            var cmd = busInit
            if cmd.timeoutMs == nil { cmd.timeoutMs = 12_000 }
            _ = try await run(cmd)
            if bus == .kLine, capabilities.supports(.keyBytes) {
                let kw = try await run(.init("ATKW", timeoutMs: 1000, optional: true))
                keyBytes = KeyBytes.parse((kw.info + kw.dataLines).joined(separator: " "))
                if let keyBytes { await log.record(.event, "key bytes \(keyBytes)") }
            }
        }

        for cmd in variant.postInit ?? [] {
            if Hex.bytes(cmd.cmd) != nil && !cmd.cmd.uppercased().hasPrefix("AT") {
                _ = try await busRequestRaw(cmd.cmd, timeout: .milliseconds(cmd.timeoutMs ?? 2000))
            } else {
                _ = try await run(cmd)
            }
        }

        if let probe = variant.probe {
            if let req = profile.request(id: probe) {
                _ = try await performRequest(req, timeoutOverride: req.timeoutMs.map { .milliseconds($0) } ?? .seconds(10))
            } else {
                let reply = try await busRequestRaw(probe, timeout: .seconds(10))
                guard !reply.dataLines.isEmpty else {
                    throw SessionError.commandFailed(command: probe, reply: reply.status?.description ?? reply.text)
                }
            }
        }

        // Auto-search (ATSP0) only knows the real protocol after the first request.
        var number = variant.protocol
        if variant.protocol == "0" {
            let dpn = try await run(.init("ATDPN", timeoutMs: 1000))
            number = dpn.info.first ?? dpn.dataLines.first ?? "0"
            if number.count == 2, number.hasPrefix("A") { number.removeFirst() }
            bus = BusKind(elmProtocol: number)
            settings.protocolNumber = number
        }
        let dp = try? await run(.init("ATDP", timeoutMs: 1000, optional: true))

        if profile.keepAlive?.mode == .adapter, let msg = profile.keepAlive?.adapterWakeupMessage {
            _ = try await run(.init("ATWM " + msg, expect: "OK"))
            _ = try await run(.init("ATSW " + (profile.keepAlive?.adapterWakeupPeriod ?? "92"), expect: "OK"))
        }

        return ConnectionReport(adapter: capabilities, variantName: variant.name, protocolNumber: number,
                                protocolDescription: dp.map { ($0.info + $0.dataLines).joined(separator: " ") } ?? "",
                                bus: bus, keyBytes: keyBytes ?? lastKeyBytes)
    }

    // MARK: Command primitives (caller holds the bus lock)

    /// Runs a profile command: sends, tracks settings, validates `expect`, honours `optional`.
    @discardableResult
    private func run(_ cmd: VehicleProfile.Command) async throws -> ELMReply {
        // Clone handling: never send a command the adapter is known to reject.
        if let feature = Self.feature(for: cmd.cmd), capabilities.unsupported.contains(feature) {
            return try await substitute(cmd, missing: feature)
        }
        let timeout: Duration = .milliseconds(cmd.timeoutMs ?? 1500)
        let raw: ELMRawReply
        do {
            raw = try await channel.send(cmd.cmd, timeout: timeout)
        } catch let e as ChannelError where cmd.optional == true && e != .transportClosed {
            await log.record(.event, "optional '\(cmd.cmd)' skipped: \(e)")
            return ELMReply(lines: [])
        }
        let reply = ELMReply(raw)
        let effect = settings.apply(cmd.cmd)
        if effect == .busInvalidated { busSessionValid = false }

        let failed: Bool = {
            if let s = reply.status, s != .noData || cmd.expect != nil { return true }
            if let expect = cmd.expect, !raw.text.uppercased().contains(expect.uppercased()) { return true }
            return false
        }()

        if failed, reply.status == .unknownCommand, let feature = Self.feature(for: cmd.cmd) {
            // Discovered at runtime (clones sometimes pass the probe but reject real arguments).
            capabilities.unsupported.insert(feature)
            capabilities.supported.remove(feature)
            return try await substitute(cmd, missing: feature)
        }
        if failed {
            if cmd.optional == true {
                await log.record(.event, "optional '\(cmd.cmd)' not accepted: \(raw.lines.joined(separator: " "))")
            } else {
                throw SessionError.commandFailed(command: cmd.cmd, reply: raw.lines.joined(separator: " "))
            }
        }
        if let delay = cmd.delayAfterMs, delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        return reply
    }

    /// Fallback for a command the adapter lacks. Settings are still mirrored so the
    /// engine does not retry the command on every ECU switch.
    private func substitute(_ cmd: VehicleProfile.Command, missing feature: AdapterCapabilities.Feature) async throws -> ELMReply {
        settings.apply(cmd.cmd)
        switch feature {
        case .canReceiveAddress where capabilities.supports(.canFilterMask):
            // Older filter/mask pair does the same job: accept exactly this id.
            let id = String(ELMSettings.normalize(cmd.cmd).dropFirst(5))
            let mask = id.count > 3 ? "1FFFFFFF" : "7FF"
            if !id.isEmpty {
                _ = try await channel.send("ATCF " + id, timeout: .seconds(1))
                _ = try await channel.send("ATCM " + mask, timeout: .seconds(1))
            }
            await log.record(.event, "\(cmd.cmd) unsupported: using ATCF/ATCM")
        case .canReceiveAddress:
            await log.record(.event, "\(cmd.cmd) unsupported: filtering ECU replies in software")
        case .isoBaud9600:
            await log.record(.event, "\(cmd.cmd) unsupported: adapter stays at 10400 baud (Toyota 9600-baud ECUs may not answer)")
        case .slowInitCommand:
            await log.record(.event, "\(cmd.cmd) unsupported: bus will initialise implicitly on the first request")
        default:
            await log.record(.event, "\(cmd.cmd) unsupported by this adapter: skipped")
        }
        return ELMReply(lines: ["OK"])
    }

    /// Maps a command to the capability that governs it.
    static func feature(for command: String) -> AdapterCapabilities.Feature? {
        let c = ELMSettings.normalize(command)
        typealias F = AdapterCapabilities.Feature
        let table: [(String, F)] = [
            ("ATIB", .isoBaud9600), ("ATIIA", .slowInitAddress), ("ATKW0", .keyWordCheckOff),
            ("ATKW1", .keyWordCheckOff), ("ATSW", .wakeupInterval), ("ATWM", .wakeupMessage),
            ("ATSI", .slowInitCommand), ("ATFI", .slowInitCommand),
            ("ATCRA", .canReceiveAddress), ("ATCF", .canFilterMask), ("ATCM", .canFilterMask),
            ("ATFCSH", .flowControlHeader), ("ATFCSD", .flowControlData), ("ATFCSM", .flowControlMode),
            ("ATCAF", .canAutoFormat), ("ATAT", .adaptiveTiming), ("ATS0", .spacesOff),
            ("ATPC", .protocolClose), ("ATDPN", .describeProtocolNumber), ("ATRV", .readVoltage),
        ]
        if c == "ATKW" { return .keyBytes }
        if c.hasPrefix("ATCFC") { return nil }   // CAN flow control on/off, not the ATCF filter
        return table.first { c.hasPrefix($0.0) }?.1
    }

    // MARK: Executor bridge (used by AdapterProfiler / ToyotaKLineInitializer; caller holds the bus lock)

    private var executor: SessionExecutor { SessionExecutor(manager: self) }

    func executorAT(_ command: String, timeout: Duration) async throws -> ELMReply {
        let raw = try await channel.send(command, timeout: timeout)
        let effect = settings.apply(command)
        if effect == .busInvalidated { busSessionValid = false }
        if ELMSettings.normalize(command).hasPrefix("ATSP") {
            bus = BusKind(elmProtocol: settings.protocolNumber ?? "0")
        }
        return ELMReply(raw)
    }

    func executorRequest(_ hex: String, timeout: Duration) async throws -> ELMReply {
        try await busRequestRaw(hex, timeout: timeout)
    }

    /// Sends a hex request on the bus, honouring the inter-request gap (K-Line P3min).
    private func busRequestRaw(_ hex: String, timeout: Duration) async throws -> ELMReply {
        // ISO 14230 headers carry the data length in the format byte (82 = 2 bytes follow).
        // Some adapters send it unchanged, and the ECU then ignores any request of another
        // length (a 2003 1HD-FTE answered 2-byte 01 xx on 82 13 F0 but not 1-byte 03).
        if bus == .kLine, let h = settings.header, let n = Hex.bytes(hex)?.count,
           let fixed = Self.kwpHeader(h, forDataLength: n) {
            _ = try await run(.init("ATSH " + fixed, expect: "OK"))
        }
        let gap = profile.resolvedTiming.interRequestDelay
        let since = ContinuousClock.now - lastBusRequest
        if since < gap { try await Task.sleep(for: gap - since) }
        let raw = try await channel.send(hex, timeout: timeout)
        lastBusRequest = .now
        return ELMReply(raw)
    }

    /// Points the adapter at an ECU, sending only what differs from the cached settings.
    private func selectECU(_ ecu: VehicleProfile.ECU?) async throws {
        guard let ecu else { return }
        let header = ELMSettings.normalize(ecu.header)
        if settings.header != header {
            try await run(.init("ATSH " + ecu.header, expect: "OK"))
        }
        if bus.isCAN {
            if let rx = ecu.receiveFilter {
                if settings.receiveFilter != ELMSettings.normalize(rx) {
                    try await run(.init("ATCRA " + rx, expect: "OK"))
                }
            } else if settings.receiveFilter != nil {
                try await run(.init("ATAR", expect: "OK"))
            }
            if let fc = ecu.flowControl {
                if let h = fc.header, settings.fcHeader != ELMSettings.normalize(h) {
                    try await run(.init("ATFCSH " + h, expect: "OK", optional: true))
                }
                if let d = fc.data, settings.fcData != ELMSettings.normalize(d) {
                    try await run(.init("ATFCSD " + d, expect: "OK", optional: true))
                }
                if let m = fc.mode, settings.fcMode != m {
                    try await run(.init("ATFCSM \(m)", expect: "OK", optional: true))
                }
            }
        }
        if activeECU != ecu.id { activeECU = ecu.id }
        if let session = ecu.session, !ecuSessionsOpen.contains(ecu.id) {
            let reply = try await busRequestRaw(session, timeout: profile.resolvedTiming.defaultTimeout)
            let messages = parseMessages(reply)
            let req = Hex.bytes(session) ?? []
            if case .success = ResponseMatcher.match(request: req, echoBytes: 1, messages: messages) {
                ecuSessionsOpen.insert(ecu.id)
            } else {
                await log.record(.event, "session '\(session)' for \(ecu.id) not confirmed")
            }
        }
    }

    func parseMessages(_ reply: ELMReply) -> [ECUMessage] {
        var issues: [String] = []
        let msgs = FrameParser.messages(from: reply.dataLines, bus: bus, headersOn: settings.headersOn, issues: &issues)
        if !issues.isEmpty {
            let log = self.log
            Task { for i in issues { await log.record(.event, i) } }
        }
        return msgs
    }

    /// Full request cycle: ECU select → send → frame/ISO-TP parse → match → retry on
    /// busy / response-pending / lost session.
    private func performRequest(_ req: VehicleProfile.Request, timeoutOverride: Duration? = nil,
                                explicitECU: VehicleProfile.ECU? = nil) async throws -> ResponseMatcher.Match {
        let ecu = explicitECU ?? profile.ecu(id: req.ecu)
        let timeout = timeoutOverride ?? req.timeoutMs.map { .milliseconds($0) } ?? profile.resolvedTiming.defaultTimeout

        var attempt = 0
        while true {
            attempt += 1
            try await selectECU(ecu)
            let reply = try await busRequestRaw(req.command, timeout: timeout)
            if let status = reply.status, reply.dataLines.isEmpty {
                if status.requiresBusReinit { busSessionValid = false }
                throw SessionError.decode(requestID: req.id, .adapter(status))
            }
            var messages = parseMessages(reply)
            if let rx = ecu?.receiveFilter {
                // Clones without ATCRA hear every ECU; physical addressing usually suffices,
                // but filter strictly by the expected response id anyway.
                let id = ELMSettings.normalize(rx)
                let own = messages.filter { $0.source == id }
                if !own.isEmpty || capabilities.quirks.softwareCANFilter { messages = own }
            }
            let result = ResponseMatcher.match(request: req.commandBytes, echoBytes: req.resolvedEchoBytes,
                                               messages: messages, preferredSource: ecu?.receiveFilter)
            switch result {
            case .success(let m):
                if let min = req.minLength, m.data.count < min {
                    throw SessionError.decode(requestID: req.id, .tooShort(expected: min, got: m.data.count))
                }
                return m
            case .failure(.negative(let nrc)) where attempt < 4:
                if nrc.isResponsePending || nrc.isBusy {
                    try await Task.sleep(for: .milliseconds(nrc.isBusy ? 100 : 250))
                    continue
                }
                if nrc.code == 0x7E || nrc.code == 0x7F, let ecu, ecu.session != nil {
                    ecuSessionsOpen.remove(ecu.id)   // session timed out (S3), reopen and retry
                    continue
                }
                throw SessionError.decode(requestID: req.id, .negative(nrc))
            case .failure(let e):
                throw SessionError.decode(requestID: req.id, e)
            }
        }
    }

    // MARK: Signal decoding

    /// Lowest idle manifold pressure seen this connection: ambient pressure for boost.
    private var ambientKPa: Double?
    public static let ambientSignalID = "ambient_pressure"

    private func learnAmbientPressure(from samples: [SignalSample], at now: Date) -> SignalSample? {
        guard let cfg = profile.ambientPressure,
              let map = samples.first(where: { $0.signalID == cfg.source }), map.value > 50 else { return nil }
        if let rpm = latest["engine_rpm"]?.value, rpm >= (cfg.idleBelowRpm ?? 1000) {
            return nil
        }
        // The lowest idle reading wins: intake depression at idle is under 1 kPa on a diesel,
        // and a stray high reading (revving before rpm was polled) never sticks.
        ambientKPa = min(ambientKPa ?? map.value, map.value)
        return SignalSample(signalID: Self.ambientSignalID, name: "Ambient Pressure", value: ambientKPa!,
                            unit: "kPa", decimals: 0, verified: false, requestID: nil, timestamp: now)
    }

    private func decodeSignals(_ req: VehicleProfile.Request, _ match: ResponseMatcher.Match) -> [SignalSample] {
        let now = Date()
        var out: [SignalSample] = []
        for (sig, formula) in compiledSignals[req.id] ?? [] {
            do {
                let v = try formula.evaluate(bytes: match.data)
                out.append(SignalSample(signalID: sig.id, name: sig.name, value: v, unit: sig.unit,
                                        decimals: sig.decimals ?? 1, verified: sig.verified ?? false,
                                        requestID: req.id, timestamp: now))
            } catch {
                let log = self.log
                Task { await log.record(.event, "\(sig.id): \(error)") }
            }
        }
        for s in out { latest[s.signalID] = s }
        if let amb = learnAmbientPressure(from: out, at: now) {
            latest[amb.signalID] = amb
            out.append(amb)
        }

        // Derived signals that depend on anything just updated.
        let updated = Set(out.map(\.signalID))
        let named = latest.mapValues(\.value)
        for (sig, formula) in compiledDerived where !formula.referencedSignals.isDisjoint(with: updated) {
            if let v = try? formula.evaluate(bytes: [], named: named) {
                let s = SignalSample(signalID: sig.id, name: sig.name, value: v, unit: sig.unit,
                                     decimals: sig.decimals ?? 1, verified: sig.verified ?? false,
                                     requestID: nil, timestamp: now)
                latest[s.signalID] = s
                out.append(s)
            }
        }
        return out
    }

    private static func compile(_ p: VehicleProfile,
                                into signals: inout [String: [(VehicleProfile.Signal, Formula)]],
                                derived: inout [(VehicleProfile.Signal, Formula)]) throws {
        for req in p.requests {
            signals[req.id] = try (req.signals ?? []).map { sig in
                do { return (sig, try Formula(sig.formula)) }
                catch let e as FormulaError { throw SessionError.invalidFormula(signal: sig.id, e) }
            }
        }
        derived = try (p.derived ?? []).map { sig in
            do { return (sig, try Formula(sig.formula)) }
            catch let e as FormulaError { throw SessionError.invalidFormula(signal: sig.id, e) }
        }
    }

    // MARK: Public operations

    /// One-shot read of a profile request; returns decoded samples (also broadcast).
    public func read(requestID: String) async throws -> [SignalSample] {
        guard let req = profile.request(id: requestID) else { throw SessionError.unknownRequest(requestID) }
        let samples = try await withBusLock {
            try await self.ensureBusSession()
            let m = try await self.performRequest(req)
            return self.decodeSignals(req, m)
        }
        samples.forEach(sampleBroadcaster.yield)
        return samples
    }

    /// Vehicle brain learn mode: one read of a request that is not (yet) in the profile.
    /// Only read-only services are sent. The previous header and receive filter are restored
    /// afterwards, so polling of the profile's own requests is not redirected.
    public func learnRead(_ req: VehicleProfile.Request, ecu: VehicleProfile.ECU?) async throws -> ResponseMatcher.Match {
        guard BrainSafety.isReadOnly(req.commandBytes) else {
            throw SessionError.unsupportedOperation("Learn mode only sends read requests (services 01, 02, 09, 21, 22, 1A).")
        }
        return try await withBusLock {
            try await self.ensureBusSession()
            let oldHeader = self.settings.header, oldRx = self.settings.receiveFilter, oldActive = self.activeECU
            let oldFCMode = self.settings.fcMode
            if ecu != nil, oldHeader == nil, !self.bus.isCAN {
                throw SessionError.unsupportedOperation("On this bus learn mode can only use the current header.")
            }
            defer { self.activeECU = oldActive }
            let result: Result<ResponseMatcher.Match, Error>
            do { result = .success(try await self.performRequest(req, explicitECU: ecu)) } catch { result = .failure(error) }
            if ecu != nil {
                if self.settings.header != oldHeader {
                    let h = oldHeader ?? (self.bus == .can29 ? "18DB33F1" : "7DF")
                    _ = try? await self.run(.init("ATSH " + h, expect: "OK"))
                }
                if self.bus.isCAN, self.settings.receiveFilter != oldRx {
                    _ = try? await self.run(oldRx.map { .init("ATCRA " + $0, expect: "OK") } ?? .init("ATAR", expect: "OK"))
                }
                if self.bus.isCAN, self.settings.fcMode != oldFCMode {
                    // Back to the adapter's automatic flow control (header = reply id - 8).
                    _ = try? await self.run(.init("ATFCSM \(oldFCMode ?? 0)", expect: "OK", optional: true))
                }
            }
            return try result.get()
        }
    }

    /// Raw Terminal: sends exactly what the user typed. AT commands that change
    /// adapter/bus state are tracked so the engine re-initialises before the next poll.
    public func sendRaw(_ command: String, timeout: Duration = .seconds(5)) async throws -> ELMReply {
        try await withBusLock {
            let raw = try await self.channel.send(command, timeout: timeout)
            switch self.settings.apply(command) {
            case .adapterReset:
                self.busSessionValid = false
                self.activeECU = nil
                self.ecuSessionsOpen.removeAll()
            case .busInvalidated:
                self.busSessionValid = false
            case .none:
                break
            }
            if !ELMSettings.normalize(command).hasPrefix("AT") && !ELMSettings.normalize(command).hasPrefix("ST") {
                self.lastBusRequest = .now
            }
            return ELMReply(raw)
        }
    }

    /// Generic request for services that are not profile signals (VIN, readiness,
    /// freeze frame, Mode 06 ...). Returns every ECU message in the reply.
    public func query(_ hex: String, ecuID: String? = nil, timeout: Duration? = nil) async throws -> [ECUMessage] {
        try await withBusLock {
            try await self.ensureBusSession()
            try await self.selectECU(self.profile.ecu(id: ecuID))
            let reply = try await self.busRequestRaw(hex, timeout: timeout ?? self.profile.resolvedTiming.defaultTimeout)
            if let status = reply.status, reply.dataLines.isEmpty {
                if status.requiresBusReinit { self.busSessionValid = false }
                throw SessionError.decode(requestID: hex, .adapter(status))
            }
            return self.parseMessages(reply)
        }
    }

    /// Link-layer family of the active session (Mode 03 framing differs on CAN).
    public var busKind: BusKind { bus }

    /// Decode helper for the Raw Terminal / sniffer view.
    public func frames(of reply: ELMReply) -> [ECUMessage] { parseMessages(reply) }

    /// Starts ATMA (or another monitor command). Stop polling first; the bus lock is held until `stopMonitor()`.
    public func startMonitor(_ command: String = "ATMA") async throws -> AsyncStream<String> {
        guard !monitorActive else { throw SessionError.unsupportedOperation("Monitor already running") }
        stopPolling()
        await acquireBus()
        do {
            let stream = try await channel.startMonitor(command)
            monitorActive = true
            return stream
        } catch {
            releaseBus()
            throw error
        }
    }

    /// Ends the monitor and releases the bus. Safe to call more than once, and required even when
    /// the adapter ended the monitor itself (`?`, BUFFER FULL): until then the bus stays locked.
    public func stopMonitor() async {
        guard monitorActive else { return }
        monitorActive = false
        await channel.stopMonitor()
        // A K-Line ECU drops the session after P3 without a request (no keep-alive ran while
        // monitoring), and ATMA may have changed the adapter's search state: re-initialise.
        if bus == .kLine || bus == .unknown { busSessionValid = false }
        releaseBus()
    }

    public func readDTCs(pending: Bool = false) async throws -> [DiagnosticTroubleCode] {
        let ops = (pending ? profile.dtc?.readPending : profile.dtc?.read) ?? []
        guard !ops.isEmpty else { throw SessionError.unsupportedOperation("Profile defines no DTC read") }

        return try await withBusLock {
            try await self.ensureBusSession()
            var codes: [DiagnosticTroubleCode] = []
            var lastError: Error?
            var allUnsupported = true
            // Operations for the same ECU are alternatives: first one that works wins.
            for ecuKey in Self.orderedUnique(ops.map { $0.ecu ?? "" }) {
                for op in ops where (op.ecu ?? "") == ecuKey {
                    do {
                        let found = try await self.performDTCOperation(op)
                        codes.append(contentsOf: found)
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                        if let e = error as? SessionError, Self.isUnsupportedReply(e) {} else { allUnsupported = false }
                    }
                }
            }
            if codes.isEmpty, lastError != nil, allUnsupported {
                throw SessionError.unsupportedOperation(
                    "The engine computer did not answer any trouble-code request ("
                    + ops.map(\.command).joined(separator: ", ")
                    + "). It is connected, but this engine computer does not answer these standard requests. "
                    + "Dealer-level scan tools may use the manufacturer's own commands; until those are known, "
                    + "read the check-engine-light blink codes (bridge TC and CG, or TE1 and E1) instead.")
            }
            if codes.isEmpty, let lastError { throw lastError }
            return codes
        }
    }

    public func clearDTCs() async throws {
        let ops = profile.dtc?.clear ?? []
        guard !ops.isEmpty else { throw SessionError.unsupportedOperation("Profile defines no DTC clear") }
        try await withBusLock {
            try await self.ensureBusSession()
            // Alternatives per ECU: first operation that gets a positive reply wins.
            for ecuKey in Self.orderedUnique(ops.map { $0.ecu ?? "" }) {
                var lastError: Error?
                for op in ops where (op.ecu ?? "") == ecuKey {
                    do { _ = try await self.performDTCOperation(op); lastError = nil; break }
                    catch { lastError = error }
                }
                if let lastError { throw lastError }
            }
        }
    }

    private func performDTCOperation(_ op: VehicleProfile.DTCOperation) async throws -> [DiagnosticTroubleCode] {
        try await selectECU(profile.ecu(id: op.ecu))
        let reply = try await busRequestRaw(op.command, timeout: .seconds(5))
        let req = Hex.bytes(op.command) ?? []
        guard let sid = req.first else { return [] }
        let messages = parseMessages(reply)

        if let nrcMsg = messages.first(where: { $0.payload.count >= 3 && $0.payload[0] == 0x7F && $0.payload[1] == sid }),
           !messages.contains(where: { $0.payload.first == sid &+ 0x40 }) {
            throw SessionError.decode(requestID: op.command, .negative(NegativeResponse(service: sid, code: nrcMsg.payload[2])))
        }
        let positives = messages.filter { $0.payload.first == sid &+ 0x40 }
        if positives.isEmpty {
            throw SessionError.decode(requestID: op.command, reply.status.map { .adapter($0) } ?? .noMatchingResponse)
        }
        return positives.flatMap {
            DTCDecoder.decode(op.format, payload: $0.payload, ecu: $0.source, canFraming: bus.isCAN)
        }
    }

    // MARK: Polling

    /// Starts the poll loop for the given request ids (default: every request with pollMs > 0).
    public func startPolling(_ requestIDs: [String]? = nil) {
        pollTask?.cancel()
        let reqs = (requestIDs?.compactMap { profile.request(id: $0) } ?? profile.requests)
            .filter { ($0.pollMs ?? 0) > 0 }
        guard !reqs.isEmpty else { return }
        setState(.polling)
        pollTask = Task { [weak self] in await self?.pollLoop(reqs) }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        if state == .polling { setState(.ready) }
    }

    private func pollLoop(_ requests: [VehicleProfile.Request]) async {
        var due: [String: ContinuousClock.Instant] = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, .now) })
        var answered = Set<String>()
        let byID = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, $0) })

        while !Task.isCancelled {
            let now = ContinuousClock.now
            // Prefer due requests on the ECU we are already talking to (avoids ATSH/ATCRA churn).
            let ready = due.filter { $0.value <= now }.map(\.key)
            let pick = ready.first { byID[$0]?.ecu == activeECU && activeECU != nil } ?? ready.min { due[$0]! < due[$1]! }
            guard let id = pick, let req = byID[id] else {
                if let next = due.values.min() { try? await Task.sleep(until: next, clock: .continuous) }
                continue
            }
            due[id] = now + .milliseconds(req.pollMs ?? 1000)

            do {
                let samples = try await withBusLock {
                    try await self.ensureBusSession()
                    let m = try await self.performRequest(req)
                    return self.decodeSignals(req, m)
                }
                consecutiveFailures = 0
                answered.insert(id)
                samples.forEach(sampleBroadcaster.yield)
            } catch is CancellationError {
                return
            } catch let error as SessionError where !answered.contains(id) && Self.isUnsupportedReply(error) {
                // Never answered and the ECU says "no such data": the vehicle does not support
                // this request. Drop it instead of treating it as a link failure.
                due[id] = nil
                await log.record(.event, "request \(id) not supported by the vehicle (\(error)); removed from polling")
                if due.isEmpty { return }
            } catch {
                consecutiveFailures += 1
                await log.record(.event, "poll \(req.id) failed (\(consecutiveFailures)): \(error)")
                if Self.isLinkLoss(error) {
                    if !(await recover()) { return }
                } else if !busSessionValid || consecutiveFailures >= profile.resolvedTiming.maxConsecutiveFailures {
                    busSessionValid = false
                    if !(await recover()) { return }
                }
            }
        }
    }

    /// Re-establishes the bus (and the transport if it dropped) with backoff.
    /// Returns false when all attempts failed (state becomes `.failed`).
    private func recover() async -> Bool {
        let backoff = profile.resolvedTiming.reinitBackoff
        for (i, delay) in backoff.enumerated() {
            setState(.recovering(attempt: i + 1))
            try? await Task.sleep(for: delay)
            if Task.isCancelled { return false }
            do {
                if !(await isChannelAlive()) {
                    try await transport.connect()
                    await channel.start()
                    watchTransport()
                }
                let report = try await withBusLock { try await self.initializeAdapterAndBus() }
                self.report = report
                consecutiveFailures = 0
                setState(pollTask == nil ? .ready : .polling)
                return true
            } catch {
                await log.record(.event, "recovery attempt \(i + 1) failed: \(error)")
            }
        }
        setState(.failed("Lost connection to the vehicle"))
        return false
    }

    private func isChannelAlive() async -> Bool {
        (try? await channel.send("ATI", timeout: .seconds(1))) != nil
    }

    /// Re-runs the bus init if the Raw Terminal (or an error) invalidated it.
    private func ensureBusSession() async throws {
        guard !busSessionValid else { return }
        await log.record(.event, "bus session invalid, re-initialising")
        report = try await initializeAdapterAndBus()
    }

    // MARK: Keep-alive

    /// App-driven keep-alive: if no bus request went out for `idleThresholdMs`,
    /// send the profile's keep-alive request. Polling traffic itself keeps the
    /// K-Line session open, so this only fires while polling is paused.
    private func startKeepAlive() {
        keepAliveTask?.cancel()
        guard let ka = profile.keepAlive, ka.mode == .app, let command = ka.command else { return }
        let interval = Duration.milliseconds(ka.intervalMs ?? 1000)
        let threshold = Duration.milliseconds(ka.idleThresholdMs ?? 2000)
        let acceptNoData = ka.acceptNoData ?? true

        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.keepAliveTick(command: command, threshold: threshold, acceptNoData: acceptNoData)
            }
        }
    }

    private func keepAliveTick(command: String, threshold: Duration, acceptNoData: Bool) async {
        guard busSessionValid, state == .ready || state == .polling, !busBusy else { return }
        guard ContinuousClock.now - lastBusRequest >= threshold else { return }
        do {
            try await withBusLock {
                // Re-check after acquiring: a poll may have just gone out.
                guard ContinuousClock.now - self.lastBusRequest >= threshold, self.busSessionValid else { return }
                let reply = try await self.busRequestRaw(command, timeout: .seconds(2))
                if let s = reply.status, reply.dataLines.isEmpty {
                    if s == .noData && acceptNoData { return }
                    if s.requiresBusReinit || s == .noData { self.busSessionValid = false }
                    throw SessionError.decode(requestID: "keepalive", .adapter(s))
                }
                // Any ECU reply (positive or 7F) proves the session is alive.
            }
        } catch {
            await log.record(.event, "keep-alive failed: \(error)")
            if !busSessionValid, pollTask == nil {
                _ = await recover()
            }
        }
    }

    // MARK: Transport watch

    private func watchTransport() {
        transportWatchTask?.cancel()
        let updates = transport.stateUpdates
        transportWatchTask = Task { [weak self] in
            for await s in updates {
                if case .disconnected(let reason) = s {
                    await self?.transportDropped(reason)
                }
            }
        }
    }

    private func transportDropped(_ reason: String?) async {
        await log.record(.event, "transport dropped: \(reason ?? "-")")
        busSessionValid = false
        settings = ELMSettings()
        // The poll loop notices via ChannelError.transportClosed and runs recovery.
        if pollTask == nil, state != .disconnected {
            setState(.failed("Adapter disconnected" + (reason.map { " (\($0))" } ?? "")))
        }
    }

    // MARK: Helpers

    private func stopBackgroundLoops() {
        pollTask?.cancel(); pollTask = nil
        keepAliveTask?.cancel(); keepAliveTask = nil
    }

    private func setState(_ s: State) {
        guard state != s else { return }
        state = s
        stateBroadcaster.yield(s)
        let log = self.log
        Task { await log.record(.event, "state \(s)") }
    }

    private func withBusLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquireBus()
        defer { releaseBus() }
        return try await body()
    }

    private func acquireBus() async {
        if !busBusy { busBusy = true; return }
        await withCheckedContinuation { busWaiters.append($0) }
    }

    private func releaseBus() {
        if busWaiters.isEmpty { busBusy = false } else { busWaiters.removeFirst().resume() }
    }

    /// The header with its KWP2000 format-byte length set to `n`, or nil when no change is
    /// needed: not an address-mode format byte (ISO 9141 "68 6A F1"), length 0 (the adapter
    /// fills it in), already right, or a request too long for the 6-bit field.
    static func kwpHeader(_ header: String, forDataLength n: Int) -> String? {
        guard let bytes = Hex.bytes(header), bytes.count == 3, (1...63).contains(n) else { return nil }
        let fmt = bytes[0]
        guard fmt & 0x80 != 0, fmt & 0x3F != 0, Int(fmt & 0x3F) != n else { return nil }
        return Hex.string([(fmt & 0xC0) | UInt8(n), bytes[1], bytes[2]])
    }

    static func isUnsupportedReply(_ error: SessionError) -> Bool {
        guard case .decode(_, let d) = error else { return false }
        switch d {
        case .adapter(.noData): return true
        case .negative(let n): return [0x11, 0x12, 0x31].contains(n.code)
        default: return false
        }
    }

    private static func isLinkLoss(_ error: Error) -> Bool {
        if let c = error as? ChannelError, c == .transportClosed || c == .notStarted { return true }
        return error is TransportError
    }

    private static func orderedUnique(_ xs: [String]) -> [String] {
        var seen = Set<String>()
        return xs.filter { seen.insert($0).inserted }
    }
}

/// Bridges `ELMExecutor` calls back into the actor (reentrant: the caller already holds the bus lock).
struct SessionExecutor: ELMExecutor {
    let manager: ELM327SessionManager

    func at(_ command: String, timeout: Duration) async throws -> ELMReply {
        try await manager.executorAT(command, timeout: timeout)
    }
    func request(_ hex: String, timeout: Duration) async throws -> ELMReply {
        try await manager.executorRequest(hex, timeout: timeout)
    }
    func messages(of reply: ELMReply) async -> [ECUMessage] {
        await manager.parseMessages(reply)
    }
    func note(_ text: String) async {
        await manager.log.record(.event, text)
    }
}
