import Foundation

/// Starting points for learn mode: read-only manufacturer requests that other owners have
/// documented. Nothing here is trusted. Each signal is a hypothesis the app checks against
/// this car's replies before it is kept.
///
/// Sources: OBDb signal sets (github.com/OBDb, CC BY-SA 4.0): Toyota-Prius, Nissan-Leaf,
/// Suzuki-Swift. Byte positions are converted from OBDb bit offsets (`bix` / 8).
public struct BrainCandidate: Sendable, Identifiable, Hashable {
    public struct Hint: Sendable, Hashable {
        public var id: String
        public var name: String
        public var unit: String?
        public var formula: String
        public var min: Double?
        public var max: Double?
        /// What to read off the car to check it ("Battery % on the dash").
        public var check: String?
    }

    public var id: String
    public var vehicle: String
    /// Matched against the VIN manufacturer or the profile's make (lowercased contains).
    public var makes: [String]
    public var years: String?
    public var name: String
    public var header: String?
    public var receiveFilter: String?
    public var flowControlHeader: String?
    public var command: String
    public var hints: [Hint]
    public var source: String
    /// What the request covers ("Battery, Engine"), when the source says.
    public var group: String? = nil

    public var learnedRequest: VehicleBrain.LearnedRequest {
        VehicleBrain.LearnedRequest(id: "brain_" + id, name: name, header: header, receiveFilter: receiveFilter,
                                    flowControlHeader: flowControlHeader, command: command)
    }

    public func signal(_ h: Hint, verified: Bool) -> VehicleProfile.Signal {
        VehicleProfile.Signal(id: h.id, name: h.name, unit: h.unit, formula: h.formula, min: h.min, max: h.max,
                              decimals: nil, verified: verified, note: "Learned in the app from \(source)")
    }
}

public enum BrainCandidates {
    static let obdb = "OBDb community data (CC BY-SA 4.0)"

