#if os(Linux)
import Glibc
import XCTest
@testable import OBDKit

/// Minimal blocking-socket transport (Linux only) so the real session manager can be driven
/// against tools/elm327_emulator.py. Network.framework (TCPTransport) is Apple-only.
final class PosixSocketTransport: OBDTransport, @unchecked Sendable {
    let port: UInt16
    var endpointDescription: String { "127.0.0.1:\(port)" }
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var continuation: AsyncStream<Data>.Continuation?
    private var _incoming = AsyncStream<Data> { $0.finish() }
    private let stateCont: AsyncStream<TransportState>.Continuation
    let stateUpdates: AsyncStream<TransportState>

    var incoming: AsyncStream<Data> { lock.withLock { _incoming } }

    init(port: UInt16) {
        self.port = port
        var c: AsyncStream<TransportState>.Continuation!
        stateUpdates = AsyncStream { c = $0 }
        stateCont = c
    }

    func connect() async throws {
        let s = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else { close(s); throw TransportError.connectionFailed("connect errno \(errno)") }
        var c: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { c = $0 }
        lock.withLock { fd = s; _incoming = stream; continuation = c }
        let cont = c!
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(s, &buf, buf.count)
                if n <= 0 { break }
                cont.yield(Data(buf[0..<n]))
            }
            cont.finish()
        }
        stateCont.yield(.connected)
    }

    func write(_ data: Data) async throws {
        let s = lock.withLock { fd }
        guard s >= 0 else { throw TransportError.notConnected }
        let n = data.withUnsafeBytes { Glibc.send(s, $0.baseAddress, data.count, 0) }
        guard n == data.count else { throw TransportError.writeFailed("errno \(errno)") }
    }

    func disconnect() async {
        let s = lock.withLock { () -> Int32 in let s = fd; fd = -1; return s }
        if s >= 0 { shutdown(s, Int32(SHUT_RDWR)); close(s) }
    }
}

/// Starts the Python emulator on a free port for the duration of a test.
final class Emulator {
    let process = Process()
    let port: UInt16

    init?(chip: String, vehicle: String) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("tools/elm327_emulator.py").path
        guard FileManager.default.fileExists(atPath: script) else { return nil }
        port = UInt16.random(in: 40000...60000)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script, "--chip", chip, "--vehicle", vehicle, "--host", "127.0.0.1", "--port", "\(port)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        Thread.sleep(forTimeInterval: 0.8)
    }

    deinit { process.terminate() }
}

final class EmulatorIntegrationTests: XCTestCase {
    func session(_ chip: String, _ vehicle: String, profile id: String) throws -> (ELM327SessionManager, Emulator) {
        guard let emu = Emulator(chip: chip, vehicle: vehicle) else { throw XCTSkip("python3 / emulator not available") }
        let profile = try XCTUnwrap(ProfileStore.bundledProfiles().first { $0.id == id })
        let s = try ELM327SessionManager(transport: PosixSocketTransport(port: emu.port), profile: profile)
        return (s, emu)
    }

    func testToyotaOnV15CloneConnectsAndDecodes() async throws {
        let (s, emu) = try session("v15", "toyota", profile: "toyota-lc100-1hdfte-mobd")
        let report = try await s.connect()
        XCTAssertEqual(report.adapter.chip, .fullELMCompatible)
        XCTAssertEqual(report.bus, .kLine)
        XCTAssertEqual(report.keyBytes, KeyBytes(kw1: 0xD0, kw2: 0x8F))
        let samples = try await s.read(requestID: "blk01")
        let rpm = try XCTUnwrap(samples.first { $0.signalID == "m21_engine_rpm" })
        XCTAssert((600...2000).contains(rpm.value), "rpm \(rpm.value)")
        let dtcs = try await s.readDTCs()
        XCTAssertEqual(dtcs.map(\.code), ["P0110"])
        try await s.clearDTCs()
        await s.disconnect()
        _ = emu
    }

