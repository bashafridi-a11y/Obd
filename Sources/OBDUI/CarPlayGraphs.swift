#if os(iOS)
import CarPlay
import OBDKit
import UIKit

/// CarPlay "Graphs" tab: live trend charts for the gauges chosen for CarPlay.
///
/// Non-navigation CarPlay apps cannot draw their own views; everything is a system template.
/// The charts are therefore drawn into images: a row of graph tiles at the top (the largest
/// image CarPlay allows in a list) and a sparkline on each gauge row. Tapping a tile or row
/// opens that gauge's numbers (now, min, max, trend).
@MainActor
final class CarPlayGraphs {
    let template = CPListTemplate(title: "Graphs", sections: [])

    private let model: AppModel
    private weak var interfaceController: CPInterfaceController?
    private var shownIDs: [String] = []
    private var tileRows: [CPListImageRowItem] = []
    private var rowItems: [String: CPListItem] = [:]
    private var detail: (id: String, template: CPInformationTemplate)?

    /// Samples drawn across a chart (the dashboard keeps 120; ~1 per poll cycle).
    static let capacity = 120

    init(model: AppModel, interfaceController: CPInterfaceController) {
        self.model = model
        self.interfaceController = interfaceController
        template.tabTitle = "Graphs"
        template.tabImage = UIImage(systemName: "chart.xyaxis.line")
        template.emptyViewTitleVariants = ["No gauges chosen"]
        template.emptyViewSubtitleVariants = ["Choose gauges on the Live tab"]
    }

    private var scale: CGFloat {
        let s = interfaceController?.carTraitCollection.displayScale ?? 0
        return s > 0 ? s : 2
    }

    func refresh() {
        let ids = model.layout.carPlaySignalIDs.filter { model.specs[$0] != nil }
        if ids != shownIDs { rebuild(ids) }

        let tileSize = CPListImageRowItem.maximumImageSize
        let perRow = Int(CPMaximumNumberOfGridImages)
        for (r, row) in tileRows.enumerated() {
            let slice = ids.dropFirst(r * perRow).prefix(perRow)
            row.update(slice.compactMap { tile($0, size: tileSize) })
        }
        for id in ids {
            guard let item = rowItems[id], let spec = model.spec(id) else { continue }
            let reading = model.dashboard.readings[id]
            item.setDetailText(rowDetail(spec, reading))
            item.setImage(GraphImage.sparkline(spec: spec, reading: reading, stale: model.dashboard.isStale(id),
                                               size: CPListItem.maximumImageSize, scale: scale))
        }
        if let d = detail, interfaceController?.topTemplate === d.template, let spec = model.spec(d.id) {
            d.template.items = infoItems(spec)
        }
    }

    private func rebuild(_ ids: [String]) {
        shownIDs = ids
        rowItems = [:]
        let perRow = Int(CPMaximumNumberOfGridImages)
        let tileSize = CPListImageRowItem.maximumImageSize
        tileRows = stride(from: 0, to: min(ids.count, perRow * 2), by: perRow).map { start in
            let slice = Array(ids[start..<min(ids.count, start + perRow)])
            let row = CPListImageRowItem(text: start == 0 ? "Last two minutes" : "",
                                         images: slice.compactMap { tile($0, size: tileSize) })
            row.listImageRowHandler = { [weak self] _, index, completion in
                if index < slice.count { self?.showDetail(slice[index]) }
                completion()
            }
            row.handler = { _, completion in completion() }
            return row
        }
        let rows: [CPListItem] = ids.compactMap { id in
            guard let spec = model.spec(id) else { return nil }
            let item = CPListItem(text: spec.name, detailText: "—",
                                  image: GraphImage.sparkline(spec: spec, reading: nil, stale: true,
                                                              size: CPListItem.maximumImageSize, scale: scale))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                self?.showDetail(id)
                completion()
            }
            rowItems[id] = item
            return item
        }
        var sections: [CPListSection] = []
        if !tileRows.isEmpty { sections.append(CPListSection(items: tileRows)) }
        if !rows.isEmpty { sections.append(CPListSection(items: rows, header: "Gauges", sectionIndexTitle: nil)) }
        template.updateSections(sections)
    }

    private func tile(_ id: String, size: CGSize) -> UIImage? {
        guard let spec = model.spec(id) else { return nil }
        return GraphImage.tile(spec: spec, reading: model.dashboard.readings[id], valueText: model.formatted(id),
                               stale: model.dashboard.isStale(id), size: size, scale: scale)
    }

    private func format(_ spec: GaugeSpec, _ v: Double) -> String {
        model.converter.format(v, unit: spec.unit, decimals: spec.decimals)
    }

    private func rowDetail(_ spec: GaugeSpec, _ r: GaugeReading?) -> String {
        guard let r else { return "No data yet" }
        let now = model.formatted(spec.id) + (spec.isWarning(r.value) ? "  ⚠︎" : "")
        return now + "   ↓ " + format(spec, r.minSeen) + "  ↑ " + format(spec, r.maxSeen)
    }

    private func infoItems(_ spec: GaugeSpec) -> [CPInformationItem] {
        guard let r = model.dashboard.readings[spec.id] else {
            return [CPInformationItem(title: "Now", detail: "No data yet")]
        }
        let recent = r.history.filter(\.isFinite)
        let avg = recent.isEmpty ? r.value : recent.reduce(0, +) / Double(recent.count)
        var items = [
            CPInformationItem(title: "Now", detail: model.formatted(spec.id)),
            CPInformationItem(title: "Trend", detail: TrendChart.trend(history: r.history, gauge: spec.range)),
            CPInformationItem(title: "Lowest", detail: format(spec, r.minSeen)),
            CPInformationItem(title: "Highest", detail: format(spec, r.maxSeen)),
            CPInformationItem(title: "Average (recent)", detail: format(spec, avg)),
        ]
        if let w = spec.warnAbove { items.append(CPInformationItem(title: "Warns above", detail: format(spec, w))) }
        if let w = spec.warnBelow { items.append(CPInformationItem(title: "Warns below", detail: format(spec, w))) }
        return items
    }

    private func showDetail(_ id: String) {
        guard let ic = interfaceController, let spec = model.spec(id) else { return }
        let reset = CPTextButton(title: "Reset min/max", textStyle: .normal) { [weak self] _ in
            self?.model.resetStatistics()
            self?.refresh()
        }
        let t = CPInformationTemplate(title: spec.name, layout: .twoColumn, items: infoItems(spec), actions: [reset])
        detail = (id, t)
        ic.pushTemplate(t, animated: true, completion: nil)
    }
}

