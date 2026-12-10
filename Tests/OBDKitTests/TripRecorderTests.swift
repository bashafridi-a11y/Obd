import XCTest
@testable import OBDKit

final class TripRecorderTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// ~111 m per 0.001° of latitude.
    func drive(_ r: inout TripRecorder, from: Int, to: Int, lat0: Double, speed: Double, alt: (Int) -> Double = { _ in 100 }) {
        for i in from...to {
            let lat = lat0 + Double(i - from) * speed / 3.6 / 111_195
            r.addLocation(latitude: lat, longitude: 55, altitude: alt(i), horizontalAccuracy: 5, verticalAccuracy: 3,
                          speedMps: speed / 3.6, at: t0.addingTimeInterval(Double(i)))
        }
    }

    func testDistanceHaversine() {
        let d = TripRecorder.distanceMetres(25, 55, 25.001, 55)
        XCTAssertEqual(d, 111.2, accuracy: 0.5)
    }

    func testDistanceAndStops() {
        var r = TripRecorder(name: "t", start: t0)
        drive(&r, from: 0, to: 100, lat0: 25, speed: 36)          // 100 s at 10 m/s ≈ 1 km
        let lat = r.trip.points.last!.latitude
        for i in 101...160 {                                         // 60 s parked, GPS jitter
            r.addLocation(latitude: lat + (i % 2 == 0 ? 0.00002 : 0), longitude: 55, altitude: 100,
                          horizontalAccuracy: 5, verticalAccuracy: 3, speedMps: 0, at: t0.addingTimeInterval(Double(i)))
        }
        drive(&r, from: 161, to: 200, lat0: lat, speed: 36)
        let trip = r.finish(at: t0.addingTimeInterval(200))
        XCTAssertEqual(trip.summary.distanceKm, 1.39, accuracy: 0.03)
        XCTAssertEqual(trip.stops.count, 1)
        XCTAssertEqual(trip.stops[0].duration, 61, accuracy: 2)
        XCTAssertEqual(trip.summary.stoppedTime, 60, accuracy: 3)
        XCTAssertEqual(trip.summary.maxSpeedKmh, 36, accuracy: 0.1)
    }

    func testShortStopNotListed() {
        var r = TripRecorder(name: "t", start: t0)
        drive(&r, from: 0, to: 10, lat0: 25, speed: 36)
        let lat = r.trip.points.last!.latitude
        for i in 11...20 {
            r.addLocation(latitude: lat, longitude: 55, altitude: 100, horizontalAccuracy: 5, verticalAccuracy: 3,
                          speedMps: 0, at: t0.addingTimeInterval(Double(i)))
        }
        drive(&r, from: 21, to: 30, lat0: lat, speed: 36)
        XCTAssertEqual(r.finish(at: t0.addingTimeInterval(30)).stops.count, 0)
    }

    func testElevationIgnoresNoise() {
        var r = TripRecorder(name: "t", start: t0)
        // ±2 m noise on a flat road, then a 50 m climb and a 20 m descent.
        drive(&r, from: 0, to: 100, lat0: 25, speed: 36) { i in 100 + (i % 2 == 0 ? 2 : -2) }
        drive(&r, from: 101, to: 150, lat0: 25.01, speed: 36) { i in 100 + Double(i - 100) }
        drive(&r, from: 151, to: 170, lat0: 25.02, speed: 36) { i in 150 - Double(i - 150) }
        let s = r.finish(at: t0.addingTimeInterval(170)).summary
        XCTAssertEqual(s.elevationGain, 50, accuracy: 6)
        XCTAssertEqual(s.elevationLoss, 20, accuracy: 6)
        XCTAssertEqual(s.maxAltitude, 150)
    }

    func testFuelAndManifoldPressure() {
        var r = TripRecorder(name: "t", start: t0)
        for i in 0...360 {
            let t = t0.addingTimeInterval(Double(i))
            r.addFuelRate(10, at: t)                                  // 10 L/h for 6 min = 1 L
            r.addOBD("boost_map", value: i < 180 ? 100 : 200, at: t)
        }
        r.addLocation(latitude: 25, longitude: 55, altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 3,
                      speedMps: 10, at: t0.addingTimeInterval(360))
        let trip = r.finish(at: t0.addingTimeInterval(360))
        XCTAssertEqual(trip.summary.fuelLitres, 1, accuracy: 0.01)
        XCTAssertFalse(trip.summary.fuelIncomplete)
        XCTAssertEqual(trip.summary.mapMinKpa, 100)
        XCTAssertEqual(trip.summary.mapMaxKpa, 200)
        XCTAssertEqual(trip.summary.mapAvgKpa!, 150, accuracy: 1)
        XCTAssertEqual(trip.points.last?.mapKpa, 200)
    }

    func testFuelGapMarkedIncomplete() {
        var r = TripRecorder(name: "t", start: t0)
        r.addFuelRate(10, at: t0)
        r.addFuelRate(10, at: t0.addingTimeInterval(60))
        XCTAssertTrue(r.trip.summary.fuelIncomplete)
        XCTAssertEqual(r.trip.summary.fuelLitres, 0)
    }

    func testInaccurateFixesIgnored() {
        var r = TripRecorder(name: "t", start: t0)
        r.addLocation(latitude: 25, longitude: 55, altitude: nil, horizontalAccuracy: 5, verticalAccuracy: -1, speedMps: 10, at: t0)
        r.addLocation(latitude: 26, longitude: 55, altitude: nil, horizontalAccuracy: 500, verticalAccuracy: -1, speedMps: 10, at: t0.addingTimeInterval(1))
        XCTAssertEqual(r.trip.points.count, 1)
        XCTAssertEqual(r.trip.summary.distanceKm, 0)
    }

    func testExportAndStore() throws {
        var r = TripRecorder(name: "Dubai <run>", start: t0)
        r.addOBD("boost_map", value: 150, at: t0)
        drive(&r, from: 0, to: 5, lat0: 25, speed: 36)
        let trip = r.finish(at: t0.addingTimeInterval(5))
        let gpx = TripExport.gpx(trip)
        XCTAssertTrue(gpx.contains("<name>Dubai &lt;run&gt;</name>"))
        XCTAssertEqual(gpx.components(separatedBy: "<trkpt").count - 1, 6)
        XCTAssertTrue(gpx.contains("<obd:map>150.0</obd:map>"))
        let csv = TripExport.csv(trip).split(separator: "\n")
        XCTAssertEqual(csv.count, 7)
        XCTAssertTrue(csv[0].hasPrefix("time,latitude"))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = TripStore(directory: dir)
        try store.save(trip)
        XCTAssertEqual(store.all(), [trip])
        store.delete(trip.id)
        XCTAssertTrue(store.all().isEmpty)
    }

    func testNavigationLinks() {
        let g = MapsLink.googleMaps(destination: "Burj Khalifa, Dubai", app: true)
        XCTAssertEqual(g?.absoluteString, "comgooglemaps://?daddr=Burj%20Khalifa,%20Dubai&directionsmode=driving")
        let w = MapsLink.googleMaps(destination: "Burj Khalifa, Dubai", app: false)
        XCTAssertEqual(w?.absoluteString, "https://www.google.com/maps/dir/?api=1&destination=Burj%20Khalifa,%20Dubai&travelmode=driving")
        let c = MapsLink.googleMaps(latitude: 25.1972, longitude: 55.2744, app: true)
        XCTAssertEqual(c?.absoluteString, "comgooglemaps://?daddr=25.1972,55.2744&directionsmode=driving")
    }
}