    public static let all: [BrainCandidate] = [
        // Nissan Leaf: Li-ion battery controller (LBC) 79B → 7BB, multi-frame, needs flow control to 79B.
        BrainCandidate(
            id: "leaf_lbc_2101_pre18", vehicle: "Nissan Leaf", makes: ["nissan"], years: "2011–2017",
            name: "Leaf battery controller 21 01", header: "79B", receiveFilter: "7BB", flowControlHeader: "79B",
            command: "21 01",
            hints: [
                .init(id: "leaf_hv_voltage", name: "HV Battery Voltage", unit: "V", formula: "u16(18)/100", min: 200, max: 410,
                      check: "Pack voltage if you have it; otherwise compare plugged-in vs. driving"),
                .init(id: "leaf_soc", name: "Battery Charge (BMS)", unit: "%", formula: "u24(29)/10000", min: 0, max: 100,
                      check: "Battery % on the dash (the BMS figure reads a few % higher)"),
                .init(id: "leaf_capacity", name: "Battery Capacity", unit: "Ah", formula: "u24(33)/10000", min: 0, max: 100,
                      check: "Should stay almost the same between readings"),
            ], source: obdb),
        BrainCandidate(
            id: "leaf_lbc_2101_18", vehicle: "Nissan Leaf", makes: ["nissan"], years: "2018 on",
            name: "Leaf battery controller 21 01 (2018 on)", header: "79B", receiveFilter: "7BB", flowControlHeader: "79B",
            command: "21 01",
            hints: [
                .init(id: "leaf_hv_voltage", name: "HV Battery Voltage", unit: "V", formula: "u16(18)/100", min: 200, max: 410, check: nil),
                .init(id: "leaf_soc", name: "Battery Charge (BMS)", unit: "%", formula: "u24(31)/8190-17", min: 0, max: 100,
                      check: "Battery % on the dash"),
                .init(id: "leaf_capacity", name: "Battery Capacity", unit: "Ah", formula: "u24(35)/10000", min: 0, max: 200, check: nil),
            ], source: obdb),
        BrainCandidate(
            id: "leaf_lbc_2104", vehicle: "Nissan Leaf", makes: ["nissan"], years: nil,
            name: "Leaf battery temperatures 21 04", header: "79B", receiveFilter: "7BB", flowControlHeader: "79B",
            command: "21 04",
            hints: [
                .init(id: "leaf_pack_t1", name: "Battery Temp 1", unit: "°C", formula: "s8(C)", min: -40, max: 80,
                      check: "Close to outside temperature after the car has stood overnight"),
                .init(id: "leaf_pack_t2", name: "Battery Temp 2", unit: "°C", formula: "s8(F)", min: -40, max: 80, check: nil),
                .init(id: "leaf_pack_t4", name: "Battery Temp 4", unit: "°C", formula: "s8(L)", min: -40, max: 80, check: nil),
            ], source: obdb),
        BrainCandidate(
            id: "leaf_vcm_1248", vehicle: "Nissan Leaf", makes: ["nissan"], years: "2013 on",
            name: "Leaf VCM battery current 22 12 48", header: "797", receiveFilter: "79A", flowControlHeader: "797",
            command: "22 12 48",
            hints: [
                .init(id: "leaf_hv_current", name: "HV Battery Current", unit: "A", formula: "s16(0)/2", min: -400, max: 400,
                      check: "Near 0 when parked and switched on; rises when accelerating"),
            ], source: obdb),
        BrainCandidate(
            id: "leaf_vcm_1103", vehicle: "Nissan Leaf", makes: ["nissan"], years: "2013 on",
            name: "Leaf VCM 12 V battery 22 11 03", header: "797", receiveFilter: "79A", flowControlHeader: "797",
            command: "22 11 03",
            hints: [
                .init(id: "leaf_12v", name: "12 V Battery", unit: "V", formula: "A/12.5", min: 9, max: 16,
                      check: "About 12.5 V switched off, 14+ V when ready to drive"),
            ], source: obdb),

        // Toyota Prius gen 3 (2010–2015): hybrid control 7E2 → 7EA, KWP-style 21 xx over CAN.
        BrainCandidate(
            id: "prius3_2198", vehicle: "Toyota Prius (gen 3)", makes: ["toyota", "lexus"], years: "2010–2015",
            name: "Prius HV battery current 21 98", header: "7E2", receiveFilter: "7EA", flowControlHeader: nil,
            command: "21 98",
            hints: [
                .init(id: "prius_hv_current", name: "HV Battery Current", unit: "A", formula: "u16(0)/100-327.68", min: -200, max: 200,
                      check: "Near 0 at rest; negative while regenerating (or the other way round)"),
            ], source: obdb),
        BrainCandidate(
            id: "prius3_2187", vehicle: "Toyota Prius (gen 3)", makes: ["toyota", "lexus"], years: "2010–2015",
            name: "Prius HV battery temperatures 21 87", header: "7E2", receiveFilter: "7EA", flowControlHeader: nil,
            command: "21 87",
            hints: [
                .init(id: "prius_hv_intake_t", name: "HV Battery Intake Temp", unit: "°C", formula: "u16(0)*255.9/65535-50",
                      min: -40, max: 80, check: "Close to cabin temperature"),
                .init(id: "prius_hv_t1", name: "HV Battery Temp 1", unit: "°C", formula: "u16(2)*255.9/65535-50", min: -40, max: 80, check: nil),
                .init(id: "prius_hv_t2", name: "HV Battery Temp 2", unit: "°C", formula: "u16(4)*255.9/65535-50", min: -40, max: 80, check: nil),
                .init(id: "prius_hv_t3", name: "HV Battery Temp 3", unit: "°C", formula: "u16(6)*255.9/65535-50", min: -40, max: 80, check: nil),
            ], source: obdb + "; positions from a summary, check them"),
        BrainCandidate(
            id: "prius3_2181", vehicle: "Toyota Prius (gen 3)", makes: ["toyota", "lexus"], years: "2010–2015",
            name: "Prius HV battery block voltages 21 81", header: "7E2", receiveFilter: "7EA", flowControlHeader: nil,
            command: "21 81",
            hints: (0..<14).map { i in
                .init(id: "prius_block_\(i + 1)_v", name: "HV Block \(i + 1)", unit: "V",
                      formula: "u16(\(i * 2))*79.99/65535", min: 10, max: 20,
                      check: i == 0 ? "All 14 blocks should read within about 0.3 V of each other" : nil)
            }, source: obdb + "; positions from a summary, check them"),

        // Land Cruiser 100 / LX470 automatic transmission temperatures, as shared by owners for
        // Torque (formula in °F: ((E*256+F)*7/100-400)/10, converted here to °C). Reported to work
        // on some 1998–2007 petrol trucks and to fail on others; untested on the 1HD-FTE diesel.
        BrainCandidate(
            id: "lc100_atf_21d9", vehicle: "Toyota Land Cruiser 100 / Lexus LX470", makes: ["toyota", "lexus"],
            years: "1998–2007 (owner reports vary)", name: "Transmission temperatures 21 D9",
            header: nil, receiveFilter: nil, flowControlHeader: nil, command: "21 D9",
            hints: [
                .init(id: "atf_pan_temp", name: "ATF Temp (pan)", unit: "°C", formula: "(u16(4)*0.007-72)*5/9",
                      min: -40, max: 150, check: "Close to coolant temperature after a long drive"),
                .init(id: "atf_converter_temp", name: "ATF Temp (converter)", unit: "°C",
                      formula: "(u16(6)*0.007-72)*5/9", min: -40, max: 160, check: nil),
            ], source: "Torque custom PIDs shared on owner forums (ih8mud, Tacoma World)"),
        BrainCandidate(
            id: "lc100_atf_21b4", vehicle: "Toyota Land Cruiser 100 / Lexus LX470", makes: ["toyota", "lexus"],
            years: "2003–2007 (A750F)", name: "Transmission data 21 B4 (capture and let the AI analyse)",
            header: nil, receiveFilter: nil, flowControlHeader: nil, command: "21 B4",
            hints: [], source: "owner forum reports (formula not published)"),

        // BYD battery management (for DM-i hybrids driven from the Generic OBD-II profile;
        // electric BYDs have their own profile with the full set).
        BrainCandidate(
            id: "byd_bms_soc", vehicle: "BYD (Atto 3, Dolphin, Seal, Sealion, Song DM-i...)", makes: ["byd"], years: nil,
            name: "BYD battery charge 22 00 05", header: "7E7", receiveFilter: "7EF", flowControlHeader: "7E7",
            command: "22 00 05",
            hints: [.init(id: "byd_soc", name: "HV Battery Charge", unit: "%", formula: "A", min: 0, max: 100,
                          check: "Battery % on the dash")],
            source: obdb),
        BrainCandidate(
            id: "byd_bms_current", vehicle: "BYD (Atto 3, Dolphin, Seal, Sealion, Song DM-i...)", makes: ["byd"], years: nil,
            name: "BYD battery current 22 00 09", header: "7E7", receiveFilter: "7EF", flowControlHeader: "7E7",
            command: "22 00 09",
            hints: [.init(id: "byd_hv_current", name: "HV Battery Current", unit: "A", formula: "u16le(0)/10-500",
                          min: -500, max: 600, check: "Near 0 when parked; changes sign under regeneration")],
            source: obdb),

        // Suzuki Swift: engine 7E0 → 7E8.
        BrainCandidate(
            id: "swift_2145", vehicle: "Suzuki Swift", makes: ["suzuki", "maruti"], years: nil,
            name: "Swift misfire counters 21 45", header: "7E0", receiveFilter: "7E8", flowControlHeader: nil,
            command: "21 45",
            hints: [
                .init(id: "swift_misfire_c1", name: "Misfires Cyl 1", unit: nil, formula: "D", min: 0, max: 254, check: "0 on a healthy engine"),
                .init(id: "swift_misfire_c2", name: "Misfires Cyl 2", unit: nil, formula: "E", min: 0, max: 254, check: nil),
                .init(id: "swift_misfire_c3", name: "Misfires Cyl 3", unit: nil, formula: "F", min: 0, max: 254, check: nil),
                .init(id: "swift_misfire_c4", name: "Misfires Cyl 4", unit: nil, formula: "G", min: 0, max: 254, check: nil),
            ], source: obdb),
    ]

    /// Candidates for a car, best matches first (all others follow, so nothing is hidden).
    public static func ranked(make: String?) -> [BrainCandidate] {
        let m = make?.lowercased() ?? ""
        guard !m.isEmpty else { return all }
        let hits = all.filter { c in c.makes.contains { m.contains($0) } }
        return hits + all.filter { !hits.contains($0) }
    }
}
