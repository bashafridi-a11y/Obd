import XCTest
@testable import OBDKit

final class PresentationTests: XCTestCase {

    func profile(_ id: String) throws -> VehicleProfile {
        try XCTUnwrap(ProfileStore.bundledProfiles().first { $0.id == id })
    }

    func sample(_ id: String, _ v: Double, t: TimeInterval = 0) -> SignalSample {
        SignalSample(signalID: id, name: id, value: v, unit: nil, decimals: 0, verified: true,
                     requestID: nil, timestamp: Date(timeIntervalSince1970: t))
    }

    // MARK: Units

    func testUnitConversion() {
        let us = DisplayUnitConverter(system: .imperialUS)
        XCTAssertEqual(us.convert(100, unit: "km/h").value, 62.1371, accuracy: 1e-3)
        XCTAssertEqual(us.convert(100, unit: "°C").value, 212, accuracy: 1e-9)
        XCTAssertEqual(us.convert(100, unit: "kPa").unit, "psi")
        XCTAssertEqual(us.convert(10, unit: "L/100km").value, 23.52, accuracy: 0.01)
        XCTAssertEqual(DisplayUnitConverter(system: .imperialUK).convert(10, unit: "L/100km").value, 28.25, accuracy: 0.01)
        XCTAssertEqual(DisplayUnitConverter(pressureInBar: true).convert(150, unit: "kPa"), .init(value: 1.5, unit: "bar", decimalsDelta: 2))
        XCTAssertEqual(DisplayUnitConverter().convert(5, unit: "rpm").unit, "rpm")
        XCTAssertEqual(us.format(90, unit: "°C", decimals: 0), "194 °F")
        // mpg inverts: low L/100km is high mpg, range must stay ordered
        let r = us.convertRange(5...20, unit: "L/100km")
        XCTAssertLessThan(r.lowerBound, r.upperBound)
    }

    // MARK: Dashboard

    func testCatalogAndDefaultLayoutForEachProfile() throws {
        for p in ProfileStore.bundledProfiles() {
            let specs = GaugeCatalog.specs(for: p)
            XCTAssertFalse(specs.isEmpty, p.id)
            XCTAssertEqual(Set(specs.map(\.id)).count, specs.count, "duplicate gauge ids in \(p.id)")
            let layout = GaugeCatalog.defaultLayout(for: p)
            XCTAssertFalse(layout.allSignalIDs.isEmpty, p.id)
            // every gauge on the default page must be pollable
            let reqs = PollPlanner.requestIDs(for: layout.allSignalIDs, in: p)
            XCTAssertFalse(reqs.isEmpty, p.id)
            for r in reqs { XCTAssertNotNil(p.request(id: r), "\(p.id): \(r)") }
        }
        let obd = try profile("generic-obd2")
        XCTAssertEqual(GaugeCatalog.defaultLayout(for: obd).pages[0].prefix(3), ["engine_rpm", "vehicle_speed", "coolant_temp"])
    }

    func testDerivedSignalPullsInSourceRequests() throws {
        let ev = try profile("generic-ev-uds-bms")
        XCTAssertEqual(PollPlanner.requestIDs(for: ["hv_power"], in: ev), ["bms_0101"])
        XCTAssertEqual(PollPlanner.requestIDs(for: ["soh", "cell_delta_mv"], in: ev), ["bms_0105", "bms_0101"])
        XCTAssertEqual(PollPlanner.requestIDs(for: ["nonexistent"], in: ev), [])
    }

    func testGaugeSpecRangeAndWarnings() {
        let s = VehicleProfile.Signal(id: "coolant_temp", name: "ECT", unit: "°C", formula: "A-40",
                                      min: nil, max: nil, decimals: nil, verified: true, note: nil)
        let g = GaugeSpec(signal: s)
        XCTAssertEqual(g.range, -40...150)
        XCTAssertEqual(g.fraction(-100), 0)
        XCTAssertEqual(g.fraction(55), 0.5, accuracy: 1e-9)
        XCTAssertTrue(g.isWarning(110))
        XCTAssertFalse(g.isWarning(90))
        XCTAssertEqual(g.style, .bar)
    }

