import Foundation

/// Standard SAE J1979 diagnostic services beyond live PIDs: supported-PID discovery,
/// I/M readiness, freeze frame, vehicle information (Mode 09) and on-board monitor
/// test results (Mode 06). Pure decoding lives in static functions so it can be unit
/// tested without an adapter.
public struct OBD2Services: Sendable {
    public let session: ELM327SessionManager

    public init(session: ELM327SessionManager) { self.session = session }

    // MARK: Supported PIDs

    /// Walks 00, 20, 40 ... while the "next range supported" bit is set. Union over all ECUs.
    public func supportedPIDs(mode: UInt8 = 0x01) async throws -> Set<UInt8> {
        var result = Set<UInt8>()
        var base: UInt8 = 0x00
        while true {
            // Some ECUs advertise the next range but answer it with NO DATA: stop there.
            guard let msgs = try await Self.rangeQuery(session, String(format: "%02X %02X", mode, base), first: base == 0)
            else { break }
            var more = false
            for m in msgs {
                guard let data = Self.positiveData(m.payload, sid: mode, echo: [base]), data.count >= 4 else { continue }
                let pids = Self.decodeSupportedBitmap(Array(data.prefix(4)), base: base)
                result.formUnion(pids)
                if pids.contains(base &+ 0x20) { more = true }
            }
            guard more, base < 0xE0 else { break }
            base &+= 0x20
        }
        return result
    }

    public static func decodeSupportedBitmap(_ bytes: [UInt8], base: UInt8) -> Set<UInt8> {
        var out = Set<UInt8>()
        for (i, byte) in bytes.prefix(4).enumerated() {
            for bit in 0..<8 where byte & (0x80 >> bit) != 0 {
                out.insert(base &+ UInt8(i * 8 + bit + 1))
            }
        }
        return out
    }

    // MARK: Readiness (Mode 01 PID 01)

    public struct Readiness: Sendable, Equatable {
        public struct Monitor: Sendable, Equatable, Identifiable {
            public let name: String
            public let complete: Bool
            public var id: String { name }
        }
        public var milOn: Bool
        public var dtcCount: Int
        public var compressionIgnition: Bool
        public var monitors: [Monitor]   // only monitors the ECU reports as available
        public var ecu: String

        public var allComplete: Bool { monitors.allSatisfy(\.complete) }
    }

    public func readiness() async throws -> [Readiness] {
        let msgs = try await session.query("01 01")
        return msgs.compactMap { m in
            Self.positiveData(m.payload, sid: 0x01, echo: [0x01]).flatMap { Self.decodeReadiness($0, ecu: m.source) }
        }
    }

    /// A: bit7 MIL, bits0-6 DTC count. B: bit3 = compression ignition, bits 0-2 available,
    /// bits 4-6 incomplete (continuous monitors). C: available, D: incomplete (non-continuous).
    public static func decodeReadiness(_ d: [UInt8], ecu: String) -> Readiness? {
        guard d.count >= 4 else { return nil }
        let a = d[0], b = d[1], c = d[2], dd = d[3]
        let diesel = b & 0x08 != 0
        var monitors: [Readiness.Monitor] = []
        let continuous = ["Misfire", "Fuel System", "Components"]
        for (i, name) in continuous.enumerated() where b & (1 << i) != 0 {
            monitors.append(.init(name: name, complete: b & (1 << (i + 4)) == 0))
        }
        let names = diesel
            ? ["NMHC Catalyst", "NOx/SCR Aftertreatment", "-", "Boost Pressure", "-", "Exhaust Gas Sensor", "PM Filter", "EGR/VVT"]
            : ["Catalyst", "Heated Catalyst", "Evaporative System", "Secondary Air", "A/C Refrigerant", "Oxygen Sensor", "Oxygen Sensor Heater", "EGR/VVT"]
        for bit in 0..<8 where c & (1 << bit) != 0 && names[bit] != "-" {
            monitors.append(.init(name: names[bit], complete: dd & (1 << bit) == 0))
        }
        return Readiness(milOn: a & 0x80 != 0, dtcCount: Int(a & 0x7F),
                         compressionIgnition: diesel, monitors: monitors, ecu: ecu)
    }

    // MARK: Freeze frame (Mode 02)

