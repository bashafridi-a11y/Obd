import Foundation

/// Finds where a known quantity lives in raw replies.
///
/// Given captures of one request, each paired with the value the dash (or another gauge) showed,
/// it tries every byte position, width, byte order and sign, fits `value = raw × scale + offset`
/// by least squares, snaps the scale to a simple fraction and keeps the formulas that reproduce
/// every reference. Runs on the phone; no network needed.
public enum SignalFitter {
    public struct Candidate: Sendable, Equatable, Identifiable {
        public var id: String { formula }
        public var formula: String
        public var offset: Int
        public var width: Int
        public var maxError: Double
        public var values: [Double]
    }

    public enum Outcome: Sendable, Equatable {
        /// Fewer than 3 references, or they do not vary enough to tell positions apart.
        case needMoreData(String)
        case found([Candidate])
    }

    struct Layout: Equatable {
        var offset: Int, width: Int, littleEndian: Bool, signed: Bool

        func raw(_ d: [UInt8]) -> Double? {
            guard offset + width <= d.count else { return nil }
            var bytes = Array(d[offset..<(offset + width)])
            if littleEndian { bytes.reverse() }
            let u = bytes.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard signed else { return Double(u) }
            let bits = UInt64(width * 8)
            return u & (1 << (bits - 1)) != 0 ? Double(Int64(u) - Int64(1 << bits)) : Double(u)
        }

        var expression: String {
            switch (width, littleEndian, signed) {
            case (1, _, false): return offset < 26 ? String(UnicodeScalar(UInt8(65 + offset))) : "u8(\(offset))"
            case (1, _, true): return offset < 26 ? "s8(\(String(UnicodeScalar(UInt8(65 + offset)))))" : "s8(u8(\(offset)))"
            case (2, false, false): return "u16(\(offset))"
            case (2, false, true): return "s16(\(offset))"
            case (2, true, false): return "u16le(\(offset))"
            case (2, true, true): return "s16le(\(offset))"
            case (3, _, _): return "u24(\(offset))"
            case (4, _, true): return "s32(\(offset))"
            default: return "u32(\(offset))"
            }
        }

        /// Simpler layouts first when errors tie.
        var complexity: Int { width * 2 + (littleEndian ? 1 : 0) + (signed ? 1 : 0) }
    }

    static func layouts(length: Int) -> [Layout] {
        var out: [Layout] = []
        for o in 0..<length {
            out.append(Layout(offset: o, width: 1, littleEndian: false, signed: false))
            out.append(Layout(offset: o, width: 1, littleEndian: false, signed: true))
            if o + 2 <= length {
                for le in [false, true] { for s in [false, true] { out.append(Layout(offset: o, width: 2, littleEndian: le, signed: s)) } }
            }
            if o + 3 <= length { out.append(Layout(offset: o, width: 3, littleEndian: false, signed: false)) }
            if o + 4 <= length {
                out.append(Layout(offset: o, width: 4, littleEndian: false, signed: false))
                out.append(Layout(offset: o, width: 4, littleEndian: false, signed: true))
            }
        }
        return out
    }

    static let denominators: [Double] = [1, 2, 4, 5, 8, 10, 16, 20, 25, 32, 40, 50, 64, 100, 128, 200, 250, 255,
                                         256, 500, 1000, 1024, 2000, 4096, 8190, 10000, 65535, 65536]

    /// Snaps a fitted scale to p/q with a small q, within 1 %.
    static func snapScale(_ a: Double) -> (p: Double, q: Double)? {
        guard a.isFinite, a != 0 else { return nil }
        for q in denominators {
            let p = (a * q).rounded()
            guard p != 0, abs(p) <= 10_000 else { continue }
            if abs(p / q - a) <= abs(a) * 0.01 { return (p, q) }
        }
        return nil
    }

    public static func formatNumber(_ x: Double) -> String {
        if x == x.rounded(), abs(x) < 1e9 { return String(Int64(x)) }
        var s = String(format: "%.4f", x)
        while s.hasSuffix("0") { s.removeLast() }
        return s
    }

    static func expression(_ layout: Layout, p: Double, q: Double, offset b: Double) -> String {
        var e = layout.expression
        if p != 1 { e += "*" + formatNumber(p) }
        if q != 1 { e += "/" + formatNumber(q) }
        if b > 0 { e += "+" + formatNumber(b) }
        if b < 0 { e += "-" + formatNumber(-b) }
        return e
    }