    func testDashboardStateSmoothingHistoryAndWarnings() {
        var d = DashboardState()
        d.historyLength = 3
        d.smoothing = 0.5
        let spec = GaugeSpec(id: "coolant_temp", name: "ECT", unit: "°C", range: 0...150, decimals: 0,
                             verified: true, warnAbove: 105)
        XCTAssertEqual(d.ingest(sample("coolant_temp", 90, t: 0), spec: spec), [])
        XCTAssertEqual(d.ingest(sample("coolant_temp", 110, t: 1), spec: spec), [.warningRaised("coolant_temp", 110)])
        XCTAssertEqual(d.ingest(sample("coolant_temp", 112, t: 2), spec: spec), [])   // no repeat
        XCTAssertEqual(d.ingest(sample("coolant_temp", 100, t: 3), spec: spec), [.warningCleared("coolant_temp")])
        let r = d.readings["coolant_temp"]!
        XCTAssertEqual(r.history, [110, 112, 100])
        XCTAssertEqual(r.minSeen, 90); XCTAssertEqual(r.maxSeen, 112)
        XCTAssertEqual(r.smoothed, 103, accuracy: 1e-9)   // 90→100→106→103
        XCTAssertFalse(d.isStale("coolant_temp", now: Date(timeIntervalSince1970: 4)))
        XCTAssertTrue(d.isStale("coolant_temp", now: Date(timeIntervalSince1970: 20)))
        XCTAssertTrue(d.isStale("missing"))
        d.ingest(sample("coolant_temp", .nan, t: 4), spec: nil)
        XCTAssertEqual(d.readings["coolant_temp"]!.value, 100)
    }

    func testLayoutEditing() {
        var l = DashboardLayout(profileID: "x", pages: [["a", "b", "c", "d"]])
        l.move(page: 0, from: [0], to: 3)
        XCTAssertEqual(l.pages[0], ["b", "c", "a", "d"])
        l.toggle("b"); XCTAssertEqual(l.pages[0], ["c", "a", "d"])
        l.toggle("z", page: 1); XCTAssertEqual(l.pages[1], ["z"])
        XCTAssertEqual(l.allSignalIDs, ["c", "a", "d", "z"])
        let data = try! JSONEncoder().encode(l)
        XCTAssertEqual(try! JSONDecoder().decode(DashboardLayout.self, from: data), l)
    }

    // MARK: Terminal

    func testTerminalNormalizeHistoryAndDecode() {
        XCTAssertEqual(TerminalState.normalize("  atrv \n"), "ATRV")
        XCTAssertNil(TerminalState.normalize("   "))
        XCTAssertNil(TerminalState.normalize("01\u{7}00"))
        XCTAssertTrue(TerminalState.isDisruptive("14 FF 00"))
        XCTAssertTrue(TerminalState.isDisruptive("04"))
        XCTAssertFalse(TerminalState.isDisruptive("0104"))

        var t = TerminalState()
        for c in ["ATI", "0100", "0100", "2101"] { t.recordCommand(c) }
        XCTAssertEqual(t.history, ["ATI", "0100", "2101"])
        XCTAssertEqual(t.recall(.older), "2101")
        XCTAssertEqual(t.recall(.older), "0100")
        XCTAssertEqual(t.recall(.older), "ATI")
        XCTAssertEqual(t.recall(.older), "ATI")
        XCTAssertEqual(t.recall(.newer), "0100")
        XCTAssertEqual(t.recall(.newer), "2101")
        XCTAssertEqual(t.recall(.newer), "")

        let reply = ELMReply(lines: ["7E8 03 7F 22 31"])
        var issues: [String] = []
        let frames = FrameParser.messages(from: reply.dataLines, bus: .can11, headersOn: true, issues: &issues)
        t.recordReply(reply, frames: frames, elapsed: .milliseconds(42))
        let kinds = t.lines.suffix(3).map(\.kind)
        XCTAssertEqual(kinds, [.response, .decoded, .info])
        XCTAssertTrue(t.lines.suffix(2).first!.text.contains("requestOutOfRange"))
        XCTAssertEqual(t.lines.last!.text, "42 ms")
        t.recordReply(ELMReply(lines: ["NO DATA"]), frames: [], elapsed: nil)
        XCTAssertEqual(t.lines.last!.kind, .error)
        XCTAssertTrue(t.transcript().contains("> 2101"))
    }

