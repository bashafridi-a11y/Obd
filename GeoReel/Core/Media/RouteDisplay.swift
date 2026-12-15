import Foundation

/// Display helpers for drawing a route on a map: split at pauses and coloured in bands.
public enum RouteDisplay {
    /// Index ranges of the route between pauses. A pause splits the route between the last fix
    /// before it and the first fix after it, so no line is drawn across the gap.
    public static func segments(of route: [RouteSample], pauses: [DateInterval]) -> [Range<Int>] {
        guard !route.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var start = 0
        for i in 1..<route.count {
            let a = route[i - 1].timestamp, b = route[i].timestamp
            if pauses.contains(where: { $0.start >= a && $0.end <= b && $0.duration > 0 }) {
                ranges.append(start..<i)
                start = i
            }
        }
        ranges.append(start..<route.count)
        return ranges
    }

    /// Consecutive runs of fixes in the same value band (e.g. elevation), for drawing a route as
    /// a few coloured polylines. Adjacent runs share their boundary fix so the line is continuous.
    ///
    /// - Returns: `(range, band)` with `band` in `0..<bandCount`, low values in band 0.
    ///   - domain: the value range mapped onto the bands; defaults to the values in `range`. Pass
    ///     the whole trip's range to colour several pieces consistently.
    public static func bands(of values: [Double], in range: Range<Int>? = nil, domain: ClosedRange<Double>? = nil,
                             bandCount: Int) -> [(range: Range<Int>, band: Int)] {
        let range = range ?? values.indices
        guard bandCount > 0, !range.isEmpty,
              let low = domain?.lowerBound ?? values[range].min(),
              let high = domain?.upperBound ?? values[range].max() else { return [] }
        let span = high - low
        func band(_ value: Double) -> Int {
            span > 0 ? min(bandCount - 1, max(0, Int((value - low) / span * Double(bandCount)))) : 0
        }
        var result: [(Range<Int>, Int)] = []
        var runStart = range.lowerBound
        var current = band(values[runStart])
        for i in range.dropFirst() {
            let b = band(values[i])
            if b != current {
                // Include fix i so this run reaches where the next one starts.
                result.append((runStart..<(i + 1), current))
                runStart = i
                current = b
            }
        }
        result.append((runStart..<range.upperBound, current))
        return result
    }

    /// One drawable piece of the route: simplified, within one pause-free segment, one band.
    public struct Line: Identifiable, Hashable, Sendable {
        public var id: Int
        public var coordinates: [GeoCoordinate]
        /// 0 (lowest) ..< bandCount (highest).
        public var band: Int
    }

    /// The route as map polylines: split at pauses, Douglas–Peucker simplified, and cut into
    /// elevation bands coloured on the whole trip's altitude range.
    public static func elevationLines(route: [RouteSample], pauses: [DateInterval],
                                      toleranceMeters: Double = 10, bandCount: Int = 6) -> [Line] {
        guard let low = route.map(\.altitude).min(), let high = route.map(\.altitude).max() else { return [] }
        var lines: [Line] = []
        for segment in segments(of: route, pauses: pauses) {
            let samples = Array(route[segment])
            let kept = PolylineSimplifier.simplifiedIndices(of: samples.map(\.coordinate), toleranceMeters: toleranceMeters)
            let simplified = kept.map { samples[$0] }
            if simplified.count == 1 {
                lines.append(Line(id: lines.count, coordinates: [simplified[0].coordinate], band: 0))
                continue
            }
            for run in bands(of: simplified.map(\.altitude), domain: low...high, bandCount: bandCount) {
                lines.append(Line(id: lines.count, coordinates: simplified[run.range].map(\.coordinate), band: run.band))
            }
        }
        return lines
    }
}
