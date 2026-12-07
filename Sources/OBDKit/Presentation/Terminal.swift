import Foundation

/// One line in the Raw Terminal transcript.
public struct TerminalLine: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable { case command, response, decoded, info, error }
    public let id: Int
    public let kind: Kind
    public let text: String
    public let time: Date
}

/// A named list of commands sent in order (e.g. a manual Toyota init).
public struct TerminalMacro: Sendable, Hashable, Identifiable, Codable {
    public var name: String
    public var commands: [String]
    public var id: String { name }

    public init(name: String, commands: [String]) { self.name = name; self.commands = commands }

    public static func builtins(for family: VehicleProfile.Family?) -> [TerminalMacro] {
        var m = [
            TerminalMacro(name: "Adapter info", commands: ["ATI", "AT@1", "STI", "ATRV", "ATDP", "ATDPN"]),
            TerminalMacro(name: "Reset adapter", commands: ["ATZ", "ATE0", "ATL0", "ATS1", "ATH1"]),
        ]
        switch family {
        case .toyotaMOBD:
            m += [
                TerminalMacro(name: "Toyota K-Line init (0x13)",
                              commands: ["ATZ", "ATE0", "ATL0", "ATS0", "ATH1", "ATSP4", "ATIB96", "ATIIA13",
                                         "ATKW0", "ATSH8113F1", "ATSTFF", "ATSI", "ATKW"]),
                TerminalMacro(name: "Toyota block 01", commands: ["2101"]),
                TerminalMacro(name: "Toyota DTCs (KWP 13)", commands: ["13"]),
                TerminalMacro(name: "Keep-alive 3E", commands: ["3E01"]),
            ]
        case .udsEV:
            m += [
                TerminalMacro(name: "BMS 22 01 01", commands: ["ATSP6", "ATSH7E4", "ATCRA7EC", "220101", "ATCRA"]),
                TerminalMacro(name: "Extended session (BMS)", commands: ["ATSH7E4", "1003"]),
            ]
        default:
            m += [
                TerminalMacro(name: "Supported PIDs", commands: ["0100", "0120", "0140"]),
                TerminalMacro(name: "VIN", commands: ["0902"]),
                TerminalMacro(name: "Stored DTCs", commands: ["03"]),
            ]
        }
        return m
    }
}

/// Raw Terminal state: transcript, command history with up/down recall, input normalisation.
public struct TerminalState: Sendable, Equatable {
    public private(set) var lines: [TerminalLine] = []
    public private(set) var history: [String] = []
    public var maxLines = 2000
    public var maxHistory = 100
    public var showDecoded = true
    private var nextID = 0
    private var cursor: Int?

    public init() {}

    /// Uppercases, trims, and validates a typed command. Hex requests keep their spacing
    /// (the ELM ignores spaces); empty input is rejected.
    public static func normalize(_ input: String) -> String? {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 64 else { return nil }
        guard t.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 }) else { return nil }
        return t.uppercased()
    }

    /// Classifies a command so the UI can warn before bus-disturbing commands.
    public static func isDisruptive(_ command: String) -> Bool {
        let c = command.uppercased().filter { $0 != " " }
        return c == "04" || c == "14" || c.hasPrefix("14FF") || c == "ATZ" || c == "ATWS" || c == "ATD" || c.hasPrefix("ATPP")
    }

    public mutating func append(_ kind: TerminalLine.Kind, _ text: String, at time: Date = Date()) {
        lines.append(TerminalLine(id: nextID, kind: kind, text: text, time: time))
        nextID += 1
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
    }

    public mutating func recordCommand(_ command: String, at time: Date = Date()) {
        append(.command, command, at: time)
        if history.last != command { history.append(command) }
        if history.count > maxHistory { history.removeFirst(history.count - maxHistory) }
        cursor = nil
    }

    /// Adds the adapter reply (raw lines) and, for bus data, the decoded ECU messages.
    public mutating func recordReply(_ reply: ELMReply, frames: [ECUMessage], elapsed: Duration?, at time: Date = Date()) {
        let raw = reply.raw?.lines ?? (reply.info + reply.dataLines + (reply.status.map { ["\($0)"] } ?? []))
        if raw.isEmpty { append(reply.isOK ? .response : .info, reply.isOK ? "OK" : "(no reply)", at: time) }
        for l in raw { append(reply.status != nil && !Self.looksLikeData(l) ? .error : .response, l, at: time) }
        if showDecoded {
            for f in frames {
                var t = "\(f.source): " + Hex.string(f.payload)
                if let nrc = NegativeResponse(payload: f.payload) { t += "  → \(nrc)" }
                if !f.checksumValid { t += "  (bad checksum)" }
                append(.decoded, t, at: time)
            }
        }
        if let e = elapsed {
            let ms = Int(Double(e.components.seconds) * 1000 + Double(e.components.attoseconds) / 1e15)
            append(.info, "\(ms) ms", at: time)
        }
    }

    public mutating func recordError(_ message: String, at time: Date = Date()) { append(.error, message, at: time) }

    public mutating func clear() { lines.removeAll() }

    public enum Direction { case older, newer }

    /// Shell-style history recall. Returns the command to place in the input field.
    public mutating func recall(_ d: Direction) -> String? {
        guard !history.isEmpty else { return nil }
        switch d {
        case .older:
            let i = cursor.map { Swift.max(0, $0 - 1) } ?? history.count - 1
            cursor = i
            return history[i]
        case .newer:
            guard let c = cursor else { return nil }
            if c + 1 >= history.count { cursor = nil; return "" }
            cursor = c + 1
            return history[c + 1]
        }
    }

    public func transcript() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withTime, .withColonSeparatorInTime, .withFractionalSeconds]
        return lines.map { l in
            let prefix: String
            switch l.kind {
            case .command: prefix = "> "
            case .decoded: prefix = "  = "
            case .info: prefix = "  # "
            case .error: prefix = "  ! "
            case .response: prefix = "  "
            }
            return f.string(from: l.time) + " " + prefix + l.text
        }.joined(separator: "\n") + "\n"
    }

    static func looksLikeData(_ s: String) -> Bool { ELMReply.isDataLine(s.uppercased()) }
}
