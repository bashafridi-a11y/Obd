#if os(iOS) && canImport(CarPlay)
import CarPlay
import Combine
import UIKit
import OBDKit

/// CarPlay "driving task" scene. Driving-task apps may only use list, grid, information,
/// tab bar, alert and action-sheet templates (no custom drawing), so each gauge is a list
/// row with a rendered mini-dial image and the live value. The gauges are the user's
/// CarPlay selection (Settings → CarPlay gauges, or "Choose gauges" on CarPlay itself),
/// falling back to the first dashboard page. A Codes tab reads DTCs. Clearing codes and
/// the terminal/sniffer stay on the phone on purpose. A Trip tab records the drive and
/// hands navigation to Google Maps.
///
/// Info.plist: declare this class for `CPTemplateApplicationSceneSessionRoleApplication`
/// as `OBDUI.CarPlaySceneDelegate`; entitlement `com.apple.developer.carplay-driving-task`.
public final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var cancellables = Set<AnyCancellable>()
    private var model: AppModel { AppModel.shared }

    private let live = CPListTemplate(title: "Live", sections: [])
    private var gaugeItems: [String: CPListItem] = [:]
    private var shownIDs: [String] = []
    private var economyItem: CPListItem?
    private let statusItem = CPListItem(text: "Connect", detailText: nil)
    private var picker: CPListTemplate?
    private let codes = CPListTemplate(title: "Codes", sections: [])
    private var graphs: CarPlayGraphs?
    private var tripTab: CarPlayTrip?
    private var tabs: CPTabBarTemplate?
    private var lastAlertAt: [String: Date] = [:]

    public func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                         didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        live.tabTitle = "Live"
        live.tabImage = UIImage(systemName: "gauge")
        codes.tabTitle = "Codes"
        codes.tabImage = UIImage(systemName: "exclamationmark.triangle")
        codes.emptyViewTitleVariants = ["No trouble codes read"]

        let graphs = CarPlayGraphs(model: model, interfaceController: interfaceController)
        self.graphs = graphs
        let trip = CarPlayTrip(model: model, interfaceController: interfaceController, scene: templateApplicationScene)
        self.tripTab = trip
        let tabs = CPTabBarTemplate(templates: [live, graphs.template, trip.template, codes])
        self.tabs = tabs
        interfaceController.setRootTemplate(tabs, animated: false, completion: nil)

        refreshLive()
        graphs.refresh()
        trip.refresh()
        refreshCodes()

        // CarPlay templates are not reactive; refresh the read-out once a second.
        Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                self?.refreshLive()
                self?.refreshGraphsIfVisible()
                self?.refreshTripIfVisible()
            }
            .store(in: &cancellables)
        // @Published emits before the value is stored; hop to the next run loop turn.
        model.$dtcs.map { _ in () }
            .merge(with: model.$dtcsReadAt.map { _ in () }, model.$activity.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshCodes() }
            .store(in: &cancellables)
        model.$layout.map { _ in () }
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                self.refreshLive()
                self.picker?.updateSections(self.pickerSections())
            }
            .store(in: &cancellables)
        model.$lastWarning.compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] w in self?.showWarning(w) }
            .store(in: &cancellables)
    }

    public func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                         didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        cancellables.removeAll()
        graphs = nil
        tripTab = nil
        tabs = nil
        shownIDs = []
        picker = nil
        self.interfaceController = nil
    }

    // MARK: Graphs

    /// Drawing charts costs more than updating text, so only while the Graphs tab is on screen.
    private func refreshGraphsIfVisible() {
        guard let graphs else { return }
        if #available(iOS 17.0, *), let tabs, tabs.selectedTemplate !== graphs.template { return }
        graphs.refresh()
    }

    private func refreshTripIfVisible() {
        guard let tripTab else { return }
        if #available(iOS 17.0, *), let tabs, tabs.selectedTemplate !== tripTab.template { return }
        tripTab.refresh()
    }

    // MARK: Live

    private func refreshLive() {
        let ids = model.layout.carPlaySignalIDs.filter { model.specs[$0] != nil }
        let economy = model.instantLitresPer100km
        if ids != shownIDs || (economy != nil) != (economyItem != nil) {
            rebuildLive(ids, economy: economy != nil)
        }
        for id in ids {
            guard let item = gaugeItems[id], let spec = model.spec(id) else { continue }
            let reading = model.dashboard.readings[id]
            item.setDetailText(model.formatted(id) + (reading.map { spec.isWarning($0.value) } == true ? "  ⚠︎" : ""))
            item.setImage(GaugeImage.render(spec: spec, value: reading?.value))
        }
        if let economy, let item = economyItem {
            item.setDetailText(model.converter.format(economy, unit: "L/100km", decimals: 1))
        }
        statusItem.setText(model.session == nil ? "Connect" : "Disconnect")
        statusItem.setDetailText(model.activity ?? model.state.displayText)
    }

    private func rebuildLive(_ ids: [String], economy: Bool) {
        shownIDs = ids
        gaugeItems = [:]
        let rows: [CPListItem] = ids.compactMap { id in
            guard let spec = model.spec(id) else { return nil }
            let item = CPListItem(text: spec.name, detailText: "—",
                                  image: GaugeImage.render(spec: spec, value: nil))
            gaugeItems[id] = item
            return item
        }
        var more: [CPListItem] = []
        if economy {
            let e = CPListItem(text: "Economy", detailText: "—", image: UIImage(systemName: "fuelpump"))
            economyItem = e
            more.append(e)
        } else {
            economyItem = nil
        }
        let choose = CPListItem(text: "Choose gauges", detailText: "\(ids.count) of \(DashboardLayout.carPlayLimit) shown",
                                image: UIImage(systemName: "slider.horizontal.3"))
        choose.accessoryType = .disclosureIndicator
        choose.handler = { [weak self] _, completion in
            self?.showPicker()
            completion()
        }
        statusItem.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            Task { @MainActor in
                if self.model.session == nil { await self.model.connect() } else { await self.model.disconnect() }
                completion()
            }
        }
        live.updateSections([
            CPListSection(items: rows.isEmpty ? [CPListItem(text: "No gauges chosen", detailText: "Tap Choose gauges")] : rows),
            CPListSection(items: more + [statusItem, choose]),
        ])
    }

    // MARK: Gauge picker

    private func showPicker() {
        let t = CPListTemplate(title: "Choose gauges", sections: pickerSections())
        picker = t
        interfaceController?.pushTemplate(t, animated: true, completion: nil)
    }

    private func pickerSections() -> [CPListSection] {
        let chosen = model.layout.carPlaySignalIDs
        let items = model.allSpecs.map { spec -> CPListItem in
            let on = chosen.contains(spec.id)
            let item = CPListItem(text: spec.name,
                                  detailText: on ? "Shown (\((chosen.firstIndex(of: spec.id) ?? 0) + 1))" : nil,
                                  image: UIImage(systemName: on ? "checkmark.circle.fill" : "circle"))
            item.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                var l = self.model.layout
                if !l.toggleCarPlay(spec.id) {
                    self.showNotice("Up to \(DashboardLayout.carPlayLimit) gauges fit on CarPlay. Remove one first.")
                }
                self.model.layout = l
                completion()
            }
            return item
        }
        return [CPListSection(items: items, header: "Tap to show or hide. Reorder on the phone in Settings.",
                              sectionIndexTitle: nil)]
    }

    private func showNotice(_ text: String) {
        guard let ic = interfaceController else { return }
        let ok = CPAlertAction(title: "OK", style: .default) { [weak ic] _ in ic?.dismissTemplate(animated: true, completion: nil) }
        ic.presentTemplate(CPAlertTemplate(titleVariants: [text], actions: [ok]), animated: true, completion: nil)
    }

    // MARK: Codes

    private func refreshCodes() {
        let read = CPListItem(text: model.activity == "Reading trouble codes" ? "Reading…" : "Read trouble codes",
                              detailText: model.dtcsReadAt.map { "Last read " + $0.formatted(date: .omitted, time: .shortened) }
                                  ?? (model.session == nil ? "Connect first" : "Not read yet"))
        read.handler = { [weak self] _, completion in
            Task { @MainActor in
                await self?.model.readDTCs()
                completion()
            }
        }
        var sections = [CPListSection(items: [read])]
        if !model.dtcs.isEmpty {
            let items = model.dtcs.map { CPListItem(text: $0.code, detailText: model.describe($0)) }
            sections.append(CPListSection(items: items, header: "Stored (\(model.dtcs.count))", sectionIndexTitle: nil))
        }
        if !model.pendingDTCs.isEmpty {
            let items = model.pendingDTCs.map { CPListItem(text: $0.code, detailText: model.describe($0)) }
            sections.append(CPListSection(items: items, header: "Pending (\(model.pendingDTCs.count))", sectionIndexTitle: nil))
        }
        codes.updateSections(sections)
    }

    // MARK: Alarms

    private func showWarning(_ w: WarningEvent) {
        guard let ic = interfaceController else { return }
        if let last = lastAlertAt[w.signalID], w.date.timeIntervalSince(last) < 60 { return }
        lastAlertAt[w.signalID] = w.date
        let ok = CPAlertAction(title: "OK", style: .default) { [weak ic] _ in
            ic?.dismissTemplate(animated: true, completion: nil)
        }
        let alert = CPAlertTemplate(titleVariants: [w.text, w.name], actions: [ok])
        if ic.presentedTemplate != nil { ic.dismissTemplate(animated: false, completion: nil) }
        ic.presentTemplate(alert, animated: true, completion: nil)
    }
}

/// Mini-dial for a CarPlay list row: a 270° track with the value arc, red when warning.
enum GaugeImage {
    static func render(spec: GaugeSpec, value: Double?) -> UIImage {
        let size = CPListItem.maximumImageSize
        let side = min(size.width, size.height)
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { ctx in
            let c = ctx.cgContext
            let center = CGPoint(x: side / 2, y: side / 2)
            let radius = side / 2 - side * 0.12
            let start = CGFloat.pi * 0.75, sweep = CGFloat.pi * 1.5
            c.setLineWidth(side * 0.14)
            c.setLineCap(.round)
            c.setStrokeColor(UIColor.systemGray.withAlphaComponent(0.45).cgColor)
            c.addArc(center: center, radius: radius, startAngle: start, endAngle: start + sweep, clockwise: false)
            c.strokePath()
            guard let value else { return }
            let f = CGFloat(spec.fraction(value))
            let color: UIColor = spec.isWarning(value) ? .systemRed : (f > 0.85 ? .systemOrange : .systemGreen)
            c.setStrokeColor(color.cgColor)
            c.addArc(center: center, radius: radius, startAngle: start, endAngle: start + max(0.02, sweep * f), clockwise: false)
            c.strokePath()
        }
    }
}
#endif
