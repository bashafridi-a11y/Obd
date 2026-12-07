import Foundation

/// Adapter-level outcome printed instead of (or alongside) bus data.
public enum ELMStatus: Sendable, Equatable, CustomStringConvertible {
    case noData
    case unableToConnect
    case busInitError
    case canError
    case bufferFull
    case busBusy
    case busError
    case dataError          // "DATA ERROR" or "<DATA ERROR" suffix (bad checksum / framing)
    case rxError            // "<RX ERROR"
    case feedbackError      // "FB ERROR"
    case stopped
    case unknownCommand     // "?"
    case lowVoltageReset    // "LV RESET"
    case activityAlert      // "ACT ALERT"
    case internalError(String) // "ERR94" etc.

    public var description: String {
        switch self {
        case .noData: return "NO DATA"
        case .unableToConnect: return "UNABLE TO CONNECT"
        case .busInitError: return "BUS INIT ERROR"
        case .canError: return "CAN ERROR"
        case .bufferFull: return "BUFFER FULL"
        case .busBusy: return "BUS BUSY"
        case .busError: return "BUS ERROR"
        case .dataError: return "DATA ERROR"
        case .rxError: return "RX ERROR"
        case .feedbackError: return "FB ERROR"
        case .stopped: return "STOPPED"
        case .unknownCommand: return "?"
        case .lowVoltageReset: return "LV RESET"
        case .activityAlert: return "ACT ALERT"
        case .internalError(let s): return s
        }
    }

    /// Errors that mean the vehicle link is gone and the bus must be re-initialised.
    public var requiresBusReinit: Bool {
        switch self {
        case .unableToConnect, .busInitError, .busError, .lowVoltageReset, .canError: return true
        default: return false
        }
    }
}

/// A reply classified into status, informational and data lines.
public struct ELMReply: Sendable, Equatable {
    public var raw: ELMRawReply?
    public var status: ELMStatus?
    public var isOK = false
    public var info: [String] = []       // SEARCHING..., BUS INIT: ...OK, ELM327 v1.5, voltages
    public var dataLines: [String] = []  // lines that look like hex bus data

    public init(lines: [String], raw: ELMRawReply? = nil) {
        self.raw = raw
        for line in lines {
            let u = line.uppercased()
            if u == "OK" { isOK = true; continue }
            if u.hasPrefix("SEARCHING") { info.append(line); continue }
            if u.hasPrefix("BUS INIT") {
                if u.contains("ERROR") { status = .busInitError } else if u.contains("OK") { isOK = true }
                info.append(line); continue
            }
            if let s = Self.statusLine(u) { status = s; continue }
            if u.hasSuffix("<DATA ERROR") || u.hasSuffix("<RX ERROR") {
                status = u.hasSuffix("<RX ERROR") ? .rxError : .dataError
                continue   // the bytes on this line are untrustworthy
            }
            if Self.isDataLine(u) { dataLines.append(u) } else { info.append(line) }
        }
    }

    public init(_ raw: ELMRawReply) { self.init(lines: raw.lines, raw: raw) }

    public var text: String { info.joined(separator: " ") }

    static func statusLine(_ u: String) -> ELMStatus? {
        switch u {
        case "NO DATA": return .noData
        case "?": return .unknownCommand
        case "STOPPED": return .stopped
        case "BUFFER FULL": return .bufferFull
        case "BUS BUSY": return .busBusy
        case "BUS ERROR": return .busError
        case "CAN ERROR": return .canError
        case "DATA ERROR": return .dataError
        case "FB ERROR": return .feedbackError
        case "LV RESET": return .lowVoltageReset
        case "ACT ALERT": return .activityAlert
        default: break
        }
        if u.hasPrefix("UNABLE TO CONNECT") { return .unableToConnect }
        if u.count == 5, u.hasPrefix("ERR"), u.dropFirst(3).allSatisfy(\.isHexDigit) { return .internalError(u) }
        return nil
    }

    /// Hex bytes with optional spaces, or ELM's H0 multi-frame forms ("014", "0: 49 02 ...").
    static func isDataLine(_ u: String) -> Bool {
        var s = Substring(u)
        if let colon = s.firstIndex(of: ":"), s[..<colon].allSatisfy(\.isHexDigit), s.distance(from: s.startIndex, to: colon) == 1 {
            s = s[s.index(after: colon)...]
        }
        let compact = s.filter { $0 != " " }
        return !compact.isEmpty && compact.allSatisfy(\.isHexDigit)
    }
}

