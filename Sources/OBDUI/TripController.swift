#if os(iOS)
import Foundation
import CoreLocation
import Combine
import OBDKit
#if canImport(UIKit)
import UIKit
#endif

/// Records trips (GPS + engine data) and hands navigation to Google Maps.
/// Shared by the phone UI and CarPlay; OBD samples arrive from `AppModel`.
@MainActor
public final class TripController: NSObject, ObservableObject {
    /// Signals polled while recording, on top of the dashboard's (unknown ids are skipped
    /// by the poll planner, so one list serves every profile).
    static let signalIDs = ["vehicle_speed", "engine_rpm", "boost_map", "map_kpa", "boost", "baro",
                            "fuel_rate", "injection_volume", "maf", "maf_gs", "lambda"]

    @Published public private(set) var recorder: TripRecorder?
    @Published public private(set) var saved: [RecordedTrip] = []
    @Published public private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var lastFix: CLLocation?
    @Published public var destination: String = UserDefaults.standard.string(forKey: "trip.destination") ?? "" {
        didSet { UserDefaults.standard.set(destination, forKey: "trip.destination") }
    }
    @Published public private(set) var recentDestinations: [String] =
        UserDefaults.standard.stringArray(forKey: "trip.recentDestinations") ?? []

    /// Called when recording starts or stops, so the model can change what it polls.
    var onRecordingChanged: (() -> Void)?

    public var isRecording: Bool { recorder != nil }
    public var current: RecordedTrip? { recorder?.trip }

    private let manager = CLLocationManager()
    private let store = TripStore()
    private var lastAutosave = Date.distantPast

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .automotiveNavigation
        manager.distanceFilter = 5
        manager.pausesLocationUpdatesAutomatically = false
        authorization = manager.authorizationStatus
        saved = store.all()
    }

    // MARK: Recording

    public func start(vehicle: String?) {
        guard recorder == nil else { return }
        let name = "Trip " + Date().formatted(date: .abbreviated, time: .shortened)
        recorder = TripRecorder(name: name, vehicle: vehicle,
                                destinationName: destination.isEmpty ? nil : destination)
        if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
        // Keeps recording with the screen off or another app (Google Maps) in front.
        // Needs UIBackgroundModes "location" in Info.plist.
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
        onRecordingChanged?()
    }

    @discardableResult
    public func stop() -> RecordedTrip? {
        guard var r = recorder else { return nil }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
        let trip = r.finish()
        recorder = nil
        if !trip.points.isEmpty || trip.summary.fuelLitres > 0 { try? store.save(trip) }
        saved = store.all()
        onRecordingChanged?()
        return trip
    }

    public func delete(_ trip: RecordedTrip) {
        store.delete(trip.id)
        saved = store.all()
    }

    public func rename(_ trip: RecordedTrip, to name: String) {
        var t = trip
        t.name = name
        try? store.save(t)
        saved = store.all()
    }

    /// Engine data from the poller (already on the main actor, ~10 Hz batches).
    func ingest(_ sample: SignalSample, litresPerHour: Double??) {
        guard recorder != nil else { return }
        recorder?.addOBD(sample.signalID, value: sample.value, at: sample.timestamp)
        if let lph = litresPerHour { recorder?.addFuelRate(lph, at: sample.timestamp) }
    }

    private func autosave() {
        guard let t = recorder?.trip, Date().timeIntervalSince(lastAutosave) > 30 else { return }
        lastAutosave = Date()
        try? store.save(t)   // an unfinished trip survives the app being killed
    }

    // MARK: Navigation (Google Maps)

    public var googleMapsInstalled: Bool {
        #if canImport(UIKit)
        guard let u = URL(string: "comgooglemaps://") else { return false }
        return UIApplication.shared.canOpenURL(u)   // needs LSApplicationQueriesSchemes comgooglemaps
        #else
        return false
        #endif
    }

    /// The URL for the current destination: the Google Maps app when installed, else the web.
    public func navigationURL(to place: String? = nil) -> URL? {
        MapsLink.googleMaps(destination: place ?? destination, app: googleMapsInstalled)
    }

    public func rememberDestination(_ place: String) {
        let p = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        destination = p
        recentDestinations = ([p] + recentDestinations.filter { $0.caseInsensitiveCompare(p) != .orderedSame }).prefix(8).map { $0 }
        UserDefaults.standard.set(recentDestinations, forKey: "trip.recentDestinations")
        if recorder?.trip.destinationName == nil { recorder?.setDestination(p) }
    }

    #if canImport(UIKit)
    /// Opens Google Maps with driving directions (phone). Recording carries on in the background.
    public func navigate(to place: String? = nil) {
        rememberDestination(place ?? destination)
        guard let url = navigationURL(to: place) else { return }
        UIApplication.shared.open(url)
    }
    #endif
}

extension TripController: CLLocationManagerDelegate {
    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.authorization = status }
    }

    nonisolated public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in
            for l in locations {
                self.lastFix = l
                self.recorder?.addLocation(latitude: l.coordinate.latitude, longitude: l.coordinate.longitude,
                                           altitude: l.verticalAccuracy >= 0 ? l.altitude : nil,
                                           horizontalAccuracy: l.horizontalAccuracy,
                                           verticalAccuracy: l.verticalAccuracy,
                                           speedMps: l.speed, at: l.timestamp)
            }
            self.autosave()
        }
    }

    nonisolated public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
#endif
