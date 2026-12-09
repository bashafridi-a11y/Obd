import Foundation

/// Decodes a 17-character VIN (ISO 3779 / 3780): manufacturer from the World Manufacturer
/// Identifier, country of manufacture, model year, plant, serial and (where it is used) the
/// check digit. Also recognises Japanese-market frame numbers ("HDJ101-0012345"), which
/// grey-import vehicles carry instead of a VIN.
///
/// Everything here is public, static data: no network, no per-model guessing. Model details
/// beyond the make (body, engine) are manufacturer-specific and are not invented.
public enum VINDecoder {
    public struct Suggestion: Sendable, Equatable {
        public var id: String
        public var reason: String
    }

    public struct Result: Sendable, Equatable {
        public var vin: String = ""
        public var manufacturer: String?
        public var country: String?
        public var region: String?
        public var modelYear: Int?
        /// Other model year the same code can mean (the year letter repeats every 30 years).
        public var alternateModelYear: Int?
        public var wmi: String?
        public var vds: String?
        public var vis: String?
        public var plantCode: String?
        public var serial: String?
        public var checkDigit: CheckDigit = .notApplicable
        /// Japanese frame number details, when the input is one.
        public var frameModelCode: String?
        public var frameModelName: String?
        public var problems: [String] = []
        /// Bundled profiles that fit, best first, with the reason.
        public var suggestedProfiles: [Suggestion] = []

        public var isValid: Bool { problems.isEmpty }

        public var text: String {
            [frameModelName ?? manufacturer, country.map { "made in \($0)" }, modelYear.map { "model year \($0)" }]
                .compactMap { $0 }.joined(separator: ", ")
        }
    }

    public enum CheckDigit: Sendable, Equatable {
        case valid
        /// Wrong for the North American rule (position 9).
        case invalid(expected: Character)
        /// Outside North America position 9 is often not a check digit.
        case notApplicable
    }

    // MARK: World Manufacturer Identifiers