// MARK: - Bus kind

/// Physical/link layer family, derived from the ELM protocol number (ATDPN).
public enum BusKind: Sendable, Equatable {
    case j1850, kLine, can11, can29, unknown

    public init(elmProtocol: String) {
        var p = elmProtocol.uppercased().trimmingCharacters(in: .whitespaces)
        if p.count == 2, p.hasPrefix("A") { p.removeFirst() }   // "A6" = auto-selected 6
        switch p {
        case "1", "2": self = .j1850
        case "3", "4", "5": self = .kLine
        case "6", "8", "B": self = .can11
        case "7", "9", "A", "C": self = .can29
        default: self = .unknown
        }
    }

    public var isCAN: Bool { self == .can11 || self == .can29 }
}

// MARK: - Frame parsing

/// One reassembled diagnostic message from one ECU.
public struct ECUMessage: Sendable, Equatable {
    /// CAN id ("7EC", "18DAF110") or K-Line/J1850 source address ("13").
    public var source: String
    public var payload: [UInt8]
    public var checksumValid: Bool = true
}

public enum FrameParser {

    /// Converts the data lines of one reply into ECU messages.
    /// - Parameters:
    ///   - headersOn: whether ATH1 is active.
    ///   - issues: receives non-fatal problems (bad checksum, ISO-TP sequence errors).
    public static func messages(from lines: [String], bus: BusKind, headersOn: Bool,
                                issues: inout [String]) -> [ECUMessage] {
        guard !lines.isEmpty else { return [] }

        if !headersOn {
            return headerlessMessages(lines, bus: bus)
        }

        let canFraming = bus.isCAN || (bus == .unknown && lines.first.map(looksLikeCAN11) == true)
        switch bus {
        case _ where canFraming:
            let idLen = bus == .can29 ? 8 : 3
            var assembler = ISOTPAssembler()
            for line in lines {
                let compact = line.filter { $0 != " " }
                guard compact.count > idLen, (compact.count - idLen) % 2 == 0,
                      let bytes = Hex.bytes(String(compact.dropFirst(idLen))) else {
                    issues.append("unparseable CAN line: \(line)"); continue
                }
                assembler.push(id: String(compact.prefix(idLen)), frame: bytes)
            }
            issues.append(contentsOf: assembler.errors)
            return assembler.completed

        default:   // K-Line, J1850, or unknown without CAN-looking ids
            return lines.compactMap { line in
                guard let bytes = Hex.bytes(line), bytes.count >= 4 else {
                    issues.append("short K-Line frame: \(line)"); return nil
                }
                return kLineMessage(bytes, verifyChecksum: bus != .j1850, issues: &issues)
            }
        }
    }

    /// K-Line (ISO 9141-2 / ISO 14230 KWP2000) or J1850 frame with header + checksum.
    /// J1850 ends in a CRC rather than an additive checksum, so it is not verified here.
    static func kLineMessage(_ bytes: [UInt8], verifyChecksum: Bool, issues: inout [String]) -> ECUMessage? {
        let fmt = bytes[0]
        var dataStart = 3
        var dataEnd = bytes.count - 1   // last byte = checksum

        // KWP2000 format byte: A1 A0 L5..L0. Address mode bits set and non-zero length => exact length.
        if fmt & 0x80 != 0 {
            let len = Int(fmt & 0x3F)
            if len == 0 {
                guard bytes.count >= 5 else { return nil }
                dataStart = 4
                dataEnd = min(bytes.count - 1, 4 + Int(bytes[3]))
            } else {
                dataEnd = min(bytes.count - 1, 3 + len)
            }
        }
        guard dataStart < dataEnd else { return nil }

        let sum = bytes[..<(bytes.count - 1)].reduce(UInt8(0)) { $0 &+ $1 }
        let valid = !verifyChecksum || sum == bytes[bytes.count - 1]
        if !valid { issues.append("checksum mismatch: \(Hex.string(bytes))") }

        return ECUMessage(source: String(format: "%02X", bytes[2]),
                          payload: Array(bytes[dataStart..<dataEnd]),
                          checksumValid: valid)
    }

