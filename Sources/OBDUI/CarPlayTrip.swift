#if os(iOS)
import CarPlay
import OBDKit
import UIKit

/// CarPlay "Trip" tab: start/stop recording, live trip figures with elevation and manifold
/// pressure profiles, and navigation handed to Google Maps.
///
/// A driving-task app cannot show its own map on CarPlay (that needs Apple's separate
/// CarPlay navigation entitlement), so "Navigate" opens the Google Maps CarPlay app with
/// directions while this app keeps recording in the background. CarPlay has no keyboard:
/// destinations are the recent ones typed on the phone (Trips tab).
@MainActor
final class CarPlayTrip {
    let template = CPListTemplate(title: "Trip", sections: [])

    private let model: AppModel
    private weak var interfaceController: CPInterfaceController?
    private weak var scene: CPTemplateApplicationScene?
    private var trips: TripController { model.trips }

    private let recordItem = CPListItem(text: "Start recording", detailText: nil, image: UIImage(systemName: "record.circle"))
    private let navigateItem = CPListItem(text: "Navigate with Google Maps", detailText: nil,
                                          image: UIImage(systemName: "location.north.line.fill"))
    private let distanceItem = CPListItem(text: "Distance", detailText: "—", image: UIImage(systemName: "road.lanes"))
    private let timeItem = CPListItem(text: "Time", detailText: "—", image: UIImage(systemName: "clock"))
    private let stopsItem = CPListItem(text: "Stops", detailText: "—", image: UIImage(systemName: "parkingsign.circle"))
    private let elevationItem = CPListItem(text: "Elevation", detailText: "—", image: nil)
    private let fuelItem = CPListItem(text: "Fuel used", detailText: "—", image: UIImage(systemName: "fuelpump"))
    private let mapItem = CPListItem(text: "Manifold pressure", detailText: "—", image: nil)
    private var built = false