    // Longest prefix wins, so "JTH" (Lexus) beats "JT" (Toyota).
    static let wmi: [String: String] = [
        // Japan
        "JT": "Toyota", "JTH": "Lexus", "JTJ": "Lexus", "JTD": "Toyota", "JN": "Nissan", "JNK": "Infiniti",
        "JNR": "Infiniti", "JS": "Suzuki", "JH": "Honda", "JHM": "Honda", "JHL": "Honda", "JH4": "Acura",
        "JM": "Mazda", "JF": "Subaru", "JA": "Mitsubishi", "JMB": "Mitsubishi", "JMY": "Mitsubishi",
        "JAL": "Isuzu", "JAA": "Isuzu", "JD": "Daihatsu", "JY": "Yamaha",
        // Japanese brands built elsewhere
        "MA3": "Suzuki (Maruti, India)", "MR0": "Toyota (Thailand)", "MR1": "Toyota (Thailand)",
        "MR2": "Toyota (Thailand)", "MHF": "Toyota (Indonesia)", "AHT": "Toyota (South Africa)",
        "NMT": "Toyota (Turkey)", "6T1": "Toyota (Australia)", "SB1": "Toyota (UK)", "VNK": "Toyota (France)",
        "SJN": "Nissan (UK)", "VSK": "Nissan (Spain)", "TSM": "Suzuki (Hungary)", "MAL": "Hyundai (India)",
        "MAK": "Honda (India)", "1HG": "Honda (USA)", "2HG": "Honda (Canada)", "5FN": "Honda (USA)",
        "4T1": "Toyota (USA)", "4T3": "Toyota (USA)", "5TD": "Toyota (USA)", "5TF": "Toyota (USA)",
        "2T1": "Toyota (Canada)", "1N4": "Nissan (USA)", "1N6": "Nissan (USA)", "5N1": "Nissan (USA)",
        "4S3": "Subaru (USA)", "4S4": "Subaru (USA)",
        // China
        "LSV": "SAIC Volkswagen", "LFV": "FAW-Volkswagen", "LSG": "SAIC-GM", "LSJ": "SAIC MG / Roewe",
        "LGW": "Great Wall (Haval, Tank, ORA)", "LVV": "Chery (incl. Omoda, Jaecoo, Exeed)", "L6T": "Geely",
        "LRW": "Tesla (Shanghai)", "LGX": "BYD", "LC0": "BYD", "LS5": "Changan (incl. Deepal, Avatr)",
        "LBV": "BMW Brilliance", "LE4": "Mercedes-Benz (Beijing Benz)", "LFM": "FAW Toyota", "LTV": "FAW Toyota",
        "LVG": "GAC Toyota", "LHG": "GAC Honda", "LVH": "Dongfeng Honda", "LGB": "Dongfeng Nissan",
        "LBE": "Beijing Hyundai", "LYV": "Volvo (China)", "LPS": "Polestar", "LDC": "Dongfeng Peugeot-Citroën",
        "LMG": "GAC (Trumpchi, Aion)", "LNB": "BAIC",
        // Korea
        "KMH": "Hyundai", "KM8": "Hyundai", "KMT": "Genesis", "KNA": "Kia", "KND": "Kia", "KNM": "Renault Samsung",
        "KPT": "SsangYong / KGM", "KL": "GM Korea (Chevrolet / Daewoo)",
        // Germany
        "WDB": "Mercedes-Benz", "WDD": "Mercedes-Benz", "WDC": "Mercedes-Benz", "WDF": "Mercedes-Benz",
        "W1K": "Mercedes-Benz", "W1N": "Mercedes-Benz", "W1V": "Mercedes-Benz", "W1T": "Mercedes-Benz (trucks)",
        "WME": "smart", "WVW": "Volkswagen", "WVG": "Volkswagen", "WV1": "Volkswagen (commercial)",
        "WV2": "Volkswagen (commercial)", "WAU": "Audi", "WA1": "Audi", "WUA": "Audi Sport", "WBA": "BMW",
        "WBS": "BMW M", "WBX": "BMW", "WBY": "BMW i", "WMW": "MINI", "WP0": "Porsche", "WP1": "Porsche",
        "W0L": "Opel / Vauxhall", "W0V": "Opel / Vauxhall", "WF0": "Ford (Germany)",
        // Rest of Europe
        "VF1": "Renault", "VF3": "Peugeot", "VF7": "Citroën", "VR1": "DS", "VSS": "SEAT / Cupra", "TMB": "Škoda",
        "UU1": "Dacia", "ZFA": "Fiat", "ZAR": "Alfa Romeo", "ZFF": "Ferrari", "ZHW": "Lamborghini",
        "ZAM": "Maserati", "YV1": "Volvo", "YV4": "Volvo", "YS3": "Saab", "SAL": "Land Rover",
        "SAJ": "Jaguar", "SCC": "Lotus", "SCB": "Bentley", "SCA": "Rolls-Royce",
        // North America
        "1FA": "Ford (USA)", "1FT": "Ford (USA)", "1FM": "Ford (USA)", "1FD": "Ford (USA)", "3FA": "Ford (Mexico)",
        "1G1": "Chevrolet (USA)", "1GC": "Chevrolet (USA)", "1GN": "Chevrolet (USA)", "1GT": "GMC (USA)",
        "1GY": "Cadillac (USA)", "1C3": "Chrysler (USA)", "1C4": "Chrysler / Jeep / Dodge (USA)",
        "1C6": "Ram (USA)", "2C3": "Chrysler (Canada)", "1J4": "Jeep (USA)", "5YJ": "Tesla (USA)",
        "7SA": "Tesla (USA)", "XP7": "Tesla (Germany)", "4JG": "Mercedes-Benz (USA)", "55S": "Mercedes-Benz (USA)",
        "5UX": "BMW (USA)",
        // Southern hemisphere
        "6G1": "Holden", "6FP": "Ford (Australia)", "8AJ": "Toyota (Argentina)", "9BR": "Toyota (Brazil)",
    ]

    // MARK: Countries (ISO 3780 two-character ranges)

    static let order = Array("ABCDEFGHJKLMNPRSTUVWXYZ1234567890")