    func testMacrosExistPerFamily() {
        XCTAssertTrue(TerminalMacro.builtins(for: .toyotaMOBD).contains { $0.commands.contains("ATIIA13") })
        XCTAssertTrue(TerminalMacro.builtins(for: .udsEV).contains { $0.commands.contains("220101") })
        XCTAssertTrue(TerminalMacro.builtins(for: .obd2).contains { $0.commands == ["0902"] })
    }

    // MARK: Sniffer

    func testSnifferFrameParsing() {
        XCTAssertEqual(SnifferFrame.parse("7E8 03 41 0D 32", bus: .can11), SnifferFrame(id: "7E8", data: [3, 0x41, 0x0D, 0x32]))
        XCTAssertEqual(SnifferFrame.parse("7E803410D32", bus: .can11)?.data, [3, 0x41, 0x0D, 0x32])
        XCTAssertEqual(SnifferFrame.parse("18DAF110 03 41 0D 32", bus: .unknown)?.id, "18DAF110")
        XCTAssertNil(SnifferFrame.parse("SEARCHING...", bus: .can11))
        // K-Line 48 6B 10 41 0D 32 checksum
        let bytes: [UInt8] = [0x48, 0x6B, 0x10, 0x41, 0x0D, 0x32]
        let cs = bytes.reduce(UInt8(0)) { $0 &+ $1 }
        let f = SnifferFrame.parse(Hex.string(bytes + [cs]), bus: .kLine)
        XCTAssertEqual(f?.id, "10>6B")
        XCTAssertEqual(f?.data, [0x41, 0x0D, 0x32])
        XCTAssertEqual(f?.checksumValid, true)
        XCTAssertEqual(SnifferFrame.parse(Hex.string(bytes + [cs &+ 1]), bus: .kLine)?.checksumValid, false)
    }

    func testSnifferAggregatesChangesAndRate() {
        var s = SnifferState(bus: .can11)
        s.ingest("3B4 00 10 20 30", at: Date(timeIntervalSince1970: 0))
        s.ingest("3B4 00 11 20 30", at: Date(timeIntervalSince1970: 0.1))
        s.ingest("3B4 00 12 20 31", at: Date(timeIntervalSince1970: 0.2))
        s.ingest("2A0 FF", at: Date(timeIntervalSince1970: 0.2))
        s.ingest("BUFFER FULL")
        s.ingest("garbage line")
        XCTAssertEqual(s.totalFrames, 4)
        XCTAssertEqual(s.bufferOverflows, 1)
        XCTAssertEqual(s.unparsedLines, 1)
        let row = s.rows["3B4"]!
        XCTAssertEqual(row.count, 3)
        XCTAssertEqual(row.changed, [false, true, false, true])
        XCTAssertEqual(row.changeCounts, [0, 2, 0, 1])
        XCTAssertEqual(row.activeBytes, [1, 3])
        XCTAssertEqual(row.rateHz, 10, accuracy: 0.01)
        XCTAssertEqual(s.visibleRows.map(\.id), ["2A0", "3B4"])
        s.muted = ["2A0"]
        XCTAssertEqual(s.visibleRows.map(\.id), ["3B4"])
        s.muted = []; s.filter = "2a"
        XCTAssertEqual(s.visibleRows.map(\.id), ["2A0"])
    }

    // MARK: Display text

    func testDisplayText() {
        XCTAssertEqual(ELM327SessionManager.State.polling.displayText, "Live")
        XCTAssertTrue(ELM327SessionManager.State.initializingBus(variant: "SP4", index: 0).displayText.contains("(1)"))
        let a = KLineAttempt(protocolNumber: "4", baud: "96", initAddress: "13", header: "81 13 F1")
        XCTAssertEqual(KLineProbeEvent.initAttempt(a).displayText, "→ ATSP4 9600 baud, 5-baud init @0x13, header 81 13 F1")
        XCTAssertEqual(KLineProbeEvent.probeReply(header: "81 13 F1", lines: []).displayText, "  [81 13 F1] (no reply)")
    }

    func testLoopbackHostsSkipWiFiRequirement() {
        XCTAssertTrue(TransportAddress.isLoopback("127.0.0.1"))
        XCTAssertTrue(TransportAddress.isLoopback(" localhost "))
        XCTAssertTrue(TransportAddress.isLoopback("::1"))
        XCTAssertFalse(TransportAddress.isLoopback("192.168.0.10"))
    }

