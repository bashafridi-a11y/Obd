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

public struct AdapterInfo: Sendable, Equatable {
    public var identity: String = ""        // ATI   e.g. "ELM327 v1.5"
    public var stnIdentity: String?         // STI   e.g. "STN2120 r4.3" (nil for plain ELM)
    public var voltage: String?             // ATRV  e.g. "12.6V"
    public var unsupportedCommands: [String] = []

    public var isSTN: Bool { stnIdentity != nil }

    /// ELM Electronics never released a v1.5 firmware; "v1.5" identifies clone
    /// firmware (commonly on PIC18F25K80). Usually fine, but some K-Line/CAN
    /// fine-tuning commands may be missing, so we probe instead of assuming.
    public var isLikelyClone: Bool { !isSTN && identity.contains("v1.5") }
}

public struct ConnectionReport: Sendable, Equatable {
    public var adapter: AdapterInfo
    public var variantName: String
    public var protocolNumber: String
    public var protocolDescription: String
    public var bus: BusKind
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
    private var adapterInfo = AdapterInfo()
    private var bus: BusKind = .unknown
    private var busSessionValid = false
    private var winningVariant: Int?
    private var activeECU: String?
    private var ecuSessionsOpen: Set<String> = []
    private var lastBusRequest: ContinuousClock.Instant = .now
    private var consecutiveFailures = 0

    // Bus lock (FIFO)
    private var busBusy = false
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
            await channel.stop()
            await transport.disconnect()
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

    // MARK: Initialisation state machine

