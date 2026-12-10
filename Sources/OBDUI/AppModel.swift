#if os(iOS)
import Foundation
import SwiftUI
import Combine
import OBDKit
#if canImport(UIKit)
import UIKit
#endif

/// User settings, persisted as JSON in UserDefaults.
public struct AppSettings: Codable, Equatable, Sendable {
    public enum Link: String, Codable, CaseIterable, Identifiable, Sendable {
        case wifi, ble
        public var id: String { rawValue }
        public var label: String { self == .wifi ? "Wi-Fi" : "Bluetooth LE" }
    }

    public var link: Link = .wifi
    public var host = "192.168.0.10"
    public var port: UInt16 = 35000
    public var bleID: UUID?
    public var bleName: String?
    public var profileID = "toyota-lc100-1hdfte-mobd"
    public var units: UnitSystem = .metric
    public var pressureInBar = true
    public var cylinders = 6
    public var fuelPricePerLitre: Double?
    public var hapticAlarms = true

    public init() {}

    public var converter: DisplayUnitConverter { DisplayUnitConverter(system: units, pressureInBar: pressureInBar) }
}

/// A gauge crossing its warning threshold; observed by the dashboard banner and CarPlay.
public struct WarningEvent: Equatable, Sendable {
    public let signalID: String
    public let name: String
    public let text: String
    public let date: Date
}

/// Single source of truth shared by the phone UI and the CarPlay scene.
@MainActor
public final class AppModel: ObservableObject {
    public static let shared = AppModel()

    // Settings / profiles
    @Published public var settings: AppSettings { didSet { if settings != oldValue { saveSettings() } } }
    @Published public private(set) var profiles: [VehicleProfile]

    // Connection
    @Published public private(set) var state: ELM327SessionManager.State = .disconnected
    @Published public private(set) var report: ConnectionReport?
    @Published public var lastError: String?
    @Published public private(set) var activity: String?

    // Dashboard
    @Published public private(set) var dashboard = DashboardState()
    @Published public internal(set) var specs: [String: GaugeSpec] = [:]
    @Published public var layout: DashboardLayout {
        didSet {
            guard layout != oldValue else { return }
            saveLayout()
            if layout.allSignalIDs != oldValue.allSignalIDs { restartPolling() }
        }
    }
    @Published public private(set) var lastWarning: WarningEvent?
    @Published public private(set) var warningHistory: [WarningEvent] = []
    @Published public private(set) var trip = TripComputer()
    /// GPS trip recording and Google Maps navigation.
    public let trips = TripController()

    // Diagnostics
    @Published public private(set) var dtcs: [DiagnosticTroubleCode] = []
    @Published public private(set) var pendingDTCs: [DiagnosticTroubleCode] = []
    @Published public private(set) var dtcsReadAt: Date?
    @Published public internal(set) var vehicleInfo: OBD2Services.VehicleInformation?
    @Published public private(set) var readiness: [OBD2Services.Readiness] = []
    @Published public private(set) var monitorTests: [OBD2Services.MonitorTestResult] = []

    // Vehicle brain (what the app has learned about this car)
    @Published public internal(set) var brain: VehicleBrain?
    let brainStore = BrainStore.default

    // Terminal / sniffer / probe
    @Published public var terminal = TerminalState()
    @Published public var sniffer = SnifferState(bus: .unknown)
    @Published public private(set) var isSniffing = false
    @Published public private(set) var probeLog: [String] = []
    @Published public private(set) var probeResult: String?
    @Published public private(set) var isProbing = false

    // BLE picker
    @Published public private(set) var bleCandidates: [BLEAdapterCandidate] = []
    @Published public private(set) var isScanning = false

    public let dtcLibrary = DTCLibrary.bundled()
    /// "Ask AI" mechanic assistant (phone only, never on CarPlay).
    public let ai: AIAssistantModel
    public let log = TrafficLog()
    public private(set) var session: ELM327SessionManager?