    /// (first character, second from, second to, country)
    static let ranges: [(Character, Character, Character, String)] = [
        ("A", "A", "H", "South Africa"), ("A", "J", "N", "Ivory Coast"),
        ("J", "A", "0", "Japan"),
        ("K", "A", "E", "Sri Lanka"), ("K", "F", "K", "Israel"), ("K", "L", "R", "South Korea"),
        ("K", "S", "0", "Kazakhstan"),
        ("L", "A", "0", "China"),
        ("M", "A", "E", "India"), ("M", "F", "K", "Indonesia"), ("M", "L", "R", "Thailand"),
        ("M", "S", "0", "Myanmar"),
        ("N", "A", "E", "Iran"), ("N", "F", "K", "Pakistan"), ("N", "L", "R", "Turkey"),
        ("P", "A", "E", "Philippines"), ("P", "F", "K", "Singapore"), ("P", "L", "R", "Malaysia"),
        ("R", "A", "E", "United Arab Emirates"), ("R", "F", "K", "Taiwan"), ("R", "L", "R", "Vietnam"),
        ("R", "S", "0", "Saudi Arabia"),
        ("S", "A", "M", "United Kingdom"), ("S", "N", "T", "Germany"), ("S", "U", "Z", "Poland"),
        ("S", "1", "4", "Latvia"),
        ("T", "A", "H", "Switzerland"), ("T", "J", "P", "Czech Republic"), ("T", "R", "V", "Hungary"),
        ("T", "W", "1", "Portugal"),
        ("U", "H", "M", "Denmark"), ("U", "N", "T", "Ireland"), ("U", "U", "Z", "Romania"),
        ("U", "5", "7", "Slovakia"),
        ("V", "A", "E", "Austria"), ("V", "F", "R", "France"), ("V", "S", "W", "Spain"),
        ("V", "X", "2", "France / Serbia"), ("V", "3", "5", "Croatia"), ("V", "6", "0", "Estonia"),
        ("W", "A", "0", "Germany"),
        ("X", "A", "E", "Bulgaria"), ("X", "F", "K", "Greece"), ("X", "L", "R", "Netherlands"),
        ("X", "S", "W", "Russia"), ("X", "X", "2", "Luxembourg"), ("X", "3", "0", "Russia"),
        ("Y", "A", "E", "Belgium"), ("Y", "F", "K", "Finland"), ("Y", "S", "W", "Sweden"),
        ("Y", "X", "2", "Norway"), ("Y", "3", "5", "Belarus"), ("Y", "6", "0", "Ukraine"),
        ("Z", "A", "R", "Italy"), ("Z", "X", "2", "Slovenia"), ("Z", "3", "5", "Lithuania"),
        ("1", "A", "0", "United States"), ("4", "A", "0", "United States"), ("5", "A", "0", "United States"),
        ("2", "A", "0", "Canada"), ("3", "A", "W", "Mexico"), ("3", "X", "7", "Costa Rica"),
        ("6", "A", "W", "Australia"), ("7", "A", "E", "New Zealand"),
        ("8", "A", "E", "Argentina"), ("8", "F", "K", "Chile"), ("8", "L", "R", "Ecuador"),
        ("8", "S", "W", "Peru"), ("8", "X", "2", "Venezuela"),
        ("9", "A", "E", "Brazil"), ("9", "F", "K", "Colombia"), ("9", "L", "R", "Paraguay"),
        ("9", "S", "W", "Uruguay"), ("9", "3", "9", "Brazil"),
    ]

    static func country(_ first: Character, _ second: Character) -> String? {
        guard let s = order.firstIndex(of: second) else { return nil }
        for (c, lo, hi, name) in ranges where c == first {
            guard let l = order.firstIndex(of: lo), let h = order.firstIndex(of: hi) else { continue }
            if (l...h).contains(s) { return name }
        }
        return nil
    }

    static func region(_ c: Character) -> String? {
        switch c {
        case "A"..."H": return "Africa"
        case "J"..."R": return "Asia"
        case "S"..."Z": return "Europe"
        case "1"..."5": return "North America"
        case "6", "7": return "Oceania"
        case "8", "9", "0": return "South America"
        default: return nil
        }
    }

    // MARK: Model year and check digit

    static let yearCodes = Array("ABCDEFGHJKLMNPRSTVWXY123456789")

