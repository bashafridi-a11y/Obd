import XCTest
@testable import OBDKit

final class BrainTests: XCTestCase {
    /// Leaf-style 21 01 reply: SOC as a 24-bit value / 10000 at byte 29, among other changing bytes.
    func leafLike(soc: Double, noise: UInt8) -> [UInt8] {
        var d = [UInt8](repeating: 0x11, count: 40)
        d[0] = noise; d[5] = noise &* 3; d[17] = UInt8(soc) / 2
        let raw = Int(soc * 10000)
        d[29] = UInt8(raw >> 16); d[30] = UInt8((raw >> 8) & 0xFF); d[31] = UInt8(raw & 0xFF)
        return d
    }

    func testFitterFindsLeafSOC() {
        let socs: [Double] = [81.2, 74.5, 63.0, 52.9, 40.1]
        let samples = socs.enumerated().map { (leafLike(soc: $1, noise: UInt8($0 * 37 % 255)), $1) }
        guard case .found(let cands) = SignalFitter.fit(samples) else { return XCTFail("no fit") }
        XCTAssertEqual(cands.first?.formula, "u24(29)/10000")
        XCTAssertLessThan(cands.first?.maxError ?? 1, 0.01)
    }

    func testFitterFindsTemperatureOffset() {
        let temps: [Double] = [20, 35, 62, 88]
        let samples = temps.map { t -> ([UInt8], Double) in ([0x00, UInt8(t + 40), 0x7F], t) }
        guard case .found(let cands) = SignalFitter.fit(samples) else { return XCTFail("no fit") }
        XCTAssertEqual(cands.first?.formula, "B-40")
    }

    func testFitterAsksForMoreData() {
        XCTAssertEqual(SignalFitter.fit([([1], 5), ([2], 6)]),
                       .needMoreData("Capture at least 3 readings (you have 2)."))
        if case .found = SignalFitter.fit([([1], 5), ([2], 5), ([3], 5)]) { XCTFail("constant reference") }
    }

    func testValidatorRejectsWrongFormula() {
        let caps = [62.0, 55.0, 48.0].map { VehicleBrain.Capture(requestID: "r", data: leafLike(soc: $0, noise: 1),
                                                                    references: ["soc": $0]) }
        let good = BrainValidator.check(formula: "u24(29)/10000", captures: caps, referenceKey: "soc", min: 0, max: 100)
        XCTAssertTrue(good.verified)
        let bad = BrainValidator.check(formula: "u24(31)/8190-17", captures: caps, referenceKey: "soc", min: 0, max: 100)
        XCTAssertFalse(bad.verified)
        XCTAssertFalse(bad.plausible)
        let broken = BrainValidator.check(formula: "u16(39)", captures: caps, referenceKey: nil, min: nil, max: nil)
        XCTAssertNotNil(broken.error)
        let unchecked = BrainValidator.check(formula: "A", captures: caps, referenceKey: nil, min: 0, max: 255)
        XCTAssertTrue(unchecked.plausible)
        XCTAssertFalse(unchecked.verified)
    }

    func testSafetyAllowsOnlyReads() {
        XCTAssertTrue(BrainSafety.isReadOnly([0x21, 0x01]))
        XCTAssertTrue(BrainSafety.isReadOnly([0x22, 0x12, 0x48]))
        for write: [UInt8] in [[0x2E, 0x01, 0x01, 0x00], [0x31, 0x01, 0x02], [0x10, 0x03], [0x11, 0x01], [0x27, 0x01],
                               [0x3B, 0x01, 0x00], [0x30, 0x01, 0x00], [0x14, 0xFF, 0x00], [0x04]] {
            XCTAssertFalse(BrainSafety.isReadOnly(write), Hex.string(write))
        }
        for c in BrainCandidates.all {
            XCTAssertTrue(BrainSafety.isReadOnly(Hex.bytes(c.command) ?? []), c.id)
            for h in c.hints { XCTAssertNoThrow(try Formula(h.formula), "\(c.id) \(h.id)") }
        }
    }

