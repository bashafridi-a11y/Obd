#if os(iOS)
import SwiftUI
import MapKit
import Charts
import UIKit
import OBDKit

/// Trips tab: record a drive (GPS track, distance, elevation, stops, fuel, manifold pressure),
/// navigate with Google Maps, and review or export saved trips.
public struct TripsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var trips: TripController

    public init(model: AppModel) {
        self.model = model
        self.trips = model.trips
    }

    public var body: some View {
        NavigationStack {
            List {
                navigationSection
                recordingSection
                if let t = trips.current { TripStatsSection(trip: t, converter: model.converter) }
                savedSection
            }
            .navigationTitle("Trips")
        }
    }

    // MARK: Navigation

    private var navigationSection: some View {
        Section {
            TextField("Destination (address or place)", text: $trips.destination)
                .textInputAutocapitalization(.words)
                .submitLabel(.go)
                .onSubmit { trips.navigate() }
            Button {
                trips.navigate()
            } label: {
                Label(trips.googleMapsInstalled ? "Navigate with Google Maps" : "Navigate with Google Maps (web)",
                      systemImage: "location.north.line.fill")
            }
            .disabled(trips.destination.trimmingCharacters(in: .whitespaces).isEmpty)
            if !trips.recentDestinations.isEmpty {
                ForEach(trips.recentDestinations, id: \.self) { d in
                    Button { trips.navigate(to: d) } label: {
                        Label(d, systemImage: "clock.arrow.circlepath").foregroundColor(.primary)
                    }
                }
            }
        } header: {
            Text("Navigate")
        } footer: {
            Text("Directions open in Google Maps (and on the CarPlay screen if Google Maps is installed). "
                 + "Start recording first: the trip keeps recording in the background while you navigate.")
        }
    }

    // MARK: Recording

    private var recordingSection: some View {
        Section {
            if trips.isRecording {
                if let t = trips.current, t.points.count > 1 {
                    TripMapView(trip: t, colorBy: .map).frame(height: 240).listRowInsets(EdgeInsets())
                }
                Button(role: .destructive) { trips.stop() } label: {
                    Label("Stop and save trip", systemImage: "stop.circle.fill")
                }
            } else {
                Button { model.startTripRecording() } label: {
                    Label("Start recording trip", systemImage: "record.circle")
                }
            }
            if trips.authorization == .denied || trips.authorization == .restricted {
                Text("Location access is off. Turn it on in Settings → Privacy → Location Services → OBD.")
                    .font(.footnote).foregroundColor(.red)
            }
            if trips.isRecording && model.session == nil {
                Text("Not connected to the adapter: GPS distance, elevation and stops are recorded, "
                     + "but fuel and manifold pressure need the OBD connection.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        } header: {
            Text(trips.isRecording ? "Recording" : "Record")
        }
    }

    // MARK: Saved

    private var savedSection: some View {
        Section("Saved trips") {
            if trips.saved.isEmpty {
                Text("No trips yet").foregroundColor(.secondary)
            }
            ForEach(trips.saved.filter { $0.id != trips.current?.id }) { t in
                NavigationLink {
                    TripDetailView(model: model, trip: t)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.name)
                        Text(Self.summaryLine(t, model.converter)).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            .onDelete { idx in
                let list = trips.saved.filter { $0.id != trips.current?.id }
                for i in idx { trips.delete(list[i]) }
            }
        }
    }

    static func summaryLine(_ t: RecordedTrip, _ c: DisplayUnitConverter) -> String {
        var parts = [c.format(t.summary.distanceKm, unit: "km", decimals: 1), TripFormat.duration(t.summary.duration)]
        if t.summary.fuelLitres > 0 { parts.append(String(format: "%.1f L", t.summary.fuelLitres)) }
        if t.end == nil { parts.append("unfinished") }
        return parts.joined(separator: " · ")
    }
}

enum TripFormat {
    static func duration(_ s: TimeInterval) -> String {
        let m = Int(s / 60)
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
    }
    static func metres(_ m: Double?) -> String { m.map { "\(Int($0.rounded())) m" } ?? "—" }
    static func kpa(_ v: Double?, _ c: DisplayUnitConverter) -> String { v.map { c.format($0, unit: "kPa", decimals: 0) } ?? "—" }
}

/// The figures the user asked for: distance, elevation, stops, fuel, manifold pressure.
struct TripStatsSection: View {
    let trip: RecordedTrip
    let converter: DisplayUnitConverter

    var body: some View {
        Section("Trip") {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in row(r.0, r.1) }
        }
    }

    private var rows: [(String, String)] {
        let s = trip.summary
        let c = converter
        let avg: String = s.averageMovingSpeedKmh.map { c.format($0, unit: "km/h", decimals: 0) } ?? "—"
        let maxSpeed: String = c.format(s.maxSpeedKmh, unit: "km/h", decimals: 0)
        let moving: String = TripFormat.duration(s.movingTime)
        let stopped: String = TripFormat.duration(s.stoppedTime)
        let gain: String = TripFormat.metres(s.elevationGain)
        let loss: String = TripFormat.metres(s.elevationLoss)
        var fuel = "—"
        if s.fuelLitres > 0 { fuel = String(format: "%.2f L", s.fuelLitres) + (s.fuelIncomplete ? " (gaps)" : "") }
        let economy: String = s.litresPer100km.map { c.format($0, unit: "L/100km", decimals: 1) } ?? "—"
        let mapText: String = [s.mapMinKpa, s.mapAvgKpa, s.mapMaxKpa].map { TripFormat.kpa($0, c) }.joined(separator: " / ")
        var out: [(String, String)] = [
            ("Distance", c.format(s.distanceKm, unit: "km", decimals: 2)),
            ("Time", "\(TripFormat.duration(s.duration))  (moving \(moving))"),
            ("Average / max speed", "\(avg) / \(maxSpeed)"),
            ("Stops", "\(s.stopCount)  (\(stopped) stopped)"),
            ("Elevation gain / loss", "+\(gain) / −\(loss)"),
            ("Altitude min / max", "\(TripFormat.metres(s.minAltitude)) / \(TripFormat.metres(s.maxAltitude))"),
            ("Fuel used", fuel),
            ("Economy", economy),
            ("Manifold pressure min / avg / max", mapText),
        ]
        if let b = s.boostMaxKpa { out.append(("Peak boost", c.format(b, unit: "kPa", decimals: 0))) }
        return out
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }
}

struct TripDetailView: View {
    @ObservedObject var model: AppModel
    let trip: RecordedTrip
    @State private var colorBy: TripMapView.ColorBy = .map
    @State private var name = ""

    var body: some View {
        List {
            if trip.points.count > 1 {
                Section {
                    Picker("Colour track by", selection: $colorBy) {
                        ForEach(TripMapView.ColorBy.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    TripMapView(trip: trip, colorBy: colorBy).frame(height: 300).listRowInsets(EdgeInsets())
                }
            }
            TripStatsSection(trip: trip, converter: model.converter)
            TripChartsSection(trip: trip)
            if !trip.stops.isEmpty {
                Section("Stops") {
                    ForEach(Array(trip.stops.enumerated()), id: \.offset) { i, s in
                        Button {
                            if let u = MapsLink.googleMaps(latitude: s.latitude, longitude: s.longitude, app: model.trips.googleMapsInstalled) {
                                UIApplication.shared.open(u)
                            }
                        } label: {
                            HStack {
                                Text("\(i + 1). " + s.start.formatted(date: .omitted, time: .shortened)).foregroundColor(.primary)
                                Spacer()
                                Text(TripFormat.duration(s.duration)).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            Section("Export") {
                ShareLink(item: TripFile.write(trip, ext: "gpx", TripExport.gpx(trip))) {
                    Label("GPX (Google Earth, Strava, My Maps)", systemImage: "square.and.arrow.up")
                }
                ShareLink(item: TripFile.write(trip, ext: "csv", TripExport.csv(trip))) {
                    Label("CSV (spreadsheet)", systemImage: "tablecells")
                }
                if let last = trip.points.last {
                    Button {
                        if let u = MapsLink.googleMaps(latitude: last.latitude, longitude: last.longitude, app: model.trips.googleMapsInstalled) {
                            UIApplication.shared.open(u)
                        }
                    } label: { Label("Directions to the end point in Google Maps", systemImage: "map") }
                }
            }
            Section("Name") {
                TextField("Trip name", text: $name).onSubmit { model.trips.rename(trip, to: name) }
            }
        }
        .navigationTitle(trip.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { name = trip.name }
    }
}

enum TripFile {
    static func write(_ t: RecordedTrip, ext: String, _ text: String) -> URL {
        let safe = t.name.replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "-", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).\(ext)")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

/// Elevation, manifold pressure and speed against distance.
struct TripChartsSection: View {
    let trip: RecordedTrip

    private struct P: Identifiable { let id: Int; let km: Double; let v: Double }

    private func series(_ value: (TripPoint) -> Double?) -> [P] {
        let pts = trip.points
        let step = max(1, pts.count / 400)
        return stride(from: 0, to: pts.count, by: step).compactMap { i in
            value(pts[i]).map { P(id: i, km: pts[i].distanceKm, v: $0) }
        }
    }

    var body: some View {
        let elevation = series { $0.altitude }
        let map = series { $0.mapKpa }
        let speed = series { $0.speedKmh }
        Section("Charts") {
            if elevation.count > 1 { chart("Elevation (m)", elevation, .brown) }
            if map.count > 1 { chart("Manifold pressure (kPa)", map, .orange) }
            if speed.count > 1 { chart("Speed (km/h)", speed, .blue) }
            if elevation.count < 2 && map.count < 2 && speed.count < 2 {
                Text("Not enough data for charts yet").foregroundColor(.secondary)
            }
        }
    }

    private func chart(_ title: String, _ data: [P], _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            Chart(data) { p in
                LineMark(x: .value("km", p.km), y: .value(title, p.v))
                    .foregroundStyle(color)
            }
            .chartXAxisLabel("km")
            .chartYScale(domain: .automatic(includesZero: false))
            .frame(height: 140)
        }
        .padding(.vertical, 4)
    }
}

/// Recorded track on a map (MapKit: shows the drive; navigation itself is Google Maps).
struct TripMapView: UIViewRepresentable {
    enum ColorBy: String, CaseIterable, Identifiable {
        case map, speed, elevation
        var id: String { rawValue }
        var label: String { self == .map ? "Manifold" : self == .speed ? "Speed" : "Elevation" }
    }

    let trip: RecordedTrip
    var colorBy: ColorBy

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let v = MKMapView()
        v.delegate = context.coordinator
        v.showsUserLocation = true
        v.pointOfInterestFilter = .excludingAll
        return v
    }

    func updateUIView(_ v: MKMapView, context: Context) {
        let key = "\(trip.id)-\(trip.points.count)-\(colorBy.rawValue)"
        guard context.coordinator.shownKey != key else { return }
        let first = context.coordinator.shownKey == nil
        context.coordinator.shownKey = key
        v.removeOverlays(v.overlays)
        v.removeAnnotations(v.annotations.filter { !($0 is MKUserLocation) })

        let pts = trip.points
        guard pts.count > 1 else { return }
        let values: [Double?] = pts.map {
            switch colorBy {
            case .map: return $0.mapKpa
            case .speed: return $0.speedKmh
            case .elevation: return $0.altitude
            }
        }
        let known = values.compactMap { $0 }
        let lo = known.min() ?? 0, hi = known.max() ?? 1
        // One polyline per run of the same colour band keeps overlays few.
        var i = 0
        while i < pts.count - 1 {
            let band = Self.band(values[i], lo, hi)
            var coords = [CLLocationCoordinate2D(latitude: pts[i].latitude, longitude: pts[i].longitude)]
            var j = i + 1
            while j < pts.count {
                coords.append(CLLocationCoordinate2D(latitude: pts[j].latitude, longitude: pts[j].longitude))
                if Self.band(values[j], lo, hi) != band || j == pts.count - 1 { break }
                j += 1
            }
            let line = BandPolyline(coordinates: coords, count: coords.count)
            line.band = band
            v.addOverlay(line)
            i = j
        }
        for (n, s) in trip.stops.enumerated() {
            let a = MKPointAnnotation()
            a.coordinate = CLLocationCoordinate2D(latitude: s.latitude, longitude: s.longitude)
            a.title = "Stop \(n + 1)"
            a.subtitle = TripFormat.duration(s.duration)
            v.addAnnotation(a)
        }
        if first || trip.end != nil {
            let rect = v.overlays.reduce(MKMapRect.null) { $0.union($1.boundingMapRect) }
            v.setVisibleMapRect(rect, edgePadding: UIEdgeInsets(top: 30, left: 30, bottom: 30, right: 30), animated: false)
        }
    }

    /// 0…4 from low to high; -1 when the point has no value.
    static func band(_ v: Double?, _ lo: Double, _ hi: Double) -> Int {
        guard let v else { return -1 }
        guard hi > lo else { return 0 }
        return min(4, Int((v - lo) / (hi - lo) * 5))
    }

    final class BandPolyline: MKPolyline { var band = -1 }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var shownKey: String?
        static let colors: [UIColor] = [.systemBlue, .systemTeal, .systemGreen, .systemOrange, .systemRed]

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            let r = MKPolylineRenderer(overlay: overlay)
            let band = (overlay as? BandPolyline)?.band ?? -1
            r.strokeColor = band < 0 ? .systemGray : Self.colors[band]
            r.lineWidth = 5
            return r
        }
    }
}
#endif