    /// Reads freeze-frame values for the given PIDs, decoded with the same formulas as Mode 01.
    /// `formulas` maps PID → formula (from the obd2 profile's Mode 01 requests).
    public func freezeFrame(pids: [UInt8], frame: UInt8 = 0,
                            formulas: [UInt8: Formula]) async throws -> [UInt8: Double] {
        var out: [UInt8: Double] = [:]
        for pid in pids {
            let msgs = try await session.query(String(format: "02 %02X %02X", pid, frame))
            for m in msgs {
                // 42 PID FRAME data...
                guard let data = Self.positiveData(m.payload, sid: 0x02, echo: [pid, frame]),
                      let f = formulas[pid], let v = try? f.evaluate(bytes: data) else { continue }
                out[pid] = v
                break
            }
        }
        return out
    }

    /// The DTC that triggered the freeze frame (Mode 02 PID 02).
    public func freezeFrameDTC(frame: UInt8 = 0) async throws -> String? {
        let msgs = try await session.query(String(format: "02 02 %02X", frame))
        for m in msgs {
            if let d = Self.positiveData(m.payload, sid: 0x02, echo: [0x02, frame]), d.count >= 2, d[0] | d[1] != 0 {
                return DiagnosticTroubleCode.sae(d[0], d[1])
            }
        }
        return nil
    }

    // MARK: Vehicle information (Mode 09)

    public struct VehicleInformation: Sendable, Equatable {
        public var vin: String?
        public var calibrationIDs: [String] = []
        public var cvns: [String] = []
        public var ecuNames: [String: String] = [:]
    }

    public func vehicleInformation() async throws -> VehicleInformation {
        var info = VehicleInformation()
        if let msgs = try? await session.query("09 02", timeout: .seconds(5)) {
            info.vin = Self.decodeVIN(msgs)
        }
        if let msgs = try? await session.query("09 04", timeout: .seconds(5)) {
            info.calibrationIDs = msgs.flatMap { Self.decodeASCIIRecords($0.payload, pid: 0x04, recordLength: 16) }
        }
        if let msgs = try? await session.query("09 06", timeout: .seconds(5)) {
            info.cvns = msgs.flatMap { m -> [String] in
                guard let d = Self.positiveData(m.payload, sid: 0x09, echo: [0x06]), d.count > 1 else { return [] }
                return stride(from: 1, to: d.count - 3, by: 4).map { Hex.string(d[$0..<($0 + 4)], separator: "") }
            }
        }
        if let msgs = try? await session.query("09 0A", timeout: .seconds(5)) {
            for m in msgs {
                if let name = Self.decodeASCIIRecords(m.payload, pid: 0x0A, recordLength: 20).first {
                    info.ecuNames[m.source] = name
                }
            }
        }
        return info
    }

