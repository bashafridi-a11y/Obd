import Foundation

/// The AI step of learn mode: Claude reads the captured replies (and any reference values) and
/// proposes signals as structured JSON. The app then checks every proposal against the
/// captures itself (`BrainValidator`); the AI's word alone never adds a gauge.
public enum BrainAI {
    public struct Proposal: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        public var unit: String
        public var formula: String
        public var min: Double
        public var max: Double
        /// Reference key from the captures this signal should match, or "".
        public var referenceKey: String
        public var confidence: String
        public var reasoning: String
    }

    public struct Answer: Codable, Sendable, Equatable {
        public var signals: [Proposal]
        public var notes: String
    }

    public static let system = """
    You are the data-analysis part of an iPhone OBD diagnostics app. In learn mode the app sends one \
    read-only diagnostic request to a car again and again and captures the reply bytes. Sometimes the \
    owner also types in what the dashboard showed at that moment (a reference value). Your job is to \
    work out which bytes hold which quantities and give a decoding formula for each.

    Rules:
    - Only propose a signal the captured bytes support: a byte range that changes the way the \
    quantity would, or matches the reference values. If nothing fits, return an empty list and say \
    why in notes. Do not invent signals from general knowledge alone.
    - Use community hints as hypotheses to test against the bytes, not as facts.
    - Formulas use the app's grammar (below). Byte A is the first data byte after the positive \
    response SID and the echoed request bytes.
    - When a reference key fits, set referenceKey to it, so the app can check the formula; else "".
    - min and max are the physically plausible range of the quantity.
    - confidence: "high" only when the reference values match; "medium" when the bytes behave as \
    expected but there is no reference; otherwise "low".
    - Keep reasoning to one or two sentences.
    - id: lower_snake_case, unique, prefixed with the vehicle or ECU (e.g. "leaf_soc").

    Formula grammar:
    A..Z = data bytes 0..25, [n] = byte n. u8(n) u16(n) s16(n) u16le(n) s16le(n) u24(n) u32(n) s32(n) \
    read big-endian (le = little-endian) values starting at byte index n. s8(x) sign-extends a byte \
    value, bit(x,n), bits(x,lo,count). Operators + - * / % & | << >> and parentheses. \
    Examples: (A*256+B)/4, u16(4)/100-40, s8(C), bit(D,3).
    """

    public static let schema: JSONValue = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "required": .array(["signals", "notes"].map(JSONValue.string)),
        "properties": .object([
            "notes": .object(["type": .string("string")]),
            "signals": .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array(["id", "name", "unit", "formula", "min", "max", "referenceKey",
                                        "confidence", "reasoning"].map(JSONValue.string)),
                    "properties": .object([
                        "id": .object(["type": .string("string")]),
                        "name": .object(["type": .string("string")]),
                        "unit": .object(["type": .string("string")]),
                        "formula": .object(["type": .string("string")]),
                        "min": .object(["type": .string("number")]),
                        "max": .object(["type": .string("number")]),
                        "referenceKey": .object(["type": .string("string")]),
                        "confidence": .object(["type": .string("string"),
                                               "enum": .array(["low", "medium", "high"].map(JSONValue.string))]),
                        "reasoning": .object(["type": .string("string")]),
                    ]),
                ]),
            ]),
        ]),
    ])

    /// The user turn: request, vehicle, hints, local fitter results and the captures.
    public static func prompt(vehicle: String, request: VehicleBrain.LearnedRequest,
                              captures: [VehicleBrain.Capture], hints: [BrainCandidate.Hint],
                              fitterResults: [String: [SignalFitter.Candidate]]) -> String {
        var out: [String] = []
        out.append("Vehicle: \(vehicle)")
        out.append("Request: \(request.command)" + (request.header.map { " to ECU header \($0)" } ?? "")
                   + (request.receiveFilter.map { ", replies from \($0)" } ?? ""))
        if !hints.isEmpty {
            out.append("Community hints for this request (unverified):")
            for h in hints {
                out.append("- \(h.id): \(h.name) = \(h.formula)\(h.unit.map { " \($0)" } ?? "")")
            }
        }
        for (key, cands) in fitterResults.sorted(by: { $0.key < $1.key }) where !cands.isEmpty {
            out.append("The app's own least-squares search for reference \"\(key)\" found: "
                       + cands.map { "\($0.formula) (max error \(String(format: "%.2f", $0.maxError)))" }.joined(separator: "; "))
        }
        let keys = Array(Set(captures.flatMap { $0.references.keys })).sorted()
        out.append("Reference keys: " + (keys.isEmpty ? "none" : keys.joined(separator: ", ")))
        out.append("Captures (oldest first; data bytes in hex; references after |):")
        let shown = captures.suffix(60)
        let t0 = shown.first?.date ?? Date()
        for c in shown {
            var line = String(format: "t+%.0fs ", c.date.timeIntervalSince(t0)) + Hex.string(c.data)
            if !c.references.isEmpty {
                line += " | " + c.references.sorted { $0.key < $1.key }.map { "\($0.key)=\(SignalFitter.formatNumber($0.value))" }
                    .joined(separator: ", ")
            }
            out.append(line)
        }
        out.append("Propose the signals these bytes hold.")
        return out.joined(separator: "\n")
    }

    public static func requestBody(prompt: String) -> JSONValue {
        .object([
            "model": .string(ClaudeAPI.model),
            "max_tokens": .number(Double(ClaudeAPI.maxTokens)),
            "system": .array([.object(["type": .string("text"), "text": .string(system)])]),
            "messages": .array([.object([
                "role": .string("user"),
                "content": .array([.object(["type": .string("text"), "text": .string(prompt)])]),
            ])]),
            "thinking": .object(["type": .string("adaptive")]),
            "output_config": .object([
                "effort": .string("high"),
                "format": .object(["type": .string("json_schema"), "schema": schema]),
            ]),
            "fallbacks": .string("default"),
        ])
    }

    public static func parse(_ reply: ClaudeReply) throws -> Answer {
        if reply.stopReason == "max_tokens" { throw ClaudeError.badResponse("the answer was cut off") }
        guard let data = reply.text.data(using: .utf8),
              let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw ClaudeError.badResponse(String(reply.text.prefix(200)))
        }
        return answer
    }

    /// Each proposal with the app's own verdict.
    public static func validate(_ answer: Answer, captures: [VehicleBrain.Capture])
        -> [(proposal: Proposal, report: BrainValidator.Report)] {
        answer.signals.map { p in
            (p, BrainValidator.check(formula: p.formula, captures: captures,
                                     referenceKey: p.referenceKey.isEmpty ? nil : p.referenceKey,
                                     min: p.min, max: p.max))
        }
    }
}

extension BrainAI.Proposal {
    public func signal(verified: Bool) -> VehicleProfile.Signal {
        VehicleProfile.Signal(id: id, name: name, unit: unit.isEmpty ? nil : unit, formula: formula,
                              min: min, max: max, decimals: nil, verified: verified,
                              note: "Proposed by the AI and checked by the app: \(reasoning)")
    }
}