    /// Position 10. The code repeats every 30 years. North American VINs put a letter in
    /// position 7 from 2010 on; elsewhere both readings are returned when both are possible.
    static func modelYears(_ c: Character, seventh: Character, northAmerican: Bool,
                           currentYear: Int) -> (year: Int, alternate: Int?)? {
        guard let i = yearCodes.firstIndex(of: c) else { return nil }
        let early = 1980 + i, late = 2010 + i
        if northAmerican { return (seventh.isLetter ? late : early, nil) }
        if late > currentYear + 1 { return (early, nil) }
        return (late, early)
    }

    static let transliteration: [Character: Int] = [
        "A": 1, "B": 2, "C": 3, "D": 4, "E": 5, "F": 6, "G": 7, "H": 8, "J": 1, "K": 2, "L": 3, "M": 4,
        "N": 5, "P": 7, "R": 9, "S": 2, "T": 3, "U": 4, "V": 5, "W": 6, "X": 7, "Y": 8, "Z": 9,
    ]
    static let weights = [8, 7, 6, 5, 4, 3, 2, 10, 0, 9, 8, 7, 6, 5, 4, 3, 2]

    public static func expectedCheckDigit(_ vin: [Character]) -> Character? {
        guard vin.count == 17 else { return nil }
        var sum = 0
        for (i, c) in vin.enumerated() {
            guard let v = c.wholeNumberValue ?? transliteration[c] else { return nil }
            sum += v * weights[i]
        }
        let r = sum % 11
        return r == 10 ? "X" : Character(String(r))
    }

    // MARK: Japanese frame numbers

    /// Japanese-market model codes (the part before the dash) of common grey imports.
    static let frameCodes: [String: String] = [
        "HDJ100": "Toyota Land Cruiser 100, 1HD-FTE diesel", "HDJ101": "Toyota Land Cruiser 100, 1HD-FTE diesel",
        "UZJ100": "Toyota Land Cruiser 100, 2UZ-FE V8 petrol", "HZJ105": "Toyota Land Cruiser 105, 1HZ diesel",
        "FZJ80": "Toyota Land Cruiser 80, 1FZ-FE petrol", "HDJ80": "Toyota Land Cruiser 80, 1HD-T diesel",
        "HDJ81": "Toyota Land Cruiser 80, 1HD-T/FT diesel", "HZJ80": "Toyota Land Cruiser 80, 1HZ diesel",
        "KZJ95": "Toyota Land Cruiser Prado 90, 1KZ-TE diesel", "KDJ95": "Toyota Land Cruiser Prado 90, 1KD-FTV diesel",
        "KDJ120": "Toyota Land Cruiser Prado 120, 1KD-FTV diesel", "KDJ125": "Toyota Land Cruiser Prado 120, 1KD-FTV diesel",
        "TRJ120": "Toyota Land Cruiser Prado 120, 2TR-FE petrol", "URJ202": "Toyota Land Cruiser 200, 3UR-FE petrol",
        "UZJ200": "Toyota Land Cruiser 200, 2UZ-FE petrol", "LN106": "Toyota Hilux, 3L diesel",
        "LN167": "Toyota Hilux Surf, 5L diesel", "KZN185": "Toyota Hilux Surf, 1KZ-TE diesel",
        "KDH200": "Toyota HiAce, 1KD-FTV diesel", "KDH201": "Toyota HiAce, 1KD-FTV diesel",
        "TRH200": "Toyota HiAce, 1TR-FE petrol", "NHW20": "Toyota Prius (gen 2)", "ZVW30": "Toyota Prius (gen 3)",
        "ZVW50": "Toyota Prius (gen 4)", "ZE0": "Nissan Leaf (gen 1)", "AZE0": "Nissan Leaf (gen 1, 30 kWh)",
        "ZE1": "Nissan Leaf (gen 2)", "WGY61": "Nissan Patrol Y61",
        "ZC31S": "Suzuki Swift Sport", "ZC32S": "Suzuki Swift Sport", "ZC33S": "Suzuki Swift Sport",
        "ZC72S": "Suzuki Swift", "ZC83S": "Suzuki Swift", "JB23W": "Suzuki Jimny", "JB64W": "Suzuki Jimny",
    ]