    /// ATH0 output: either plain payload lines or the "LEN / n: data" CAN multi-frame form.
    static func headerlessMessages(_ lines: [String], bus: BusKind) -> [ECUMessage] {
        var result: [ECUMessage] = []
        var pendingLength: Int?
        var multi: [UInt8] = []

        func flushMulti() {
            if let len = pendingLength {
                result.append(ECUMessage(source: "?", payload: Array(multi.prefix(len))))
            }
            pendingLength = nil
            multi.removeAll()
        }

        for line in lines {
            let compact = line.filter { $0 != " " }
            if compact.count == 3, let len = Int(compact, radix: 16), bus.isCAN || bus == .unknown {
                flushMulti()
                pendingLength = len
            } else if let colon = compact.firstIndex(of: ":") {
                if let b = Hex.bytes(String(compact[compact.index(after: colon)...])) { multi.append(contentsOf: b) }
            } else if let b = Hex.bytes(compact) {
                flushMulti()
                result.append(ECUMessage(source: "?", payload: b))
            }
        }
        flushMulti()
        return result
    }

    static func looksLikeCAN11(_ line: String) -> Bool {
        let parts = line.split(separator: " ")
        return parts.first?.count == 3
    }
}

// MARK: - ISO-TP (ISO 15765-2) reassembly

/// Reassembles single/first/consecutive frames per CAN id. The ELM327 sends the
/// flow-control frame itself (ATCFC1 / ATFCSH / ATFCSD); we only see the ECU side.
public struct ISOTPAssembler: Sendable {
    struct Partial { var expected: Int; var data: [UInt8]; var nextSeq: UInt8 }

    public private(set) var completed: [ECUMessage] = []
    public private(set) var errors: [String] = []
    private var partials: [String: Partial] = [:]

    public init() {}

    public mutating func push(id: String, frame: [UInt8]) {
        guard let pci = frame.first else { return }
        switch pci >> 4 {
        case 0x0: // Single frame
            var len = Int(pci & 0x0F)
            var start = 1
            if len == 0, frame.count > 1 { len = Int(frame[1]); start = 2 }   // CAN-FD escape
            guard frame.count >= start + len, len > 0 else {
                errors.append("\(id): bad single frame \(Hex.string(frame))"); return
            }
            completed.append(ECUMessage(source: id, payload: Array(frame[start..<(start + len)])))

        case 0x1: // First frame
            guard frame.count >= 2 else { errors.append("\(id): short first frame"); return }
            var len = Int(pci & 0x0F) << 8 | Int(frame[1])
            var start = 2
            if len == 0, frame.count >= 6 {   // >4095-byte escape
                len = frame[2...5].reduce(0) { $0 << 8 | Int($1) }
                start = 6
            }
            if partials[id] != nil { errors.append("\(id): first frame interrupted previous message") }
            partials[id] = Partial(expected: len, data: Array(frame[start...]), nextSeq: 1)
            finishIfComplete(id)

        case 0x2: // Consecutive frame
            guard var p = partials[id] else {
                errors.append("\(id): consecutive frame without first frame"); return
            }
            let seq = pci & 0x0F
            guard seq == p.nextSeq else {
                errors.append("\(id): sequence error, expected \(p.nextSeq) got \(seq)")
                partials[id] = nil
                return
            }
            p.data.append(contentsOf: frame.dropFirst())
            p.nextSeq = (p.nextSeq + 1) & 0x0F
            partials[id] = p
            finishIfComplete(id)

        case 0x3: // Flow control from the ECU side (seen with ATMA) – ignore.
            break

        default:
            errors.append("\(id): unknown PCI \(String(format: "%02X", pci))")
        }
    }

    private mutating func finishIfComplete(_ id: String) {
        guard let p = partials[id], p.data.count >= p.expected else { return }
        completed.append(ECUMessage(source: id, payload: Array(p.data.prefix(p.expected))))
        partials[id] = nil
    }

    /// Ids whose multi-frame message never completed (frames lost / timeout).
    public var incompleteIDs: [String] { Array(partials.keys) }
}