    init(model: AppModel, interfaceController: CPInterfaceController, scene: CPTemplateApplicationScene) {
        self.model = model
        self.interfaceController = interfaceController
        self.scene = scene
        template.tabTitle = "Trip"
        template.tabImage = UIImage(systemName: "map")

        recordItem.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            if self.trips.isRecording { self.trips.stop() } else { self.model.startTripRecording() }
            self.refresh()
            completion()
        }
        navigateItem.accessoryType = .disclosureIndicator
        navigateItem.handler = { [weak self] _, completion in
            self?.showDestinations()
            completion()
        }
    }

    private var scale: CGFloat {
        let s = interfaceController?.carTraitCollection.displayScale ?? 0
        return s > 0 ? s : 2
    }

    func refresh() {
        if !built {
            built = true
            template.updateSections([
                CPListSection(items: [recordItem, navigateItem]),
                CPListSection(items: [distanceItem, timeItem, stopsItem, elevationItem, fuelItem, mapItem],
                              header: "This trip", sectionIndexTitle: nil),
            ])
        }
        recordItem.setText(trips.isRecording ? "Stop and save trip" : "Start recording")
        recordItem.setImage(UIImage(systemName: trips.isRecording ? "stop.circle.fill" : "record.circle"))
        recordItem.setDetailText(trips.isRecording
            ? (model.session == nil ? "Recording GPS · adapter not connected" : "Recording GPS and engine data")
            : "Distance, elevation, stops, fuel, manifold pressure")
        navigateItem.setDetailText(trips.destination.isEmpty ? "Choose a recent destination" : trips.destination)

        guard let t = trips.current ?? trips.saved.first else {
            for i in [distanceItem, timeItem, stopsItem, elevationItem, fuelItem, mapItem] { i.setDetailText("—") }
            return
        }
        let c = model.converter
        let s = t.summary
        let avg: String = s.averageMovingSpeedKmh.map { " · avg " + c.format($0, unit: "km/h", decimals: 0) } ?? ""
        distanceItem.setDetailText(c.format(s.distanceKm, unit: "km", decimals: 1) + avg)
        let moving: String = TripFormat.duration(s.movingTime)
        timeItem.setDetailText("\(TripFormat.duration(s.duration)) · moving \(moving)")
        let stoppedNow: String = trips.recorder?.currentStop != nil ? " · stopped now" : ""
        stopsItem.setDetailText("\(s.stopCount) · \(TripFormat.duration(s.stoppedTime)) stopped\(stoppedNow)")
        let gain: String = TripFormat.metres(s.elevationGain), loss: String = TripFormat.metres(s.elevationLoss)
        let altNow: String = TripFormat.metres(t.points.last?.altitude)
        elevationItem.setDetailText("+\(gain) / −\(loss) · now \(altNow)")
        elevationItem.setImage(Self.profile(t.points.map { $0.altitude }, color: .systemBrown,
                                            size: CPListItem.maximumImageSize, scale: scale))
        var fuel = "—"
        if s.fuelLitres > 0 {
            let economy: String = s.litresPer100km.map { " · " + c.format($0, unit: "L/100km", decimals: 1) } ?? ""
            fuel = String(format: "%.2f L", s.fuelLitres) + economy
        }
        fuelItem.setDetailText(fuel)
        var mapText = "—"
        if s.mapMaxKpa != nil {
            let now: String = TripFormat.kpa(t.points.last?.mapKpa, c)
            let mx: String = TripFormat.kpa(s.mapMaxKpa, c), av: String = TripFormat.kpa(s.mapAvgKpa, c)
            mapText = "now \(now) · max \(mx) · avg \(av)"
        }
        mapItem.setDetailText(mapText)
        mapItem.setImage(Self.profile(t.points.map { $0.mapKpa }, color: .systemOrange,
                                      size: CPListItem.maximumImageSize, scale: scale))
    }

    // MARK: Navigation

    private func showDestinations() {
        var items: [CPListItem] = []
        for d in trips.recentDestinations {
            let item = CPListItem(text: d, detailText: nil, image: UIImage(systemName: "mappin.circle"))
            item.handler = { [weak self] _, completion in
                self?.navigate(to: d)
                completion()
            }
            items.append(item)
        }
        let t = CPListTemplate(title: "Navigate", sections: [CPListSection(items: items)])
        t.emptyViewTitleVariants = ["No destinations yet"]
        t.emptyViewSubtitleVariants = ["Type a destination on the phone in Trips"]
        interfaceController?.pushTemplate(t, animated: true, completion: nil)
    }

    private func navigate(to place: String) {
        trips.rememberDestination(place)
        guard trips.googleMapsInstalled, let url = MapsLink.googleMaps(destination: place, app: true) else {
            alert("Install Google Maps on the phone to navigate on CarPlay.")
            return
        }
        if !trips.isRecording { model.startTripRecording() }
        scene?.open(url, options: nil) { [weak self] ok in
            if !ok { Task { @MainActor in self?.alert("Could not open Google Maps.") } }
        }
    }

    private func alert(_ text: String) {
        guard let ic = interfaceController else { return }
        let ok = CPAlertAction(title: "OK", style: .default) { [weak ic] _ in ic?.dismissTemplate(animated: true, completion: nil) }
        ic.presentTemplate(CPAlertTemplate(titleVariants: [text], actions: [ok]), animated: true, completion: nil)
    }

    // MARK: Images

    /// A filled profile of a whole trip (elevation, manifold pressure) for a list row.
    static func profile(_ values: [Double?], color: UIColor, size: CGSize, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let side = min(size.width, size.height)
        let s = CGSize(width: side, height: side)
        let v = values.compactMap { $0 }
        return UIGraphicsImageRenderer(size: s, format: format).image { ctx in
            let c = ctx.cgContext
            let plot = CGRect(origin: .zero, size: s).insetBy(dx: side * 0.08, dy: side * 0.14)
            c.setStrokeColor(UIColor.systemGray.withAlphaComponent(0.4).cgColor)
            c.setLineWidth(1)
            c.move(to: CGPoint(x: plot.minX, y: plot.maxY))
            c.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
            c.strokePath()
            guard v.count > 1, let lo = v.min(), let hi = v.max() else { return }
            let span = max(hi - lo, 1)
            let step = max(1, v.count / 60)
            let sampled = stride(from: 0, to: v.count, by: step).map { v[$0] }
            let pts = sampled.enumerated().map { i, y in
                CGPoint(x: plot.minX + CGFloat(i) / CGFloat(max(sampled.count - 1, 1)) * plot.width,
                        y: plot.maxY - CGFloat((y - lo) / span) * plot.height)
            }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: pts[0].x, y: plot.maxY))
            for p in pts { path.addLine(to: p) }
            path.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: plot.maxY))
            path.closeSubpath()
            c.addPath(path)
            c.setFillColor(color.withAlphaComponent(0.35).cgColor)
            c.fillPath()
            c.setStrokeColor(color.cgColor)
            c.setLineWidth(max(1.5, side * 0.03))
            c.addLines(between: pts)
            c.strokePath()
        }
    }
}
#endif