    /// Replays the behaviour of the user's real 2003 Land Cruiser: init OK at 0x13 / 9600 with
    /// key bytes E9 8F, Mode 21 ignored, standard OBD answered on header 82 13 F0.
    func testRealLC100AnswersStandardOBDOnHeader8213F0() async throws {
        let (s, emu) = try session("v15", "lc100", profile: "toyota-lc100-1hdfte-mobd")
        let report = try await s.connect()
        XCTAssertEqual(report.bus, .kLine)
        XCTAssertEqual(report.keyBytes, KeyBytes(kw1: 0xE9, kw2: 0x8F))
        XCTAssertTrue(report.variantName.contains("82 13 F0"), report.variantName)
        let rpm = try await s.read(requestID: "rpm")
        let v = try XCTUnwrap(rpm.first { $0.signalID == "engine_rpm" })
        XCTAssert((700...1400).contains(v.value), "rpm \(v.value)")
        let ect = try await s.read(requestID: "ect")
        XCTAssertEqual(ect.first?.value, 84)
        // Mode 03 is 1 byte: the session must rewrite the header to 81 13 F0 or the ECU ignores it.
        let dtcs = try await s.readDTCs()
        XCTAssertEqual(dtcs.map(\.code), ["P0110"])
        // Boost = manifold pressure minus the ambient pressure learned at idle.
        let map = try await s.read(requestID: "map")
        let boost = try XCTUnwrap(map.first { $0.signalID == "boost" })
        XCTAssertEqual(boost.value, 0, accuracy: 0.001)
        let log = await s.log.exportText()
        XCTAssertTrue(log.contains("ATSH 81 13 F0"), "header length not corrected")
        await s.disconnect()
        _ = emu
    }

    func testToyotaAutoProbeFindsAddress0x13() async throws {
        let (s, emu) = try session("genuine", "toyota", profile: "toyota-lc100-1hdfte-mobd")
        _ = try await s.connect()
        let events = EventBox()
        var cfg = KLineProbeConfig()
        cfg.initAddresses = ["01", "10", "13"]
        cfg.settleMs = 50
        let result = try await s.runKLineAutoProbe(config: cfg) { events.append($0) }
        let r = try XCTUnwrap(result)
        XCTAssertEqual(r.attempt.initAddress, "13")
        XCTAssertEqual(r.attempt.baud, "96")
        XCTAssertEqual(events.failedInits, 2)
        let samples = try await s.read(requestID: "blk01")
        XCTAssertFalse(samples.isEmpty)
        await s.disconnect()
        _ = emu
    }

    func testStrippedCloneOnCANUsesFallbacksAndReadsVIN() async throws {
        let (s, emu) = try session("v21", "obd2", profile: "generic-obd2")
        let report = try await s.connect()
        XCTAssertEqual(report.adapter.chip, .strippedClone)
        XCTAssertEqual(report.bus, .can11)
        let rpm = try await s.read(requestID: "rpm")
        XCTAssertEqual(rpm.first?.signalID, "engine_rpm")
        let services = OBD2Services(session: s)
        let info = try await services.vehicleInformation()
        XCTAssertEqual(info.vin, "JTEBU11J105012345")
        let pids = try await services.supportedPIDs()
        XCTAssertTrue(pids.contains(0x0C))
        let ready = try await services.readiness()
        XCTAssertEqual(ready.first?.dtcCount, 2)
        let codes = try await s.readDTCs()
        XCTAssertEqual(Set(codes.map(\.code)), ["P0171", "P0420"])
        await s.disconnect()
        _ = emu
    }

    func testBrainLearnReadUsesItsOwnHeaderThenRestoresIt() async throws {
        let (s, emu) = try session("v21", "obd2", profile: "generic-obd2")
        _ = try await s.connect()
        let cand = try XCTUnwrap(BrainCandidates.all.first { $0.id == "prius3_2198" })
        let learned = cand.learnedRequest
        let m = try await s.learnRead(learned.profileRequest, ecu: learned.ecu)
        XCTAssertEqual(m.source, "7EA")
        let report = BrainValidator.check(formula: cand.hints[0].formula,
                                          captures: [VehicleBrain.Capture(requestID: learned.id, data: m.data)],
                                          referenceKey: nil, min: -200, max: 200)
        XCTAssertEqual(report.decoded.first ?? 0, 12.5, accuracy: 0.01)
        // The emulated 7E2 answers nothing else: generic requests only work if the header was restored.
        let rpm = try await s.read(requestID: "rpm")
        XCTAssertEqual(rpm.first?.signalID, "engine_rpm")
        do {
            _ = try await s.learnRead(VehicleProfile.Request(id: "x", name: nil, ecu: nil, command: "2E 01 01 00",
                                                             echoBytes: nil, pollMs: nil, timeoutMs: nil,
                                                             minLength: nil, signals: nil), ecu: nil)
            XCTFail("a write service must be refused")
        } catch {}
        await s.disconnect()
        _ = emu
    }

