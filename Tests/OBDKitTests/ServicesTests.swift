import XCTest
@testable import OBDKit

final class ServicesTests: XCTestCase {
    func testSupportedBitmap() {
        let s = OBD2Services.decodeSupportedBitmap([0xBE, 0x3F, 0xA8, 0x13], base: 0)
        XCTAssertTrue(s.isSuperset(of: [0x01, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0C, 0x0D, 0x20]))
        XCTAssertFalse(s.contains(0x02))
    }

    func testReadinessSparkIgnition() throws {
        let r = try XCTUnwrap(OBD2Services.decodeReadiness([0x82, 0x07, 0x65, 0x04], ecu: "7E8"))
        XCTAssertTrue(r.milOn)
        XCTAssertEqual(r.dtcCount, 2)
        XCTAssertFalse(r.compressionIgnition)
        XCTAssertEqual(r.monitors.first { $0.name == "Evaporative System" }?.complete, false)
        XCTAssertEqual(r.monitors.first { $0.name == "Catalyst" }?.complete, true)
    }

    func testVINCanAndKLine() {
        let can = [ECUMessage(source: "7E8", payload: [0x49, 0x02, 0x01] + Array("JTEBU11J105012345".utf8))]
        XCTAssertEqual(OBD2Services.decodeVIN(can), "JTEBU11J105012345")
        let chars = Array("\0\0\0JTEBU11J105012345".utf8)
        var kline: [ECUMessage] = []
        for i in 0..<5 {
            let header: [UInt8] = [0x49, 0x02, UInt8(i + 1)]
            let chunk: [UInt8] = Array(chars[(i * 4)..<(i * 4 + 4)])
            kline.append(ECUMessage(source: "10", payload: header + chunk))
        }
        XCTAssertEqual(OBD2Services.decodeVIN(kline), "JTEBU11J105012345")
    }