/// Chart images for CarPlay. Tiles use a fixed dark card so they read the same in the car's
/// light and dark modes; sparklines are a coloured line on a transparent background.
enum GraphImage {
    static func color(_ spec: GaugeSpec, _ v: Double?, stale: Bool) -> UIColor {
        guard let v, !stale else { return .systemGray }
        if spec.isWarning(v) { return .systemRed }
        return spec.fraction(v) > 0.85 ? .systemOrange : .systemGreen
    }

    static func tile(spec: GaugeSpec, reading: GaugeReading?, valueText: String, stale: Bool,
                     size: CGSize, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)
            UIColor(white: 0.12, alpha: 1).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: size.width * 0.1).fill()

            let pad = size.width * 0.07
            let titleFont = UIFont.systemFont(ofSize: size.height * 0.12, weight: .semibold)
            let valueFont = UIFont.monospacedDigitSystemFont(ofSize: size.height * 0.17, weight: .bold)
            let lineColor = color(spec, reading?.value, stale: stale)
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            (spec.name as NSString).draw(
                in: CGRect(x: pad, y: pad * 0.8, width: size.width - 2 * pad, height: titleFont.lineHeight),
                withAttributes: [.font: titleFont, .foregroundColor: UIColor(white: 0.75, alpha: 1), .paragraphStyle: para])
            (valueText as NSString).draw(
                in: CGRect(x: pad, y: pad * 0.8 + titleFont.lineHeight, width: size.width - 2 * pad,
                           height: valueFont.lineHeight),
                withAttributes: [.font: valueFont, .foregroundColor: stale ? UIColor.systemGray : UIColor.white,
                                 .paragraphStyle: para])

            let top = pad * 0.8 + titleFont.lineHeight + valueFont.lineHeight + pad * 0.3
            let plot = CGRect(x: pad, y: top, width: size.width - 2 * pad, height: size.height - top - pad)
            drawChart(c, in: plot, spec: spec, history: reading?.history ?? [], color: lineColor, fill: true)
        }
    }

    static func sparkline(spec: GaugeSpec, reading: GaugeReading?, stale: Bool, size: CGSize, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let side = min(size.width, size.height)
        let s = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: s, format: format).image { ctx in
            let inset = side * 0.08
            drawChart(ctx.cgContext, in: CGRect(origin: .zero, size: s).insetBy(dx: inset, dy: inset * 1.5),
                      spec: spec, history: reading?.history ?? [], color: color(spec, reading?.value, stale: stale),
                      fill: false)
        }
    }

    static func drawChart(_ c: CGContext, in plot: CGRect, spec: GaugeSpec, history: [Double], color: UIColor, fill: Bool) {
        // Baseline so an empty chart still reads as a chart.
        c.setStrokeColor(UIColor.systemGray.withAlphaComponent(0.4).cgColor)
        c.setLineWidth(max(1, plot.height * 0.02))
        c.move(to: CGPoint(x: plot.minX, y: plot.maxY))
        c.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        c.strokePath()

        let range = TrendChart.yRange(history: history, gauge: spec.range)
        for t in [spec.warnAbove, spec.warnBelow] {
            guard let y = TrendChart.level(t, in: range) else { continue }
            let py = plot.maxY - CGFloat(y) * plot.height
            c.saveGState()
            c.setStrokeColor(UIColor.systemRed.withAlphaComponent(0.7).cgColor)
            c.setLineDash(phase: 0, lengths: [plot.width * 0.04, plot.width * 0.03])
            c.move(to: CGPoint(x: plot.minX, y: py))
            c.addLine(to: CGPoint(x: plot.maxX, y: py))
            c.strokePath()
            c.restoreGState()
        }

        let pts = TrendChart.points(history: history, capacity: CarPlayGraphs.capacity, range: range).map {
            CGPoint(x: plot.minX + CGFloat($0.x) * plot.width, y: plot.maxY - CGFloat($0.y) * plot.height)
        }
        guard let first = pts.first, let last = pts.last else { return }
        let path = CGMutablePath()
        path.move(to: first)
        for p in pts.dropFirst() { path.addLine(to: p) }

        if fill, pts.count > 1 {
            let area = path.mutableCopy()!
            area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
            area.addLine(to: CGPoint(x: first.x, y: plot.maxY))
            area.closeSubpath()
            c.addPath(area)
            c.setFillColor(color.withAlphaComponent(0.25).cgColor)
            c.fillPath()
        }
        c.addPath(path)
        c.setStrokeColor(color.cgColor)
        c.setLineWidth(max(1.5, plot.height * 0.05))
        c.setLineJoin(.round)
        c.setLineCap(.round)
        c.strokePath()
        // Current value dot.
        let r = max(2, plot.height * 0.06)
        c.setFillColor(color.cgColor)
        c.fillEllipse(in: CGRect(x: last.x - r, y: last.y - r, width: 2 * r, height: 2 * r))
    }
}
#endif
