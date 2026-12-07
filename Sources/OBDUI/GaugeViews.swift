#if os(iOS)
import SwiftUI
import OBDKit

/// Values a gauge needs, already unit-converted.
struct GaugeDisplay {
    var title: String
    var valueText: String
    var unit: String?
    var fraction: Double
    var minText: String
    var maxText: String
    var history: [Double]
    var warning: Bool
    var stale: Bool
    var verified: Bool

    init(spec: GaugeSpec, reading: GaugeReading?, converter: DisplayUnitConverter, stale: Bool) {
        title = spec.name
        let unitOut = converter.convert(0, unit: spec.unit).unit
        unit = unitOut
        let decimals = max(0, spec.decimals + converter.convert(0, unit: spec.unit).decimalsDelta)
        func fmt(_ v: Double) -> String { String(format: "%.\(decimals)f", converter.convert(v, unit: spec.unit).value) }
        let range = converter.convertRange(spec.range, unit: spec.unit)
        minText = String(format: "%.0f", range.lowerBound)
        maxText = String(format: "%.0f", range.upperBound)
        if let r = reading {
            valueText = fmt(r.value)
            fraction = spec.fraction(r.smoothed)
            history = r.history
            warning = spec.isWarning(r.value)
        } else {
            valueText = "—"
            fraction = 0
            history = []
            warning = false
        }
        self.stale = stale
        verified = spec.verified
    }

    var tint: Color { warning ? .red : (stale ? .gray : .accentColor) }
}

struct GaugeTile: View {
    let spec: GaugeSpec
    let display: GaugeDisplay

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Text(display.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if !display.verified {
                    Image(systemName: "questionmark.circle")
                        .font(.caption2)
                        .foregroundColor(.orange)
                        .accessibilityLabel("Unverified formula")
                }
            }
            .foregroundColor(.secondary)

            switch spec.style {
            case .dial: DialGauge(display: display)
            case .bar: BarGauge(display: display)
            case .digital: DigitalGauge(display: display)
            case .graph: GraphGauge(display: display)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 140)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(display.warning ? Color.red : Color.clear, lineWidth: 2))
        .opacity(display.stale ? 0.55 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(display.title) \(display.valueText) \(display.unit ?? "")")
    }
}

/// 270° sweep dial.
struct DialGauge: View {
    let display: GaugeDisplay
    private let sweep = 0.75

    var body: some View {
        ZStack {
            Circle()
                .trim(from: 0, to: sweep)
                .stroke(Color(.systemGray4), style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(135))
            Circle()
                .trim(from: 0, to: sweep * display.fraction)
                .stroke(display.tint, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(135))
                .animation(.easeOut(duration: 0.2), value: display.fraction)
            VStack(spacing: 0) {
                Text(display.valueText)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text(display.unit ?? "")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            VStack {
                Spacer()
                HStack {
                    Text(display.minText)
                    Spacer()
                    Text(display.maxText)
                }
                .font(.system(size: 9))
                .foregroundColor(.secondary)
            }
        }
        .frame(width: 110, height: 110)
    }
}

struct BarGauge: View {
    let display: GaugeDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(display.valueText)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text(display.unit ?? "").font(.caption).foregroundColor(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(.systemGray4))
                    Capsule().fill(display.tint)
                        .frame(width: max(6, geo.size.width * display.fraction))
                        .animation(.easeOut(duration: 0.2), value: display.fraction)
                }
            }
            .frame(height: 10)
            HStack {
                Text(display.minText)
                Spacer()
                Text(display.maxText)
            }
            .font(.system(size: 9))
            .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct DigitalGauge: View {
    let display: GaugeDisplay

    var body: some View {
        VStack(spacing: 2) {
            Spacer(minLength: 0)
            Text(display.valueText)
                .font(.system(size: 36, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(display.warning ? .red : .primary)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
            Text(display.unit ?? "").font(.caption).foregroundColor(.secondary)
            Spacer(minLength: 0)
        }
    }
}

struct GraphGauge: View {
    let display: GaugeDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(display.valueText).font(.title3.bold()).monospacedDigit()
                Text(display.unit ?? "").font(.caption2).foregroundColor(.secondary)
            }
            Sparkline(values: display.history)
                .stroke(display.tint, lineWidth: 2)
                .frame(height: 60)
        }
    }
}

/// Auto-scaled line through the most recent values.
struct Sparkline: Shape {
    var values: [Double]

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard values.count > 1, let lo = values.min(), let hi = values.max() else { return p }
        let span = hi - lo > 0 ? hi - lo : 1
        let step = rect.width / CGFloat(values.count - 1)
        for (i, v) in values.enumerated() {
            let pt = CGPoint(x: CGFloat(i) * step, y: rect.maxY - CGFloat((v - lo) / span) * rect.height)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        return p
    }
}
#endif
