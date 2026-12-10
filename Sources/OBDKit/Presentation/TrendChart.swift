import Foundation

/// Geometry for small trend charts (CarPlay graph tiles, list-row sparklines). Pure maths, no
/// drawing, so it is the same on every screen and testable off-device.
public enum TrendChart {
    /// Vertical range for a trend: the data's own range with 10% headroom, so small changes are
    /// visible. Never narrower than 2% of the gauge range (a steady value is a flat line in the
    /// middle, not noise blown up to full height), and kept inside the gauge range when the data is.
    public static func yRange(history: [Double], gauge: ClosedRange<Double>) -> ClosedRange<Double> {
        let values = history.filter(\.isFinite)
        guard let lo = values.min(), let hi = values.max() else { return gauge }
        let gaugeSpan = max(gauge.upperBound - gauge.lowerBound, 1e-9)
        let minSpan = max(gaugeSpan * 0.02, 1e-6)
        var span = max(hi - lo, minSpan)
        let mid = (lo + hi) / 2
        span *= 1.2
        var a = mid - span / 2, b = mid + span / 2
        if lo >= gauge.lowerBound, hi <= gauge.upperBound {
            if a < gauge.lowerBound { b += gauge.lowerBound - a; a = gauge.lowerBound }
            if b > gauge.upperBound { a -= b - gauge.upperBound; b = gauge.upperBound }
            a = max(a, gauge.lowerBound)
        }
        return a...b
    }

    /// Points in a unit square: x 0 (oldest slot) … 1 (newest), y 0 (bottom) … 1 (top).
    /// With fewer samples than `capacity` the line starts part-way across, so it grows in from
    /// the left edge of the newest value rather than stretching a few points over the width.
    public static func points(history: [Double], capacity: Int, range: ClosedRange<Double>) -> [(x: Double, y: Double)] {
        let values = Array(history.suffix(max(capacity, 2)))
        guard !values.isEmpty else { return [] }
        let slots = Double(max(capacity, 2) - 1)
        let first = Double(max(capacity, 2) - values.count)
        let span = range.upperBound - range.lowerBound
        return values.enumerated().map { i, v in
            let y = span > 0 ? (v - range.lowerBound) / span : 0.5
            return (x: (first + Double(i)) / slots, y: min(1, max(0, y.isFinite ? y : 0.5)))
        }
    }

    /// Where a warning threshold sits in the chart (0…1), if it is inside the shown range.
    public static func level(_ threshold: Double?, in range: ClosedRange<Double>) -> Double? {
        guard let t = threshold, range.contains(t), range.upperBound > range.lowerBound else { return nil }
        return (t - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    /// "Rising" / "Falling" / "Steady" over the last samples, judged against the gauge range.
    public static func trend(history: [Double], gauge: ClosedRange<Double>, window: Int = 10) -> String {
        let recent = history.suffix(window).filter(\.isFinite)
        guard recent.count >= 3, let first = recent.first, let last = recent.last else { return "—" }
        let change = last - first
        let span = max(gauge.upperBound - gauge.lowerBound, 1e-9)
        if abs(change) < span * 0.01 { return "Steady" }
        return change > 0 ? "Rising" : "Falling"
    }
}