    func testConnectErrorsAreExplained() {
        XCTAssertTrue(TransportAddress.explain(posixCode: 61, host: "192.168.1.5", port: 35000)!.contains("192.168.1.5:35000"))
        XCTAssertTrue(TransportAddress.explain(posixCode: 50, host: "192.168.0.10", port: 35000)!.contains("WiFi_OBDII"))
        XCTAssertNil(TransportAddress.explain(posixCode: 1, host: "x", port: 1))
    }

    func testCarPlayGaugesFollowPageOneUntilCustomised() throws {
        var l = DashboardLayout(profileID: "x", pages: [["rpm", "speed", "ect"]])
        XCTAssertEqual(l.carPlaySignalIDs, ["rpm", "speed", "ect"])
        XCTAssertTrue(l.toggleCarPlay("speed"))           // first edit copies page 1, then removes
        XCTAssertEqual(l.carPlay, ["rpm", "ect"])
        XCTAssertTrue(l.toggleCarPlay("boost"))
        l.moveCarPlay(from: [2], to: 0)
        XCTAssertEqual(l.carPlaySignalIDs, ["boost", "rpm", "ect"])
        XCTAssertEqual(l.allSignalIDs, ["rpm", "speed", "ect", "boost"])   // CarPlay-only gauges get polled
        for i in 0..<10 { l.toggleCarPlay("g\(i)") }
        XCTAssertEqual(l.carPlay.count, DashboardLayout.carPlayLimit)
        XCTAssertFalse(l.toggleCarPlay("one_more"))

        // Old saved layouts (no carPlay key) still decode; renamed signals are pruned.
        let old = #"{"profileID":"x","pages":[["engine_rpm","injection_volume"]],"styleOverrides":{}}"#
        let decoded = try JSONDecoder().decode(DashboardLayout.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.carPlay, [])
        XCTAssertEqual(decoded.pruned(keeping: ["engine_rpm"]).pages, [["engine_rpm"]])
    }
}

final class TrendChartTests: XCTestCase {
    func testSteadyValueIsAFlatLineInTheMiddle() {
        let r = TrendChart.yRange(history: [90, 90, 90], gauge: 0...120)
        XCTAssertGreaterThan(r.upperBound - r.lowerBound, 2)   // at least 2% of the gauge range
        let pts = TrendChart.points(history: [90, 90, 90], capacity: 3, range: r)
        XCTAssertEqual(pts.map(\.y), [0.5, 0.5, 0.5])
    }

    func testRangeFollowsTheDataAndStaysInsideTheGauge() {
        let r = TrendChart.yRange(history: [1, 2, 3], gauge: 0...100)
        XCTAssertEqual(r.lowerBound, 0.8, accuracy: 1e-9)
        XCTAssertEqual(r.upperBound, 3.2, accuracy: 1e-9)
        let low = TrendChart.yRange(history: [0, 0.5], gauge: 0...100)
        XCTAssertEqual(low.lowerBound, 0)                       // not below the gauge's minimum
        XCTAssertNil(TrendChart.level(50, in: r))
        XCTAssertEqual(TrendChart.level(2, in: r)!, 0.5, accuracy: 1e-9)
    }

    func testFewSamplesStartPartWayAcross() {
        let pts = TrendChart.points(history: [0, 10], capacity: 5, range: 0...10)
        XCTAssertEqual(pts.map(\.x), [0.75, 1.0])
        XCTAssertEqual(pts.map(\.y), [0, 1])
        XCTAssertEqual(TrendChart.points(history: Array(repeating: 1, count: 200), capacity: 60, range: 0...2).count, 60)
    }

    func testTrend() {
        XCTAssertEqual(TrendChart.trend(history: [80, 82, 84, 86], gauge: 0...120), "Rising")
        XCTAssertEqual(TrendChart.trend(history: [86, 84, 82], gauge: 0...120), "Falling")
        XCTAssertEqual(TrendChart.trend(history: [80, 80.2, 80.1], gauge: 0...120), "Steady")
        XCTAssertEqual(TrendChart.trend(history: [80], gauge: 0...120), "—")
    }
}