    /// CAN: one message `49 02 01` + 17 ASCII. K-Line/J1850: five messages `49 02 nn` + 4 bytes.
    public static func decodeVIN(_ msgs: [ECUMessage]) -> String? {
        var bytes: [UInt8] = []
        let positives = msgs.filter { $0.payload.count > 3 && $0.payload[0] == 0x49 && $0.payload[1] == 0x02 }
        if positives.count == 1 {
            bytes = Array(positives[0].payload.dropFirst(3))
        } else {
            for m in positives.sorted(by: { $0.payload[2] < $1.payload[2] }) { bytes += m.payload.dropFirst(3) }
        }
        let ascii = String(decoding: bytes.filter { $0 >= 0x20 && $0 < 0x7F }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        guard ascii.count >= 17 else { return ascii.isEmpty ? nil : ascii }
        return String(ascii.suffix(17))
    }

    static func decodeASCIIRecords(_ payload: [UInt8], pid: UInt8, recordLength: Int) -> [String] {
        guard let d = positiveData(payload, sid: 0x09, echo: [pid]), d.count > 1 else { return [] }
        let body = Array(d.dropFirst())   // first byte = number of data items
        return stride(from: 0, to: body.count, by: recordLength).map { start in
            let rec = body[start..<min(start + recordLength, body.count)]
            return String(decoding: rec.filter { $0 >= 0x20 && $0 < 0x7F }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    // MARK: Mode 06 (CAN format)

    public struct MonitorTestResult: Sendable, Equatable, Identifiable {
        public let mid: UInt8
        public let tid: UInt8
        public let unitID: UInt8
        public let value: Double
        public let min: Double
        public let max: Double
        public let unit: String
        public let ecu: String

        public var id: String { String(format: "%@-%02X-%02X", ecu, mid, tid) }
        public var passed: Bool { value >= min && value <= max }
    }

    /// Reads every supported monitor id. CAN vehicles only (pre-CAN Mode 06 is manufacturer-defined).
    public func monitorTestResults() async throws -> [MonitorTestResult] {
        guard await session.busKind.isCAN else {
            throw SessionError.unsupportedOperation("Mode 06 decoding needs ISO 15765-4 CAN")
        }
        var mids = Set<UInt8>()
        var base: UInt8 = 0
        while true {
            guard let msgs = try await Self.rangeQuery(session, String(format: "06 %02X", base), first: base == 0)
            else { break }
            var more = false
            for m in msgs {
                guard let d = Self.positiveData(m.payload, sid: 0x06, echo: [base]), d.count >= 4 else { continue }
                let s = Self.decodeSupportedBitmap(Array(d.prefix(4)), base: base)
                mids.formUnion(s.filter { $0 % 0x20 != 0 })
                if s.contains(base &+ 0x20) { more = true }
            }
            guard more, base < 0xE0 else { break }
            base &+= 0x20
        }
        var results: [MonitorTestResult] = []
        for mid in mids.sorted() {
            guard let msgs = try? await session.query(String(format: "06 %02X", mid)) else { continue }
            for m in msgs { results += Self.decodeMode06(m.payload, ecu: m.source) }
        }
        return results
    }

    /// `46 MID [TID UASID VALh VALl MINh MINl MAXh MAXl]...` (the MID repeats before each record).
    public static func decodeMode06(_ p: [UInt8], ecu: String) -> [MonitorTestResult] {
        guard p.first == 0x46, p.count >= 10 else { return [] }
        var out: [MonitorTestResult] = []
        var i = 1
        while i + 8 < p.count {
            let mid = p[i], tid = p[i + 1], uas = p[i + 2]
            func raw(_ k: Int) -> UInt16 { UInt16(p[k]) << 8 | UInt16(p[k + 1]) }
            let (scale, offset, unit, signed) = UnitScaling.lookup(uas)
            func conv(_ r: UInt16) -> Double {
                let v = signed ? Double(Int16(bitPattern: r)) : Double(r)
                return v * scale + offset
            }
            out.append(MonitorTestResult(mid: mid, tid: tid, unitID: uas, value: conv(raw(i + 3)),
                                         min: conv(raw(i + 5)), max: conv(raw(i + 7)), unit: unit, ecu: ecu))
            i += 9
        }
        return out
    }

    /// Partial SAE J1979 Unit and Scaling ID table. Unknown ids are shown raw.
    enum UnitScaling {
        static func lookup(_ id: UInt8) -> (Double, Double, String, Bool) {
            let signed = id & 0x80 != 0
            let base = id & 0x7F
            let t: (Double, Double, String)
            switch base {
            case 0x01: t = (1, 0, "")
            case 0x02: t = (0.1, 0, "")
            case 0x03: t = (0.01, 0, "")
            case 0x04: t = (0.001, 0, "")
            case 0x07: t = (0.25, 0, "rpm")
            case 0x09: t = (1, 0, "km/h")
            case 0x0A: t = (0.122, 0, "mV")
            case 0x0B: t = (0.001, 0, "V")
            case 0x0C: t = (0.01, 0, "V")
            case 0x0D: t = (0.00390625, 0, "mA")
            case 0x0E: t = (0.001, 0, "A")
            case 0x10: t = (1, 0, "ms")
            case 0x12: t = (1, 0, "s")
            case 0x14: t = (1, 0, "Ω")
            case 0x16: t = (0.1, -40, "°C")
            case 0x1A: t = (1, 0, "kPa")
            case 0x24: t = (1, 0, "counts")
            case 0x27: t = (0.01, 0, "g/s")
            case 0x2F: t = (0.01, 0, "%")
            default: t = (1, 0, String(format: "raw (UASID %02X)", id))
            }
            return (t.0, t.1, t.2, signed)
        }
    }

    // MARK: Helpers

    /// First range query errors propagate; later ranges that answer NO DATA / NRC end discovery.
    static func rangeQuery(_ session: ELM327SessionManager, _ hex: String, first: Bool) async throws -> [ECUMessage]? {
        do {
            return try await session.query(hex, timeout: .seconds(5))
        } catch let e as SessionError where !first && ELM327SessionManager.isUnsupportedReply(e) {
            return nil
        }
    }

    static func positiveData(_ p: [UInt8], sid: UInt8, echo: [UInt8]) -> [UInt8]? {
        guard p.first == sid &+ 0x40, p.count >= 1 + echo.count, Array(p[1..<(1 + echo.count)]) == echo else { return nil }
        return Array(p.dropFirst(1 + echo.count))
    }
}
