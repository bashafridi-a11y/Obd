import Foundation

/// UDS / KWP2000 negative response code (third byte of `7F <SID> <NRC>`).
public struct NegativeResponse: Sendable, Equatable, CustomStringConvertible {
    public let service: UInt8
    public let code: UInt8

    public init(service: UInt8, code: UInt8) { self.service = service; self.code = code }

    /// Parses a `7F sid nrc` payload; nil for anything else.
    public init?(payload p: [UInt8]) {
        guard p.count >= 3, p[0] == 0x7F else { return nil }
        self.init(service: p[1], code: p[2])
    }

    public var isResponsePending: Bool { code == 0x78 }
    public var isBusy: Bool { code == 0x21 }

    public var description: String {
        String(format: "7F %02X %02X ", service, code) + (Self.names[code] ?? "unknown NRC")
    }

    static let names: [UInt8: String] = [
        0x10: "generalReject",
        0x11: "serviceNotSupported",
        0x12: "subFunctionNotSupported / invalidFormat",
        0x13: "incorrectMessageLength",
        0x14: "responseTooLong",
        0x21: "busyRepeatRequest",
        0x22: "conditionsNotCorrect",
        0x24: "requestSequenceError",
        0x31: "requestOutOfRange",
        0x33: "securityAccessDenied",
        0x35: "invalidKey",
        0x72: "generalProgrammingFailure",
        0x78: "requestCorrectlyReceived-ResponsePending",
        0x7E: "subFunctionNotSupportedInActiveSession",
        0x7F: "serviceNotSupportedInActiveSession",
    ]
}

public enum DecodeError: Error, Sendable, Equatable, CustomStringConvertible {
    case adapter(ELMStatus)
    case negative(NegativeResponse)
    case noMatchingResponse
    case tooShort(expected: Int, got: Int)

    public var description: String {
        switch self {
        case .adapter(let s): return s.description
        case .negative(let n): return n.description
        case .noMatchingResponse: return "no positive response"
        case .tooShort(let e, let g): return "reply too short (\(g) < \(e) bytes)"
        }
    }
}

/// Matches ECU messages to a request and strips SID + echoed identifier.
public enum ResponseMatcher {
    public struct Match: Sendable, Equatable {
        public let source: String
        /// Bytes after the positive SID and echo: formula byte `A` is `data[0]`.
        public let data: [UInt8]
        public let fullPayload: [UInt8]
    }

    public static func match(request: [UInt8], echoBytes: Int, messages: [ECUMessage],
                             preferredSource: String? = nil) -> Result<Match, DecodeError> {
        guard let sid = request.first else { return .failure(.noMatchingResponse) }
        let echo = Array(request.dropFirst().prefix(echoBytes))
        var negative: NegativeResponse?

        let ordered = preferredSource.map { pref in
            messages.sorted { ($0.source == pref ? 0 : 1) < ($1.source == pref ? 0 : 1) }
        } ?? messages

        for m in ordered {
            let p = m.payload
            if p.count >= 3, p[0] == 0x7F, p[1] == sid {
                negative = NegativeResponse(service: sid, code: p[2])
                continue
            }
            guard p.first == sid &+ 0x40, p.count >= 1 + echo.count,
                  Array(p[1..<(1 + echo.count)]) == echo else { continue }
            return .success(Match(source: m.source, data: Array(p.dropFirst(1 + echo.count)), fullPayload: p))
        }
        if let negative { return .failure(.negative(negative)) }
        return .failure(.noMatchingResponse)
    }
}

// MARK: - DTCs

public struct DiagnosticTroubleCode: Sendable, Hashable, Identifiable, CustomStringConvertible {
    public let code: String          // "P0301", or "P0301-1C" for UDS failure-type byte
    public let raw: UInt32
    public let status: UInt8?        // KWP 0x18 / UDS status byte
    public let ecu: String

    public var id: String { ecu + ":" + code }
    public var description: String { status.map { code + String(format: " (status %02X)", $0) } ?? code }

    /// SAE J2012 two-byte encoding: bits 15-14 system letter, 13-12 first digit, then 3 hex digits.
    public static func sae(_ hi: UInt8, _ lo: UInt8) -> String {
        let letters: [Character] = ["P", "C", "B", "U"]
        let letter = letters[Int(hi >> 6)]
        let d1 = (hi >> 4) & 0x03
        return String(letter) + String(d1) + String(format: "%01X%02X", hi & 0x0F, lo)
    }
}

public enum DTCDecoder {
    /// - Parameter canFraming: Mode 03 on CAN has a DTC count byte after `43`; K-Line/J1850 do not.
    public static func decode(_ format: VehicleProfile.DTCOperation.Format, payload p: [UInt8],
                              ecu: String, canFraming: Bool) -> [DiagnosticTroubleCode] {
        var out: [DiagnosticTroubleCode] = []
        func pairCodes(from start: Int, stride step: Int, statusOffset: Int?) {
            var i = start
            while i + 1 < p.count, i + (statusOffset ?? 1) < p.count {
                let hi = p[i], lo = p[i + 1]
                if hi != 0 || lo != 0 {
                    out.append(DiagnosticTroubleCode(code: DiagnosticTroubleCode.sae(hi, lo),
                                                     raw: UInt32(hi) << 8 | UInt32(lo),
                                                     status: statusOffset.map { p[i + $0] },
                                                     ecu: ecu))
                }
                i += step
            }
        }

        switch format {
        case .obd03:
            // 43 [n] hi lo hi lo ...   (also 47 / 4A for modes 07 / 0A)
            pairCodes(from: canFraming ? 2 : 1, stride: 2, statusOffset: nil)
        case .kwp13:
            // 53 n hi lo ...
            pairCodes(from: 2, stride: 2, statusOffset: nil)
        case .kwp18:
            // 58 n hi lo status ...
            pairCodes(from: 2, stride: 3, statusOffset: 2)
        case .uds19:
            // 59 02 availabilityMask [hi mid failureType status]...
            var i = 3
            while i + 3 < p.count {
                let hi = p[i], mid = p[i + 1], ft = p[i + 2], st = p[i + 3]
                if hi != 0 || mid != 0 || ft != 0 {
                    let code = DiagnosticTroubleCode.sae(hi, mid) + String(format: "-%02X", ft)
                    out.append(DiagnosticTroubleCode(code: code,
                                                     raw: UInt32(hi) << 16 | UInt32(mid) << 8 | UInt32(ft),
                                                     status: st, ecu: ecu))
                }
                i += 4
            }
        case .ack:
            break
        }
        return out
    }
}
