import XCTest
@testable import OBDKit

final class CommunityTests: XCTestCase {
    /// Replies recorded by OBDb contributors on real cars, with the values OBDb expects.
    /// The importer checked all 211k of them; this re-runs a sample through the Swift engine.
    func testConvertedFormulasReproduceOBDbRecordedReplies() throws {
        struct Case: Decodable {
            let vehicle, signal, formula, bytes: String
            let expected: Double
            let lo: Double?
            let hi: Double?
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/obdb-cases.json")
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: url))
        XCTAssertGreaterThan(cases.count, 300)
        for c in cases {
            var v = try Formula(c.formula).evaluate(bytes: Hex.bytes(c.bytes) ?? [])
            if let lo = c.lo { v = max(v, lo) }
            if let hi = c.hi { v = min(v, hi) }
            XCTAssertEqual(v, c.expected, accuracy: max(1e-3, abs(c.expected) * 1e-4), "\(c.vehicle) \(c.signal) \(c.formula)")
        }
    }

    func testEveryLibraryRequestIsReadOnlyAndEveryFormulaParses() throws {
        let vehicles = CommunityLibrary.vehicles()
        XCTAssertGreaterThan(vehicles.count, 500)
        var signals = 0
        for v in vehicles {
            let cands = try CommunityLibrary.candidates(for: v.id)
            XCTAssertEqual(cands.count, v.requests, v.id)
            for c in cands {
                let bytes = try XCTUnwrap(Hex.bytes(c.command), c.id)
                XCTAssertTrue(BrainSafety.isReadOnly(bytes), "\(c.id) \(c.command)")
                let header = c.header ?? ""
                XCTAssertTrue(header.range(of: "^([0-9A-F]{3}|[0-9A-F]{8})$", options: .regularExpression) != nil,
                              "\(c.id) \(header)")
                for h in c.hints {
                    XCTAssertNoThrow(try Formula(h.formula), "\(c.id) \(h.formula)")
                    signals += 1
                }
            }
        }
        XCTAssertGreaterThan(signals, 70_000)
    }

    func testLibraryRanksTheCarsMakeFirst() throws {
        let toyota = CommunityLibrary.ranked(make: "Toyota")
        XCTAssertEqual(toyota.first?.make, "Toyota")
        XCTAssertTrue(CommunityLibrary.ranked(make: "Lexus").prefix(80).contains { $0.make == "Toyota" })
        XCTAssertTrue(toyota.prefix(60).contains { $0.title == "Toyota Land Cruiser" })
        let mg = CommunityLibrary.ranked(make: "MG")
        XCTAssertTrue(mg.prefix(10).allSatisfy { $0.make == "MG" })

        let prius = try CommunityLibrary.candidates(for: "obdb-toyota-prius")
        let soc = try XCTUnwrap(prius.first { $0.command == "22 1F 5B" && $0.header == "7D2" })
        XCTAssertEqual(soc.header, "7D2")
        XCTAssertEqual(soc.flowControlHeader, "7D2")
        XCTAssertTrue(soc.learnedRequest.id.hasPrefix("brain_obdb-toyota-prius_"))
    }

    func testDTCLookupUsesTheCarsMake() {
        let lib = DTCLibrary.bundled()
        // P1300 means different things per maker; Toyota's table says igniter.
        XCTAssertEqual(lib.describe("P1300", make: "Toyota")?.text, "Igniter Circuit Malfunction No 1")
        XCTAssertEqual(lib.describe("P1300", make: "Lexus")?.text, "Igniter Circuit Malfunction No 1")
        XCTAssertNotEqual(lib.describe("P1300", make: "Ford")?.text, "Igniter Circuit Malfunction No 1")
        // Generic codes come from OBDex whatever the make.
        XCTAssertEqual(lib.describe("P0420", make: "Toyota")?.source, DTCDetailLibrary.source)
        XCTAssertEqual(lib.describe("P0420")?.text, "Catalyst System Efficiency Below Threshold Bank 1")
        XCTAssertEqual(lib.describe("P0A80-1C")?.text, lib.describe("P0A80")?.text)
    }

    func testDTCDetails() throws {
        let d = try XCTUnwrap(DTCDetailLibrary.shared.detail(for: "P0420"))
        XCTAssertFalse(d.causes.isEmpty)
        XCTAssertFalse(d.symptoms.isEmpty)
        XCTAssertNotNil(d.description)
        XCTAssertNotNil(DTCDetailLibrary.shared.detail(for: "p0087-00"))
        XCTAssertNil(DTCDetailLibrary.shared.detail(for: "P1300"))
    }
}

final class VPICTests: XCTestCase {
    func testParsesDecodeVinValues() throws {
        let json = #"""
        {"Count":1,"Message":"Results returned successfully","SearchCriteria":"VIN:1HGCM82633A004352",
         "Results":[{"Make":"HONDA","Model":"Accord","ModelYear":"2003","Trim":"EX-V6","BodyClass":"Coupe",
         "DisplacementL":"3.0","EngineCylinders":"6","FuelTypePrimary":"Gasoline","PlantCountry":"UNITED STATES (USA)",
         "Series":"","ElectrificationLevel":"Not Applicable","ErrorCode":"0","ErrorText":"0 - VIN decoded clean."}]}
        """#
        let r = try VPIC.parse(Data(json.utf8))
        XCTAssertEqual(r.value("Make"), "HONDA")
        XCTAssertEqual(r.value("Model year"), "2003")
        XCTAssertNil(r.value("Series"))
        XCTAssertNil(r.value("Electrification"))
        XCTAssertNil(r.errorText)

        let bad = #"{"Results":[{"Make":"","ErrorCode":"1,11","ErrorText":"1 - Check Digit (9th position) does not calculate properly."}]}"#
        XCTAssertEqual(try VPIC.parse(Data(bad.utf8)).errorText, "1 - Check Digit (9th position) does not calculate properly.")
        XCTAssertEqual(VPIC.url(vin: "1hgcm82633a004352")?.absoluteString,
                       "https://vpic.nhtsa.dot.gov/api/vehicles/DecodeVinValues/1HGCM82633A004352?format=json")
        XCTAssertNil(VPIC.url(vin: "123"))
    }
}

final class CreditsTests: XCTestCase {
    func testLicenceTextsShipWithTheData() {
        let names = CommunityLibrary.licenceTexts().map(\.name)
        for n in ["OBDb-CC-BY-SA-4.0", "ev-obd-pids-Apache-2.0", "MG-EV-OBD-PID-Apache-2.0", "dtc-database-MIT",
                  "obd-trouble-codes-MIT", "OBDex-CC0-1.0", "wican-fw-GPL-3.0"] {
            XCTAssertTrue(names.contains(n), n)
        }
    }
}