    private func initializeAdapterAndBus() async throws -> ConnectionReport {
        busSessionValid = false
        activeECU = nil
        ecuSessionsOpen.removeAll()

        // 1. Reset (retry once: the first byte may only have interrupted a stale ATMA).
        setState(.resettingAdapter)
        let reset = profile.adapter?.reset ?? .init("ATZ", expect: "ELM", timeoutMs: 3000, delayAfterMs: 300)
        do {
            _ = try await run(reset)
        } catch {
            await log.record(.event, "reset failed (\(error)), retrying")
            try await Task.sleep(for: .milliseconds(500))
            _ = try await run(reset)
        }

        // 2. Adapter configuration.
        setState(.configuringAdapter)
        let defaults: [VehicleProfile.Command] = [.init("ATE0", expect: "OK"), .init("ATL0", expect: "OK"),
                                                   .init("ATS1", expect: "OK"), .init("ATH1", expect: "OK")]
        for cmd in profile.adapter?.commands ?? defaults {
            _ = try await run(cmd)
        }
        adapterInfo = await probeAdapter()

        // 3. Bus variants, last winner first.
        var order = Array(profile.connection.variants.indices)
        if let w = winningVariant, let pos = order.firstIndex(of: w) { order.insert(order.remove(at: pos), at: 0) }

        var failures: [String] = []
        for (attempt, index) in order.enumerated() {
            let variant = profile.connection.variants[index]
            setState(.initializingBus(variant: variant.name, index: index))
            await log.record(.event, "trying variant \(index): \(variant.name)")
            if attempt > 0 {
                _ = try? await channel.send("ATPC", timeout: .seconds(1))
                settings.apply("ATPC")
            }
            do {
                let report = try await connectVariant(variant)
                winningVariant = index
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
        throw SessionError.noVariantConnected(failures)
    }

    private func connectVariant(_ variant: VehicleProfile.Variant) async throws -> ConnectionReport {
        for cmd in variant.setup { _ = try await run(cmd) }
        settings.protocolNumber = variant.protocol
        bus = BusKind(elmProtocol: variant.protocol)

        if let busInit = variant.busInit {
            // ATSI / ATFI: 5-baud init takes ~2 s for the address byte alone, plus W1-W4 and key bytes.
            var cmd = busInit
            if cmd.timeoutMs == nil { cmd.timeoutMs = 12_000 }
            _ = try await run(cmd)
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

        return ConnectionReport(adapter: adapterInfo, variantName: variant.name, protocolNumber: number,
                                protocolDescription: dp.map { ($0.info + $0.dataLines).joined(separator: " ") } ?? "",
                                bus: bus)
    }

    private func probeAdapter() async -> AdapterInfo {
        var info = AdapterInfo()
        if let r = try? await run(.init("ATI", timeoutMs: 1000, optional: true)) {
            info.identity = (r.info + r.dataLines).joined(separator: " ")
        }
        if let r = try? await channel.send("STI", timeout: .milliseconds(800)) {
            let reply = ELMReply(r)
            if reply.status == nil, let line = reply.info.first, !line.isEmpty { info.stnIdentity = line }
        }
        if let r = try? await run(.init("ATRV", timeoutMs: 1000, optional: true)) {
            info.voltage = (r.info + r.dataLines).first
        }
        info.unsupportedCommands = adapterInfo.unsupportedCommands
        return info
    }

    // MARK: Command primitives (caller holds the bus lock)

    /// Runs a profile command: sends, tracks settings, validates `expect`, honours `optional`.
    @discardableResult
    private func run(_ cmd: VehicleProfile.Command) async throws -> ELMReply {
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

        if failed {
            if cmd.optional == true {
                if reply.status == .unknownCommand { adapterInfo.unsupportedCommands.append(cmd.cmd) }
                await log.record(.event, "optional '\(cmd.cmd)' not accepted: \(raw.lines.joined(separator: " "))")
            } else {
                throw SessionError.commandFailed(command: cmd.cmd, reply: raw.lines.joined(separator: " "))
            }
        }
        if let delay = cmd.delayAfterMs, delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        return reply
    }

    /// Sends a hex request on the bus, honouring the inter-request gap (K-Line P3min).
    private func busRequestRaw(_ hex: String, timeout: Duration) async throws -> ELMReply {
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

    private func parseMessages(_ reply: ELMReply) -> [ECUMessage] {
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
    private func performRequest(_ req: VehicleProfile.Request, timeoutOverride: Duration? = nil) async throws -> ResponseMatcher.Match {
        let ecu = profile.ecu(id: req.ecu)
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
            let messages = parseMessages(reply)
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

    /// Decode helper for the Raw Terminal / sniffer view.
    public func frames(of reply: ELMReply) -> [ECUMessage] { parseMessages(reply) }

    /// Starts ATMA (or another monitor command). Stop polling first; the bus lock is held until `stopMonitor()`.
    public func startMonitor(_ command: String = "ATMA") async throws -> AsyncStream<String> {
        stopPolling()
        await acquireBus()
        do {
            return try await channel.startMonitor(command)
        } catch {
            releaseBus()
            throw error
        }
    }

    public func stopMonitor() async {
        await channel.stopMonitor()
        releaseBus()
    }

    public func readDTCs(pending: Bool = false) async throws -> [DiagnosticTroubleCode] {
        let ops = (pending ? profile.dtc?.readPending : profile.dtc?.read) ?? []
        guard !ops.isEmpty else { throw SessionError.unsupportedOperation("Profile defines no DTC read") }

        return try await withBusLock {
            try await self.ensureBusSession()
            var codes: [DiagnosticTroubleCode] = []
            var lastError: Error?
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
                    }
                }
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
            for op in ops { _ = try await self.performDTCOperation(op) }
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
                samples.forEach(sampleBroadcaster.yield)
            } catch is CancellationError {
                return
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
        if pollTask == nil, state != .disconnected { setState(.failed("Adapter disconnected")) }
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

    private static func isLinkLoss(_ error: Error) -> Bool {
        if let c = error as? ChannelError, c == .transportClosed || c == .notStarted { return true }
        return error is TransportError
    }

    private static func orderedUnique(_ xs: [String]) -> [String] {
        var seen = Set<String>()
        return xs.filter { seen.insert($0).inserted }
    }
}