    static let toyotaKLineDieselPrefixes = ["HDJ", "HZJ", "KZJ", "KDJ", "LN1", "KZN", "KDH"]

    static func decodeFrameNumber(_ s: String) -> Result? {
        let parts = s.uppercased().split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2, (3...8).contains(parts[0].count), parts[0].contains(where: \.isLetter),
              (5...8).contains(parts[1].count), parts[1].allSatisfy(\.isNumber) else { return nil }
        var r = Result()
        r.vin = s.uppercased()
        r.frameModelCode = parts[0]
        r.serial = parts[1]
        r.country = "Japan"
        if let name = frameCodes[parts[0]] {
            r.frameModelName = name
            r.manufacturer = name.components(separatedBy: " ").first
        }
        r.suggestedProfiles = suggestions(make: r.manufacturer, frameCode: parts[0], modelYear: nil)
        return r
    }

    // MARK: Profiles

    static func suggestions(make: String?, frameCode: String?, modelYear: Int?) -> [Suggestion] {
        let m = (make ?? "").lowercased()
        var out: [Suggestion] = []
        if let code = frameCode, code.hasPrefix("HDJ10") {
            out.append(.init(id: "toyota-lc100-1hdfte-mobd", reason: "Land Cruiser 100 with the 1HD-FTE diesel"))
        }
        if let code = frameCode, toyotaKLineDieselPrefixes.contains(where: code.hasPrefix) {
            out.append(.init(id: "toyota-mobd-kline", reason: "Toyota diesels of this era use Toyota's own K-Line protocol"))
        }
        if m.contains("toyota") || m.contains("lexus"), let y = modelYear, y <= 2008 {
            out.append(.init(id: "toyota-mobd-kline", reason: "older Toyota diesels use Toyota's own K-Line protocol"))
        }
        if m.contains("byd") { out.append(.init(id: "byd-ev", reason: "BYD battery and motor data")) }
        if m.contains("mercedes") { out.append(.init(id: "mercedes-benz", reason: "Mercedes battery, oil and gearbox data")) }
        out.append(.init(id: "generic-obd2", reason: "standard OBD-II data, which every car sold since about 2001–2008 has"))
        var seen = Set<String>()
        return out.filter { seen.insert($0.id).inserted }
    }

    // MARK: Decode

    public static func decode(_ input: String,
                              currentYear: Int = Calendar.current.component(.year, from: Date())) -> Result {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("-"), let frame = decodeFrameNumber(trimmed) { return frame }

        let v = trimmed.uppercased().filter { $0.isLetter || $0.isNumber }
        var r = Result()
        r.vin = v
        guard v.count == 17 else {
            r.problems.append(v.isEmpty ? "Enter a VIN." : "A VIN has 17 characters; this has \(v.count).")
            return r
        }
        let c = Array(v)
        if let bad = c.first(where: { "IOQ".contains($0) }) {
            r.problems.append("VINs never contain the letter \(bad) (it is easily confused with 1 or 0).")
        }
        r.wmi = String(c[0..<3])
        r.vds = String(c[3..<9])
        r.vis = String(c[9..<17])
        r.plantCode = String(c[10])
        r.serial = String(c[11..<17])
        for n in [3, 2] where r.manufacturer == nil {
            r.manufacturer = wmi[String(v.prefix(n))]
        }
        r.country = country(c[0], c[1])
        r.region = region(c[0])

        let northAmerican = "12345".contains(c[0])
        if let y = modelYears(c[9], seventh: c[6], northAmerican: northAmerican, currentYear: currentYear) {
            r.modelYear = y.year
            r.alternateModelYear = y.alternate
        }
        if let expected = expectedCheckDigit(c) {
            if expected == c[8] { r.checkDigit = .valid }
            else if northAmerican { r.checkDigit = .invalid(expected: expected) }
        }
        if case .invalid(let e) = r.checkDigit {
            r.problems.append("The check digit (position 9) should be \(e): a character is probably mistyped.")
        }
        r.suggestedProfiles = suggestions(make: r.manufacturer, frameCode: nil, modelYear: r.modelYear)
        return r
    }
}