    func testBrainAppliesSupportedPIDsAndLearnedSignals() throws {
        let profile = try XCTUnwrap(ProfileStore.bundledProfiles().first { $0.id == "generic-obd2" })
        var brain = VehicleBrain(key: VehicleBrain.key(vin: "JN1AZ0CP5BT000001", profileID: profile.id), profileID: profile.id)
        XCTAssertEqual(brain.key, "vin:JN1AZ0CP5BT000001")
        brain.supportedPIDs = [0x05, 0x0C, 0x0D]
        let cand = try XCTUnwrap(BrainCandidates.all.first { $0.id == "leaf_lbc_2101_pre18" })
        brain.add(cand.signal(cand.hints[1], verified: true), to: cand.learnedRequest)

        let p = brain.applied(to: profile)
        XCTAssertNoThrow(try ProfileStore.validate(p))
        XCTAssertEqual(p.request(id: "rpm")?.pollMs.map { $0 > 0 }, true)
        XCTAssertNil(p.request(id: "fuel_rate"))
        XCTAssertNil(p.request(id: "maf"))
        let learned = try XCTUnwrap(p.request(id: "brain_leaf_lbc_2101_pre18"))
        XCTAssertEqual(learned.signals?.map(\.id), ["leaf_soc"])
        let ecu = try XCTUnwrap(p.ecu(id: learned.ecu))
        XCTAssertEqual(ecu.header, "79B")
        XCTAssertEqual(ecu.receiveFilter, "7BB")
        XCTAssertEqual(ecu.flowControl?.header, "79B")
        XCTAssertTrue(brain.summary.contains { $0.contains("leaf_soc") == false && $0.contains("Battery Charge (BMS)") })

        brain.removeSignal(id: "leaf_soc")
        XCTAssertTrue(brain.learned.isEmpty)
    }

    func testStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = BrainStore(directory: dir)
        var b = VehicleBrain(key: "profile:generic-obd2", profileID: "generic-obd2")
        b.captures.append(.init(requestID: "r", data: [1, 2, 3], references: ["soc": 50]))
        b.addNote("ECU 7E2 answers 21 98")
        try store.save(b)
        let loaded = try XCTUnwrap(store.load(key: b.key))
        XCTAssertEqual(loaded.captures.first?.data, [1, 2, 3])
        XCTAssertEqual(loaded.notes, ["ECU 7E2 answers 21 98"])
        store.delete(key: b.key)
        XCTAssertNil(store.load(key: b.key))
    }

    func testAIRequestUsesStructuredOutputAndAppValidates() throws {
        let cand = BrainCandidates.all.first { $0.id == "leaf_lbc_2101_pre18" }!
        let caps = [70.0, 60.0, 50.0].map { VehicleBrain.Capture(requestID: "r", data: leafLike(soc: $0, noise: 2),
                                                                    references: ["dash_soc": $0]) }
        let prompt = BrainAI.prompt(vehicle: "Nissan Leaf 2013", request: cand.learnedRequest, captures: caps,
                                    hints: cand.hints, fitterResults: ["dash_soc": []])
        XCTAssertTrue(prompt.contains("dash_soc=70"))
        XCTAssertTrue(prompt.contains("79B"))
        let body = BrainAI.requestBody(prompt: prompt)
        XCTAssertEqual(body["output_config"]?["format"]?["type"]?.stringValue, "json_schema")
        XCTAssertEqual(body["thinking"]?["type"]?.stringValue, "adaptive")
        XCTAssertNil(body["temperature"])

        let answer = """
        {"signals":[{"id":"leaf_soc","name":"SOC","unit":"%","formula":"u24(29)/10000","min":0,"max":100,
        "referenceKey":"dash_soc","confidence":"high","reasoning":"Bytes 29-31 track the dash."},
        {"id":"leaf_bogus","name":"Bogus","unit":"%","formula":"A*2","min":0,"max":100,
        "referenceKey":"dash_soc","confidence":"low","reasoning":"Guess."}],"notes":"ok"}
        """
        let reply = ClaudeReply(content: [.object(["type": .string("text"), "text": .string(answer)])],
                                stopReason: "end_turn", model: nil)
        let results = BrainAI.validate(try BrainAI.parse(reply), captures: caps)
        XCTAssertEqual(results.map(\.report.verified), [true, false])
        XCTAssertEqual(results[0].proposal.signal(verified: true).verified, true)
    }

    func testMechanicSnapshotIncludesBrainNotes() {
        var snap = MechanicSnapshot(profileName: "Generic", connection: "CAN")
        snap.brainNotes = ["Learned ECU 79B 21 01: Battery Charge (BMS)"]
        XCTAssertTrue(snap.render().contains("Learned about this car by the app:\n- Learned ECU 79B"))
    }
}