    private var sessionTasks: [Task<Void, Never>] = []
    private var sniffTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var pendingSamples: [SignalSample] = []
    private var flushScheduled = false
    private var sniffBuffer: [(String, Date)] = []
    private var sniffRecording: [String] = []
    let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.ai = AIAssistantModel(defaults: defaults)
        let loaded = (defaults.data(forKey: "settings")).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
        let profiles = ProfileStore.bundledProfiles().sorted { $0.name < $1.name }
        self.profiles = profiles
        self.settings = loaded
        let base = profiles.first { $0.id == loaded.profileID } ?? profiles.first
        let brain = base.flatMap { Self.loadBrain(profileID: $0.id, defaults: defaults, store: BrainStore.default) }
        self.brain = brain
        let p = base.map { brain?.applied(to: $0) ?? $0 }
        self.layout = p.map { Self.loadLayout($0, defaults: defaults) } ?? DashboardLayout(profileID: "", pages: [[]])
        if let p {
            settings.profileID = p.id
            specs = Dictionary(uniqueKeysWithValues: GaugeCatalog.specs(for: p).map { ($0.id, $0) })
        }
        trip.fuelPricePerLitre = loaded.fuelPricePerLitre
        trips.onRecordingChanged = { [weak self] in self?.restartPolling() }
    }

    /// Starts a GPS trip; engine data is added while connected (and can connect later).
    public func startTripRecording() {
        let v = profile?.name
        trips.start(vehicle: v)
    }

    // MARK: Derived

    /// The bundled profile as shipped.
    public var baseProfile: VehicleProfile? { profiles.first { $0.id == settings.profileID } }
    /// The profile with what the brain learned applied: only PIDs this car supports, plus learned signals.
    public var profile: VehicleProfile? { baseProfile.map { brain?.applied(to: $0) ?? $0 } }
    public var converter: DisplayUnitConverter { settings.converter }
    public var isConnected: Bool {
        switch state {
        case .ready, .polling, .recovering: return true
        default: return false
        }
    }
    public var isBusy: Bool {
        switch state {
        case .connectingTransport, .resettingAdapter, .configuringAdapter, .initializingBus: return true
        default: return activity != nil
        }
    }
    /// All gauge specs in catalogue order.
    public var allSpecs: [GaugeSpec] { profile.map(GaugeCatalog.specs(for:)) ?? [] }

    public func spec(_ id: String) -> GaugeSpec? {
        guard var s = specs[id] else { return nil }
        if let style = layout.styleOverrides[id] { s.style = style }
        return s
    }

    public func formatted(_ id: String) -> String {
        guard let s = specs[id], let r = dashboard.readings[id] else { return "—" }
        return converter.format(r.value, unit: s.unit, decimals: s.decimals)
    }

    // MARK: Profile

    public func selectProfile(_ id: String) {
        guard id != settings.profileID, profiles.contains(where: { $0.id == id }) else { return }
        settings.profileID = id
        brain = Self.loadBrain(profileID: id, defaults: defaults, store: brainStore)
        guard let p = profile else { return }
        specs = Dictionary(uniqueKeysWithValues: GaugeCatalog.specs(for: p).map { ($0.id, $0) })
        dashboard.clear()
        dtcs = []; pendingDTCs = []; vehicleInfo = nil; readiness = []; monitorTests = []
        layout = Self.loadLayout(p, defaults: defaults)
        guard let session else { return }
        Task {
            await perform("Switching profile") {
                self.report = try await session.switchProfile(p)
                self.restartPolling()
            }
        }
    }

    // MARK: Connection

    public func connect() async {
        guard let profile else { lastError = "No vehicle profile selected"; return }
        await disconnect()
        lastError = nil

        let transport: OBDTransport
        switch settings.link {
        case .wifi:
            transport = TCPTransport(host: settings.host, port: settings.port)
        case .ble:
            transport = BLETransport(target: settings.bleID.map { .identifier($0) } ?? .firstMatching)
        }

        let s: ELM327SessionManager
        do {
            s = try ELM327SessionManager(transport: transport, profile: profile, log: log)
        } catch {
            lastError = "\(error)"; return
        }
        session = s
        sniffer = SnifferState(bus: .unknown)
        // A locked screen suspends the app and iOS aborts the adapter socket (error 53),
        // which kills the slow K-Line init. Keep the screen on while a session is open.
        UIApplication.shared.isIdleTimerDisabled = true

        let states = await s.stateUpdates()
        let samples = await s.samples()
        sessionTasks = [
            Task { [weak self] in
                for await st in states { self?.state = st }
            },
            Task { [weak self] in
                for await sample in samples { self?.enqueue(sample) }
            },
        ]

        do {
            report = try await s.connect()
            sniffer = SnifferState(bus: await s.busKind)
            startPolling()
        } catch {
            lastError = "\(error)"
            if case SessionError.noVariantConnected = error {
                // Only the vehicle did not answer: keep the session, the Raw Terminal and the
                // K-Line probe still work on the adapter.
            } else {
                // The adapter itself was not reachable or did not answer: the link is closed,
                // so don't offer a Terminal that can't send anything.
                sessionTasks.forEach { $0.cancel() }
                sessionTasks = []
                session = nil
                UIApplication.shared.isIdleTimerDisabled = false
                state = .failed("\(error)")
            }
        }
    }

    public func disconnect() async {
        await stopSniffer()
        sessionTasks.forEach { $0.cancel() }
        sessionTasks = []
        if let s = session { await s.disconnect() }
        session = nil
        report = nil
        state = .disconnected
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: Polling

    public func startPolling() {
        guard let session, let profile else { return }
        let wanted = layout.allSignalIDs + (trips.isRecording ? TripController.signalIDs : [])
        let ids = PollPlanner.requestIDs(for: wanted, in: profile)
        Task { await session.startPolling(ids.isEmpty ? nil : ids) }
    }

    public func stopPolling() {
        guard let session else { return }
        Task { await session.stopPolling() }
    }

    func restartPolling() {
        guard isConnected, !isSniffing else { return }
        startPolling()
    }

    // MARK: Samples

    private func enqueue(_ s: SignalSample) {
        pendingSamples.append(s)
        guard !flushScheduled else { return }
        flushScheduled = true
        // Coalesce UI updates to ~10 Hz regardless of poll rate.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.flushSamples()
        }
    }

    private func flushSamples() {
        flushScheduled = false
        let batch = pendingSamples
        pendingSamples.removeAll()
        var d = dashboard
        for s in batch {
            for e in d.ingest(s, spec: spec(s.signalID)) {
                if case .warningRaised(let id, let v) = e { raiseWarning(id, value: v) }
            }
            if s.signalID == "vehicle_speed" { updateTrip(speed: s, readings: d.readings) }
            if trips.isRecording {
                trips.ingest(s, litresPerHour: s.signalID == "vehicle_speed" ? .some(fuelLitresPerHour(d.readings)) : nil)
            }
        }
        dashboard = d
    }

    private func raiseWarning(_ id: String, value: Double) {
        let name = specs[id]?.name ?? id
        let text = "\(name): " + converter.format(value, unit: specs[id]?.unit, decimals: specs[id]?.decimals ?? 0)
        let event = WarningEvent(signalID: id, name: name, text: text, date: Date())
        lastWarning = event
        warningHistory.append(event)
        if warningHistory.count > 50 { warningHistory.removeFirst(warningHistory.count - 50) }
        #if canImport(UIKit)
        if settings.hapticAlarms { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        #endif
    }

    /// Fuel flow from whatever the car offers: a fuel-rate PID, injection quantity, or MAF.
    func fuelLitresPerHour(_ r: [String: GaugeReading]) -> Double? {
        var lph: Double?
        if let fr = r["fuel_rate"]?.value {
            lph = FuelEconomy.litresPerHour(.fuelRatePID(litresPerHour: fr))
        } else if let q = r["injection_volume"]?.value, let rpm = r["engine_rpm"]?.value {
            lph = FuelEconomy.litresPerHour(.injectionVolume(mm3PerStroke: q, rpm: rpm, cylinders: settings.cylinders))
        } else if let maf = (r["maf"] ?? r["maf_gs"])?.value {
            let fuel: FuelType = profile?.vehicle?.fuel == "diesel" ? .diesel : .gasoline
            lph = FuelEconomy.litresPerHour(.massAirFlow(gramsPerSecond: maf, fuel: fuel, lambda: r["lambda"]?.value))
        }
        return lph
    }

    private func updateTrip(speed: SignalSample, readings r: [String: GaugeReading]) {
        let lph = fuelLitresPerHour(r)
        trip.update(speedKmh: speed.value, litresPerHour: lph, at: speed.timestamp)
    }

    public var instantLitresPer100km: Double? {
        guard let v = dashboard.readings["vehicle_speed"]?.value else { return nil }
        let r = dashboard.readings
        var lph: Double?
        if let fr = r["fuel_rate"]?.value { lph = fr }
        else if let q = r["injection_volume"]?.value, let rpm = r["engine_rpm"]?.value {
            lph = FuelEconomy.litresPerHour(.injectionVolume(mm3PerStroke: q, rpm: rpm, cylinders: settings.cylinders))
        }
        return lph.flatMap { FuelEconomy.litresPer100km(litresPerHour: $0, speedKmh: v) }
    }

    public func resetTrip() {
        trip.reset()
        trip.fuelPricePerLitre = settings.fuelPricePerLitre
    }

    public func resetStatistics() { dashboard.resetStatistics() }

    // MARK: Diagnostics

    public func readDTCs() async {
        guard let session else { lastError = "Not connected"; return }
        await perform("Reading trouble codes") {
            self.dtcs = try await session.readDTCs()
            if self.profile?.dtc?.readPending != nil {
                self.pendingDTCs = (try? await session.readDTCs(pending: true)) ?? []
            }
            self.dtcsReadAt = Date()
        }
    }

    public func clearDTCs() async {
        guard let session else { lastError = "Not connected"; return }
        await perform("Clearing trouble codes") {
            try await session.clearDTCs()
            self.dtcs = []
            self.pendingDTCs = []
        }
        await readDTCs()
    }

    public func describe(_ code: DiagnosticTroubleCode) -> String {
        dtcLibrary.describe(code.code, make: brainMake)?.text ?? "No description available"
    }

    /// VIN, readiness and Mode 06 (standard OBD-II only).
    public func readVehicleInfo() async {
        guard let session else { lastError = "Not connected"; return }
        let services = OBD2Services(session: session)
        await perform("Reading vehicle information") {
            self.vehicleInfo = try? await services.vehicleInformation()
            self.readiness = (try? await services.readiness()) ?? []
            self.monitorTests = (try? await services.monitorTestResults()) ?? []
        }
    }

    // MARK: Raw Terminal

    public func sendTerminal(_ input: String) async {
        guard let cmd = TerminalState.normalize(input) else { return }
        guard let session else { terminal.recordError("Not connected to an adapter"); return }
        terminal.recordCommand(cmd)
        do {
            let isAT = cmd.hasPrefix("AT") || cmd.hasPrefix("ST")
            let reply = try await session.sendRaw(cmd, timeout: .seconds(isAT ? 5 : 10))
            let frames = reply.dataLines.isEmpty ? [] : await session.frames(of: reply)
            terminal.recordReply(reply, frames: frames, elapsed: reply.raw?.elapsed)
        } catch {
            terminal.recordError("\(error)")
        }
    }

    public func runMacro(_ macro: TerminalMacro) async {
        for c in macro.commands { await sendTerminal(c) }
    }

    // MARK: Sniffer

    public func startSniffer(command: String = "ATMA") async {
        guard let session, !isSniffing else { return }
        do {
            sniffer = SnifferState(bus: await session.busKind)
            sniffRecording = []
            let lines = try await session.startMonitor(command)
            isSniffing = true
            lastError = nil
            sniffTask = Task { [weak self] in
                var firstLines: [String] = []
                for await line in lines {
                    if firstLines.count < 3 { firstLines.append(line.uppercased()) }
                    self?.bufferSniff(line)
                }
                // Stream ended without the user pressing Stop: the adapter ended the monitor.
                guard let self, !Task.isCancelled else { return }
                await self.monitorEndedByAdapter(command: command, firstLines: firstLines)
            }
        } catch {
            lastError = "Monitor failed: \(error)"
        }
    }

    public func stopSniffer() async {
        guard isSniffing || sniffTask != nil else { return }
        sniffTask?.cancel()
        sniffTask = nil
        if let session { await session.stopMonitor() }
        isSniffing = false
        flushSniff()
        if isConnected { restartPolling() }
    }

    private func monitorEndedByAdapter(command: String, firstLines: [String]) async {
        sniffTask = nil
        if let session { await session.stopMonitor() }
        isSniffing = false
        flushSniff()
        if firstLines.first == "?" {
            lastError = "This adapter does not support \(command) (bus monitoring)."
        } else if firstLines.contains(where: { $0.contains("BUFFER FULL") }) || sniffer.bufferOverflows > 0 {
            lastError = "The adapter's buffer overflowed and it stopped monitoring. Use a filter (ATMR/ATMT) or Bluetooth/Wi-Fi closer to the adapter, then Start again."
        } else {
            lastError = "The adapter stopped monitoring."
        }
        if isConnected { restartPolling() }
    }

    private func bufferSniff(_ line: String) {
        sniffBuffer.append((line, Date()))
        if sniffBuffer.count == 1 {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.flushSniff()
            }
        }
    }

    private func flushSniff() {
        guard !sniffBuffer.isEmpty else { return }
        var s = sniffer
        for (l, t) in sniffBuffer {
            s.ingest(l, at: t)
            if sniffRecording.count < 200_000 { sniffRecording.append(SnifferState.logLine(l, at: t)) }
        }
        sniffBuffer.removeAll()
        sniffer = s
    }

    /// Analyzer-compatible capture of the last sniff session.
    public func snifferExport() -> String { sniffRecording.joined(separator: "\n") + "\n" }

    // MARK: K-Line auto-probe

    public func runKLineProbe() async {
        guard let session else { lastError = "Connect to the adapter first"; return }
        isProbing = true
        probeLog = []
        probeResult = nil
        defer { isProbing = false }
        let sink = ProbeSink()
        let pump = Task { [weak self] in
            for await line in sink.stream { self?.probeLog.append(line) }
        }
        do {
            if let r = try await session.runKLineAutoProbe(progress: { sink.yield($0.displayText) }) {
                probeResult = "Locked: \(r.attempt)" + (r.keyBytes.map { " — \($0)" } ?? "")
                report = await session.report
                startPolling()
            } else {
                probeResult = "No combination answered. Check ignition, the adapter (needs ATIB96/ATKW0) and pin 7."
            }
        } catch {
            probeResult = "Probe failed: \(error)"
        }
        sink.finish()
        await pump.value
    }

    // MARK: BLE scan

    public func scanForAdapters() {
        scanTask?.cancel()
        bleCandidates = []
        isScanning = true
        let scanner = BLETransport()
        scanTask = Task { [weak self] in
            for await c in scanner.scan(duration: .seconds(8)) {
                guard let self else { break }
                if !self.bleCandidates.contains(where: { $0.id == c.id }) { self.bleCandidates.append(c) }
            }
            self?.isScanning = false
        }
    }

    public func chooseAdapter(_ c: BLEAdapterCandidate) {
        settings.bleID = c.id
        settings.bleName = c.name
        settings.link = .ble
    }

    // MARK: Logs

    public func exportTrafficLog() async -> String { await log.exportText() }

    // MARK: Helpers

    func perform(_ label: String, _ work: () async throws -> Void) async {
        activity = label
        defer { activity = nil }
        do { try await work() } catch { lastError = "\(label): \(error)" }
    }

    private func saveSettings() {
        if let d = try? JSONEncoder().encode(settings) { defaults.set(d, forKey: "settings") }
        trip.fuelPricePerLitre = settings.fuelPricePerLitre
    }

    func saveLayout() {
        if let d = try? JSONEncoder().encode(layout) { defaults.set(d, forKey: "layout." + layout.profileID) }
    }

    private static func loadLayout(_ p: VehicleProfile, defaults: UserDefaults) -> DashboardLayout {
        let valid = Set(GaugeCatalog.specs(for: p).map(\.id))
        if let d = defaults.data(forKey: "layout." + p.id),
           let saved = try? JSONDecoder().decode(DashboardLayout.self, from: d) {
            let l = saved.pruned(keeping: valid)
            if !(l.pages.first ?? []).isEmpty { return l }
        }
        return GaugeCatalog.defaultLayout(for: p)
    }
}

/// Bridges the probe's @Sendable progress callback onto the main actor.
final class ProbeSink: @unchecked Sendable {
    let stream: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    init() {
        var c: AsyncStream<String>.Continuation!
        stream = AsyncStream { c = $0 }
        continuation = c
    }
    func yield(_ s: String) { continuation.yield(s) }
    func finish() { continuation.finish() }
}
#endif