    func testMode06() {
        let p: [UInt8] = [0x46, 0x01, 0x85, 0x0A, 0x00, 0x96, 0x00, 0x64, 0x01, 0x2C]
        let r = OBD2Services.decodeMode06(p, ecu: "7E8")
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].value, 150 * 0.122, accuracy: 1e-9)
        XCTAssertTrue(r[0].passed)
    }

    func testFuelEconomy() throws {
        // 1HD-FTE-like: 10 mm³/stroke, 2000 rpm, 6 cylinders -> 3.6 L/h
        let lph = try XCTUnwrap(FuelEconomy.litresPerHour(.injectionVolume(mm3PerStroke: 10, rpm: 2000, cylinders: 6)))
        XCTAssertEqual(lph, 3.6, accuracy: 1e-9)
        XCTAssertNil(FuelEconomy.litresPerHour(.massAirFlow(gramsPerSecond: 20, fuel: .diesel, lambda: nil)))
        XCTAssertEqual(FuelEconomy.litresPer100km(litresPerHour: 6, speedKmh: 60)!, 10, accuracy: 1e-9)
        XCTAssertEqual(FuelEconomy.mpgUS(fromLitresPer100km: 10), 23.52, accuracy: 0.01)
    }

    func testTripComputer() {
        var trip = TripComputer(fuelPricePerLitre: 2)
        trip.maxGap = 120          // one coarse 60 s step for easy arithmetic
        let t0 = Date()
        trip.update(speedKmh: 60, litresPerHour: 6, at: t0)
        trip.update(speedKmh: 60, litresPerHour: 6, at: t0.addingTimeInterval(60))
        XCTAssertEqual(trip.distanceKm, 1, accuracy: 1e-9)
        XCTAssertEqual(trip.fuelLitres, 0.1, accuracy: 1e-9)
        XCTAssertEqual(trip.cost!, 0.2, accuracy: 1e-9)
        trip.update(speedKmh: 60, litresPerHour: 6, at: t0.addingTimeInterval(600))   // gap ignored
        XCTAssertEqual(trip.distanceKm, 1, accuracy: 1e-9)
    }

    func testDTCLibrary() throws {
        var lib = DTCLibrary()
        try lib.add(json: Data(#"{"source":"t","codes":{"P0420":"Catalyst"}}"#.utf8))
        XCTAssertEqual(lib.describe("P0420")?.text, "Catalyst")
        XCTAssertEqual(lib.describe("P1234")?.text, "Manufacturer-specific code")
    }

    func testLandCruiserSpecialFunctionsAreGuidesOnly() throws {
        let p = try XCTUnwrap(ProfileStore.bundledProfiles().first { $0.id == "toyota-lc100-1hdfte-mobd" })
        let fns = try XCTUnwrap(p.specialFunctions)
        XCTAssertEqual(Set(fns.map(\.id)).count, fns.count)
        let tps = try XCTUnwrap(fns.first { $0.id == "tps_reset" })
        XCTAssertEqual(tps.availability, .guide)
        XCTAssertFalse(tps.steps?.isEmpty ?? true)
        XCTAssertEqual(fns.first { $0.id == "adas" }?.availability, .notFitted)
        // Every guide has steps; nothing else claims to be runnable.
        for f in fns where f.availability == .guide { XCTAssertFalse(f.steps?.isEmpty ?? true, f.id) }
    }

    func testBYDProfileUsesBatteryECUWithFlowControl() throws {
        let p = try XCTUnwrap(ProfileStore.bundledProfiles().first { $0.id == "byd-ev" })
        let bms = try XCTUnwrap(p.ecu(id: "bms"))
        XCTAssertEqual(bms.header, "7E7")
        XCTAssertEqual(bms.receiveFilter, "7EF")
        XCTAssertEqual(bms.flowControl?.header, "7E7")
        let soc = try XCTUnwrap(p.request(id: "bms_soc"))
        XCTAssertEqual(soc.command, "22 00 05")
        // 22 00 08 reply 62 00 08 + 0x5E 0x01 → 350 V (little-endian)
        let v = try Formula(XCTUnwrap(p.request(id: "bms_voltage")?.signals?.first?.formula))
        XCTAssertEqual(try v.evaluate(bytes: [0x5E, 0x01]), 350)
        let i = try Formula(XCTUnwrap(p.request(id: "bms_current")?.signals?.first?.formula))
        XCTAssertEqual(try i.evaluate(bytes: [0x88, 0x13]), 0, accuracy: 0.001)   // 5000 → 0 A
        XCTAssertTrue(p.requests.allSatisfy { $0.signals?.allSatisfy { $0.verified == false } ?? true })
    }

    func testMercedesProfileFormulas() throws {
        let p = try XCTUnwrap(ProfileStore.bundledProfiles().first { $0.id == "mercedes-benz" })
        XCTAssertNotNil(p.request(id: "rpm"))   // standard OBD-II is included
        let atf = try Formula(XCTUnwrap(p.request(id: "mb_atf_2130")?.signals?.first?.formula))
        XCTAssertEqual(try atf.evaluate(bytes: Array(repeating: 0, count: 11) + [130]), 80)   // 130 → 80 °C
        let oil = try Formula(XCTUnwrap(p.request(id: "mb_oil_temp")?.signals?.first?.formula))
        XCTAssertEqual(try oil.evaluate(bytes: [200]), 102.2, accuracy: 0.1)   // 200*1.35-54 = 216 °F
    }

    func testVINDecoderDetails() {
        let us = VINDecoder.decode("1HGCM82633A004352")   // a commonly quoted valid example
        XCTAssertEqual(us.checkDigit, .valid)
        XCTAssertEqual(us.modelYear, 2003)
        XCTAssertEqual(us.country, "United States")
        XCTAssertEqual(us.manufacturer, "Honda (USA)")
        let typo = VINDecoder.decode("1HGCM82633A004353")
        XCTAssertEqual(typo.checkDigit, .invalid(expected: "5"))
        XCTAssertFalse(typo.isValid)
        XCTAssertFalse(VINDecoder.decode("JTEBU11J8150I2345").isValid)   // letter I
        let jp = VINDecoder.decode("JTEBU11J815012345")
        XCTAssertEqual(jp.country, "Japan")
        XCTAssertEqual(jp.checkDigit, .notApplicable)
        let ambiguous = VINDecoder.decode("LGXCE4CB0N0012345", currentYear: 2026)
        XCTAssertEqual(ambiguous.modelYear, 2022)
        XCTAssertEqual(ambiguous.alternateModelYear, 1992)
        XCTAssertEqual(ambiguous.suggestedProfiles.first?.id, "byd-ev")
        let frame = VINDecoder.decode("HDJ101-0012345")
        XCTAssertEqual(frame.frameModelName, "Toyota Land Cruiser 100, 1HD-FTE diesel")
        XCTAssertEqual(frame.suggestedProfiles.first?.id, "toyota-lc100-1hdfte-mobd")
        XCTAssertEqual(VINDecoder.decode("WDD2050461F012345").suggestedProfiles.first?.id, "mercedes-benz")
        XCTAssertEqual(VINDecoder.decode("LVVDB21B5RD012345").manufacturer, "Chery (incl. Omoda, Jaecoo, Exeed)")
        XCTAssertEqual(VINDecoder.decode("12345").problems, ["A VIN has 17 characters; this has 5."])
        // Every suggested profile id must exist.
        let ids = Set(ProfileStore.bundledProfiles().map(\.id))
        for v in ["HDJ101-0012345", "LGXCE4CB0N0012345", "WDD2050461F012345", "JTEBU11J815012345"] {
            for sgn in VINDecoder.decode(v).suggestedProfiles { XCTAssertTrue(ids.contains(sgn.id), sgn.id) }
        }
    }

    func testVINDecoderBrands() {
        XCTAssertEqual(VINDecoder.decode("JTEBU11J105012345").manufacturer, "Toyota")
        XCTAssertEqual(VINDecoder.decode("JTHBK1GG0D2012345").manufacturer, "Lexus")
        XCTAssertEqual(VINDecoder.decode("JN1AZ0CP5BT012345").manufacturer, "Nissan")
        XCTAssertEqual(VINDecoder.decode("MA3FZEB1S00123456").manufacturer, "Suzuki (Maruti, India)")
        let byd = VINDecoder.decode("LGXCE4CB0N0012345")
        XCTAssertEqual(byd.manufacturer, "BYD")
        XCTAssertEqual(byd.country, "China")
        XCTAssertEqual(VINDecoder.decode("LC0CE4CB1R0012345").manufacturer, "BYD")
        XCTAssertEqual(VINDecoder.decode("W1K2050461F012345").manufacturer, "Mercedes-Benz")
        XCTAssertEqual(VINDecoder.decode("WDD2050461F012345").manufacturer, "Mercedes-Benz")
        XCTAssertEqual(VINDecoder.decode("JTEBU11J815012345").modelYear, 2001)   // '1' at position 10
        XCTAssertNil(VINDecoder.decode("TOO-SHORT").manufacturer)
    }

    func testAllBundledProfilesLoad() throws {
        let ids = Set(ProfileStore.bundledProfiles().map(\.id))
        XCTAssertTrue(ids.isSuperset(of: ["generic-obd2", "toyota-lc100-1hdfte-mobd", "toyota-mobd-kline"]), "\(ids)")
    }
}
