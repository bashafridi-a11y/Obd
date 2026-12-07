#if os(iOS) && canImport(CarPlay)
import CarPlay
import Combine
import UIKit
import OBDKit

/// CarPlay "driving task" scene. Driving-task apps may only use list, grid, information,
/// tab bar, alert and action-sheet templates, so the CarPlay UI is a glanceable read-out:
/// a Live tab with the first dashboard page as text, and a Codes tab that can read DTCs.
/// Clearing codes and the terminal/sniffer stay on the phone on purpose.
///
/// Info.plist: declare this class for `CPTemplateApplicationSceneSessionRoleApplication`
/// as `OBDUI.CarPlaySceneDelegate`; entitlement `com.apple.developer.carplay-driving-task`.
public final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var cancellables = Set<AnyCancellable>()
    private var model: AppModel { AppModel.shared }

    private let live = CPInformationTemplate(title: "Live", layout: .twoColumn, items: [], actions: [])
    private let codes = CPListTemplate(title: "Codes", sections: [])
    private var actionTitle = ""
    private var lastAlertAt: [String: Date] = [:]

    public func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                         didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        live.tabTitle = "Live"
        live.tabImage = UIImage(systemName: "gauge")
        codes.tabTitle = "Codes"
        codes.tabImage = UIImage(systemName: "exclamationmark.triangle")
        codes.emptyViewTitleVariants = ["No trouble codes read"]

        let tabs = CPTabBarTemplate(templates: [live, codes])
        interfaceController.setRootTemplate(tabs, animated: false, completion: nil)

        refreshLive()
        refreshCodes()

        // CarPlay templates are not reactive; refresh the read-out once a second.
        Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refreshLive() }
            .store(in: &cancellables)
        // @Published emits before the value is stored; hop to the next run loop turn.
        model.$dtcs.map { _ in () }
            .merge(with: model.$dtcsReadAt.map { _ in () }, model.$activity.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshCodes() }
            .store(in: &cancellables)
        model.$lastWarning.compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] w in self?.showWarning(w) }
            .store(in: &cancellables)
    }

    public func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                         didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        cancellables.removeAll()
        self.interfaceController = nil
    }

    // MARK: Live

    private func refreshLive() {
        let ids = model.layout.pages.first ?? []
        var items = ids.prefix(8).compactMap { id -> CPInformationItem? in
            guard let spec = model.specs[id] else { return nil }
            return CPInformationItem(title: spec.name, detail: model.formatted(id))
        }
        if let l100 = model.instantLitresPer100km {
            items.append(CPInformationItem(title: "Economy", detail: model.converter.format(l100, unit: "L/100km", decimals: 1)))
        }
        items.append(CPInformationItem(title: "Status", detail: model.activity ?? model.state.displayText))
        live.items = items

        let title = model.session == nil ? "Connect" : "Disconnect"
        if title != actionTitle {
            actionTitle = title
            live.actions = [CPTextButton(title: title, textStyle: model.session == nil ? .confirm : .normal) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    if self.model.session == nil { await self.model.connect() } else { await self.model.disconnect() }
                }
            }]
        }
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
#endif