    /// - Parameters:
    ///   - samples: data bytes (formula byte A = index 0) and the reference value at that moment.
    ///   - tolerance: largest acceptable difference from a reference; default 3 % of the reference
    ///     range, at least 0.5 (dash gauges are coarse).
    public static func fit(_ samples: [(data: [UInt8], reference: Double)], tolerance: Double? = nil,
                           limit: Int = 5) -> Outcome {
        guard samples.count >= 3 else {
            return .needMoreData("Capture at least 3 readings (you have \(samples.count)).")
        }
        let refs = samples.map(\.reference)
        let range = (refs.max() ?? 0) - (refs.min() ?? 0)
        guard Set(refs).count >= 2, range > 0 else {
            return .needMoreData("Every reading had the same value. Capture again when the value has changed.")
        }
        let tol = tolerance ?? max(0.5, range * 0.03)
        let length = samples.map(\.data.count).min() ?? 0

        var found: [(Candidate, Int)] = []
        var seen = Set<String>()
        for layout in layouts(length: length) {
            let xs = samples.compactMap { layout.raw($0.data) }
            guard xs.count == samples.count, Set(xs).count >= 2 else { continue }
            let n = Double(xs.count)
            let mx = xs.reduce(0, +) / n, my = refs.reduce(0, +) / n
            var sxy = 0.0, sxx = 0.0
            for (x, y) in zip(xs, refs) { sxy += (x - mx) * (y - my); sxx += (x - mx) * (x - mx) }
            guard sxx > 0 else { continue }
            let a = sxy / sxx
            guard let (p, q) = snapScale(a) else { continue }
            let scale = p / q
            // Offset: the least-squares one for the snapped scale, rounded to something readable.
            let rawB = my - scale * mx
            let b = abs(rawB) < tol / 2 ? 0 : (rawB * 100).rounded() / 100
            let values = xs.map { $0 * scale + b }
            let err = zip(values, refs).map { abs($0 - $1) }.max() ?? .infinity
            guard err <= tol else { continue }
            let formula = expression(layout, p: p, q: q, offset: b)
            guard seen.insert(formula).inserted, (try? Formula(formula)) != nil else { continue }
            found.append((Candidate(formula: formula, offset: layout.offset, width: layout.width,
                                    maxError: err, values: values), layout.complexity))
        }
        found.sort { ($0.0.maxError, $0.1, $0.0.offset) < ($1.0.maxError, $1.1, $1.0.offset) }
        return .found(Array(found.prefix(limit).map(\.0)))
    }
}

/// Checks a proposed formula (from the AI, community data or the fitter) against captures.
public enum BrainValidator {
    public struct Report: Sendable, Equatable {
        public var decoded: [Double]
        /// Captures that had a reference for the quantity, and how many matched.
        public var compared: Int
        public var matched: Int
        public var maxError: Double?
        public var withinLimits: Bool
        public var error: String?

        /// Accept automatically as verified: matched every reference (at least 3).
        public var verified: Bool { error == nil && compared >= 3 && matched == compared }
        /// Can be added as an unverified gauge: decodes everywhere, stays in range, no reference contradicts it.
        public var plausible: Bool { error == nil && !decoded.isEmpty && withinLimits && matched == compared }

        public var summary: String {
            if let error { return "Does not decode: \(error)" }
            var s = compared > 0 ? "Matched \(matched) of \(compared) reference readings" : "No reference readings to compare"
            if let e = maxError { s += String(format: " (largest difference %.2f)", e) }
            if !withinLimits { s += "; some values fall outside the expected range" }
            return s
        }
    }

    public static func check(formula: String, captures: [VehicleBrain.Capture], referenceKey: String?,
                             min lo: Double?, max hi: Double?, tolerance: Double? = nil) -> Report {
        let f: Formula
        do { f = try Formula(formula) } catch {
            return Report(decoded: [], compared: 0, matched: 0, maxError: nil, withinLimits: false, error: "\(error)")
        }
        var decoded: [Double] = [], compared = 0, matched = 0, maxErr: Double?
        let refs = captures.compactMap { c in referenceKey.flatMap { c.references[$0] } }
        let range = (refs.max() ?? 0) - (refs.min() ?? 0)
        let tol = tolerance ?? max(0.5, range * 0.03)
        for c in captures {
            let v: Double
            do { v = try f.evaluate(bytes: c.data) } catch {
                return Report(decoded: decoded, compared: compared, matched: matched, maxError: maxErr,
                              withinLimits: false, error: "\(error)")
            }
            decoded.append(v)
            if let key = referenceKey, let r = c.references[key] {
                compared += 1
                let e = abs(v - r)
                maxErr = Swift.max(maxErr ?? 0, e)
                if e <= tol { matched += 1 }
            }
        }
        let inLimits = decoded.allSatisfy { v in (lo.map { v >= $0 - 1e-9 } ?? true) && (hi.map { v <= $0 + 1e-9 } ?? true) }
        return Report(decoded: decoded, compared: compared, matched: matched, maxError: maxErr,
                      withinLimits: inLimits, error: nil)
    }
}