    func testEVMultiFrameAndDerivedPower() async throws {
        let (s, emu) = try session("v15", "ev", profile: "generic-ev-uds-bms")
        let report = try await s.connect()
        XCTAssertEqual(report.bus, .can11)
        let samples = try await s.read(requestID: "bms_0101")
        let byID = Dictionary(uniqueKeysWithValues: samples.map { ($0.signalID, $0.value) })
        XCTAssertEqual(try XCTUnwrap(byID["soc_bms"]), 78, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(byID["cell_v_max"]), 4.04, accuracy: 0.02)
        let v = try XCTUnwrap(byID["hv_voltage"]), i = try XCTUnwrap(byID["hv_current"])
        XCTAssertEqual(try XCTUnwrap(byID["hv_power"]), v * i / 1000, accuracy: 1e-9)
        let soh = try await s.read(requestID: "bms_0105")
        XCTAssertEqual(soh.first { $0.signalID == "soh" }?.value ?? 0, 96.5, accuracy: 0.01)
        await s.disconnect()
        _ = emu
    }

    func testSnifferCapturesCANBroadcastAndSessionRecovers() async throws {
        let (s, emu) = try session("v15", "obd2", profile: "generic-obd2")
        _ = try await s.connect()
        var sniffer = SnifferState(bus: await s.busKind)
        let lines = try await s.startMonitor("ATMA")
        let collector = Task { () -> [String] in
            var got: [String] = []
            for await l in lines { got.append(l); if got.count >= 40 { break } }
            return got
        }
        let got = await collector.value
        await s.stopMonitor()
        await s.stopMonitor()                       // second call must be harmless
        for l in got { sniffer.ingest(l) }
        XCTAssertEqual(sniffer.unparsedLines, 0, "\(got.prefix(5))")
        XCTAssertTrue(sniffer.rows.keys.contains("0C9"))
        XCTAssertFalse(sniffer.rows["0C9"]!.activeBytes.isEmpty)
        // The adapter is usable again after the monitor.
        let rpm = try await s.read(requestID: "rpm")
        XCTAssertEqual(rpm.first?.signalID, "engine_rpm")
        await s.disconnect()
        _ = emu
    }

    func testMonitorOnSilentKLineThenLiveDataStillWorks() async throws {
        let (s, emu) = try session("v15", "toyota", profile: "toyota-lc100-1hdfte-mobd")
        _ = try await s.connect()
        let lines = try await s.startMonitor("ATMA")
        let collector = Task { () -> Int in var n = 0; for await _ in lines { n += 1 }; return n }
        try await Task.sleep(for: .milliseconds(600))
        await s.stopMonitor()
        let frames = await collector.value
        XCTAssertEqual(frames, 1)                    // only "STOPPED": K-Line is quiet without a tester
        let samples = try await s.read(requestID: "blk01")
        XCTAssertNotNil(samples.first { $0.signalID == "m21_engine_rpm" })
        await s.disconnect()
        _ = emu
    }

    func testPollingStreamsSamplesAndDropsUnsupportedPIDs() async throws {
        let (s, emu) = try session("stn", "obd2", profile: "generic-obd2")
        _ = try await s.connect()
        let stream = await s.samples()
        await s.startPolling(["rpm", "vss", "fuel_rate"])   // fuel_rate (01 5E) is unsupported by the emulator
        var seen = Set<String>()
        for await sample in stream {
            seen.insert(sample.signalID)
            if seen.isSuperset(of: ["engine_rpm", "vehicle_speed"]) { break }
        }
        try await Task.sleep(for: .milliseconds(800))
        let state = await s.state
        XCTAssertEqual(state, .polling)   // NO DATA on 01 5E must not trigger recovery
        let log = await s.log.exportText()
        XCTAssertTrue(log.contains("fuel_rate not supported"))
        await s.disconnect()
        _ = emu
    }
}
#endif
