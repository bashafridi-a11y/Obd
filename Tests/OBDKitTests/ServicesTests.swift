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

    func testVINDecoderBrands() {
        XCTAssertEqual(VINDecoder.decode("JTEBU11J105012345").manufacturer, "Toyota")
        XCTAssertEqual(VINDecoder.decode("JTHBK1GG0D2012345").manufacturer, "Lexus")
        XCTAssertEqual(VINDecoder.decode("JN1AZ0CP5BT012345").manufacturer, "Nissan")
        XCTAssertEqual(VINDecoder.decode("MA3FZEB1S00123456").manufacturer, "Suzuki (Maruti, India)")
        let byd = VINDecoder.decode("LGXCE4CB0N0012345")
        XCTAssertEqual(byd.manufacturer, "BYD")
        XCTAssertEqual(byd.country, "China")
        XCTAssertEqual(VINDecoder.decode("JTEBU11J815012345").modelYear, 2001)   // '1' at position 10
        XCTAssertNil(VINDecoder.decode("TOO-SHORT").manufacturer)
    }

    func testAllBundledProfilesLoad() throws {
        let ids = Set(ProfileStore.bundledProfiles().map(\.id))
        XCTAssertTrue(ids.isSuperset(of: ["generic-obd2", "toyota-lc100-1hdfte-mobd", "toyota-mobd-kline"]), "\(ids)")
    }
}
