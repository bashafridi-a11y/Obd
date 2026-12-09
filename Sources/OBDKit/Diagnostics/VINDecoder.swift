import Foundation

/// Manufacturer and country from a VIN's World Manufacturer Identifier (first 3 characters,
/// ISO 3780). Only well-known codes are listed; anything else falls back to the country.
public enum VINDecoder {
    public struct Result: Sendable, Equatable {
        public var manufacturer: String?
        public var country: String?
        public var modelYear: Int?
        public var text: String {
            [manufacturer, country.map { "made in \($0)" }, modelYear.map { "model year \($0)" }]
                .compactMap { $0 }.joined(separator: ", ")
        }
    }

    // Longest prefix wins, so "JTH" (Lexus) beats "JT" (Toyota).
    static let wmi: [String: String] = [
        // Japan
        "JT": "Toyota", "JTH": "Lexus", "JTJ": "Lexus", "JN": "Nissan", "JNK": "Infiniti",
        "JS": "Suzuki", "JH": "Honda", "JHM": "Honda", "JM": "Mazda", "JF": "Subaru",
        "JA": "Mitsubishi", "JMB": "Mitsubishi", "JAL": "Isuzu", "JAA": "Isuzu", "JD": "Daihatsu",
        // Japanese brands built elsewhere
        "MA3": "Suzuki (Maruti, India)", "MR0": "Toyota (Thailand)", "MHF": "Toyota (Indonesia)",
        "SB1": "Toyota (UK)", "VNK": "Toyota (France)", "SJN": "Nissan (UK)", "VSK": "Nissan (Spain)",
        "TSM": "Suzuki (Hungary)", "1HG": "Honda (USA)", "2HG": "Honda (Canada)",
        "4T1": "Toyota (USA)", "5TD": "Toyota (USA)", "1N4": "Nissan (USA)", "JTD": "Toyota",
        // China
        "LSV": "SAIC Volkswagen", "LFV": "FAW-Volkswagen", "LSJ": "SAIC MG", "LGW": "Great Wall / Haval",
        "LVV": "Chery", "L6T": "Geely", "LRW": "Tesla (Shanghai)", "LGX": "BYD", "LS5": "Changan",
        // Korea (common in the same markets)
        "KMH": "Hyundai", "KNA": "Kia", "KND": "Kia",
    ]

    public static func decode(_ vin: String) -> Result {
        let v = vin.uppercased().filter { $0.isLetter || $0.isNumber }
        var r = Result()
        guard v.count == 17 else { return r }
        for n in [3, 2] where r.manufacturer == nil {
            r.manufacturer = wmi[String(v.prefix(n))]
        }
        r.country = country(v.first!)
        r.modelYear = modelYear(Array(v)[9], seventh: Array(v)[6])
        return r
    }

    static func country(_ c: Character) -> String? {
        switch c {
        case "J": return "Japan"
        case "K": return "South Korea"
        case "L": return "China"
        case "M": return "India / Southeast Asia"
        case "1", "4", "5": return "USA"
        case "2": return "Canada"
        case "3": return "Mexico"
        case "S": return "UK"
        case "V": return "France / Spain"
        case "W": return "Germany"
        case "T": return "Central Europe"
        case "Z": return "Italy"
        default: return nil
        }
    }

    /// Position 10. The code repeats every 30 years; a letter in position 7 means 2010+
    /// (North American rule, used as a hint elsewhere too).
    static func modelYear(_ c: Character, seventh: Character) -> Int? {
        let codes = Array("ABCDEFGHJKLMNPRSTVWXY123456789")
        guard let i = codes.firstIndex(of: c) else { return nil }
        let base = 1980 + i
        return seventh.isLetter && base + 30 <= 2039 ? base + 30 : base
    }
}
