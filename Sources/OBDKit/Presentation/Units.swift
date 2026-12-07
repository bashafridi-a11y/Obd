import Foundation

/// Display unit system. Profiles and the engine always work in metric; conversion is
/// applied only when a value is shown.
public enum UnitSystem: String, Codable, Sendable, CaseIterable, Identifiable {
    case metric, imperialUS, imperialUK
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .metric: return "Metric"
        case .imperialUS: return "Imperial (US)"
        case .imperialUK: return "Imperial (UK)"
        }
    }
}

/// Converts a metric value/unit pair into the user's unit system.
public struct DisplayUnitConverter: Sendable, Equatable {
    public var system: UnitSystem
    /// Pressure in psi rather than kPa/bar when imperial; bar is preferred for metric boost.
    public var pressureInBar: Bool

    public init(system: UnitSystem = .metric, pressureInBar: Bool = false) {
        self.system = system
        self.pressureInBar = pressureInBar
    }

    public struct Converted: Sendable, Equatable {
        public var value: Double
        public var unit: String?
        public var decimalsDelta: Int
    }

    /// Converts `value` expressed in `unit`. Unknown units pass through unchanged.
    public func convert(_ value: Double, unit: String?) -> Converted {
        guard let unit else { return Converted(value: value, unit: nil, decimalsDelta: 0) }
        let imperial = system != .metric
        switch unit {
        case "km/h" where imperial:
            return Converted(value: value * 0.621371, unit: "mph", decimalsDelta: 0)
        case "km" where imperial:
            return Converted(value: value * 0.621371, unit: "mi", decimalsDelta: 0)
        case "°C" where imperial, "degC" where imperial:
            return Converted(value: value * 9 / 5 + 32, unit: "°F", decimalsDelta: 0)
        case "kPa":
            if imperial { return Converted(value: value * 0.145038, unit: "psi", decimalsDelta: 1) }
            if pressureInBar { return Converted(value: value / 100, unit: "bar", decimalsDelta: 2) }
        case "L/h" where system == .imperialUS:
            return Converted(value: value * 0.264172, unit: "gal/h", decimalsDelta: 1)
        case "L/h" where system == .imperialUK:
            return Converted(value: value * 0.219969, unit: "gal/h", decimalsDelta: 1)
        case "L/100km" where system == .imperialUS:
            return Converted(value: FuelEconomy.mpgUS(fromLitresPer100km: value), unit: "mpg", decimalsDelta: 0)
        case "L/100km" where system == .imperialUK:
            return Converted(value: FuelEconomy.mpgUK(fromLitresPer100km: value), unit: "mpg", decimalsDelta: 0)
        case "g/s" where imperial:
            return Converted(value: value * 0.132277, unit: "lb/min", decimalsDelta: 2)
        case "Nm" where imperial:
            return Converted(value: value * 0.737562, unit: "lb·ft", decimalsDelta: 0)
        default:
            break
        }
        return Converted(value: value, unit: unit, decimalsDelta: 0)
    }

    /// Converts a gauge range; mpg inverts the scale so min/max are re-ordered.
    public func convertRange(_ range: ClosedRange<Double>, unit: String?) -> ClosedRange<Double> {
        let a = convert(range.lowerBound, unit: unit).value
        let b = convert(range.upperBound, unit: unit).value
        return Swift.min(a, b)...Swift.max(a, b)
    }

    public func format(_ value: Double, unit: String?, decimals: Int) -> String {
        let c = convert(value, unit: unit)
        let d = Swift.max(0, Swift.min(4, decimals + c.decimalsDelta))
        return String(format: "%.\(d)f", c.value) + (c.unit.map { " " + $0 } ?? "")
    }
}
