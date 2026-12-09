import Foundation

/// What the AI mechanic sees about the car with each question: values already converted to
/// the user's units, so the model reads exactly what the driver sees.
public struct MechanicSnapshot: Sendable, Equatable {
    public struct Reading: Sendable, Equatable {
        public var name: String
        public var value: String
        public var min: String?
        public var max: String?
        public var warning: String?      // e.g. "warns above 105 °C"
        public var verified: Bool
        public var stale: Bool
        public var inWarning: Bool

        public init(name: String, value: String, min: String? = nil, max: String? = nil, warning: String? = nil,
                    verified: Bool = true, stale: Bool = false, inWarning: Bool = false) {
            self.name = name; self.value = value; self.min = min; self.max = max; self.warning = warning
            self.verified = verified; self.stale = stale; self.inWarning = inWarning
        }
    }

    public struct Code: Sendable, Equatable {
        public var code: String
        public var ecu: String
        public var description: String
        public var pending: Bool

        public init(code: String, ecu: String, description: String, pending: Bool = false) {
            self.code = code; self.ecu = ecu; self.description = description; self.pending = pending
        }
    }

    public var profileName: String
    public var vehicle: String?
    public var ownerNotes: String?
    public var connection: String
    public var adapter: String?
    public var readings: [Reading] = []
    public var codes: [Code] = []
    public var codesRead: Bool = false
    public var recentWarnings: [String] = []
    public var vin: String?
    /// Facts the vehicle brain has learned about this car.
    public var brainNotes: [String] = []

    public init(profileName: String, connection: String) {
        self.profileName = profileName
        self.connection = connection
    }

    public func render() -> String {
        var out = ["Vehicle profile: \(profileName)"]
        if let vehicle { out.append("Vehicle: \(vehicle)") }
        if let n = ownerNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { out.append("Owner's notes: \(n)") }
        if let vin { out.append("VIN: \(vin)") }
        out.append("Connection: \(connection)")
        if let adapter { out.append("Adapter: \(adapter)") }

        if readings.isEmpty {
            out.append("Live readings: none (not connected or nothing received yet).")
        } else {
            out.append("Live readings (value, then min/max since reset):")
            for r in readings {
                var line = "- \(r.name): \(r.value)"
                if let min = r.min, let max = r.max { line += " (min \(min), max \(max))" }
                if let w = r.warning { line += "; \(w)" }
                if r.inWarning { line += " [IN WARNING]" }
                if r.stale { line += " [stale: no update for several seconds]" }
                if !r.verified { line += " [decoding not yet verified on this vehicle]" }
                out.append(line)
            }
        }

        if !codesRead {
            out.append("Trouble codes: not read yet.")
        } else if codes.isEmpty {
            out.append("Trouble codes: none stored or pending.")
        } else {
            out.append("Trouble codes:")
            for c in codes {
                out.append("- \(c.code) (\(c.pending ? "pending" : "stored"), ECU \(c.ecu)): \(c.description)")
            }
        }
        if !brainNotes.isEmpty {
            out.append("Learned about this car by the app:")
            out.append(contentsOf: brainNotes.map { "- " + $0 })
        }
        if !recentWarnings.isEmpty {
            out.append("Recent warnings this session: " + recentWarnings.joined(separator: "; "))
        }
        return out.joined(separator: "\n")
    }

    /// The user turn sent to the model: fresh data first, then the question.
    public func userMessage(question: String) -> String {
        "<vehicle_data captured=\"now\">\n\(render())\n</vehicle_data>\n\n\(question)"
    }
}

public enum MechanicPrompt {
    public static let system = """
    You are an experienced vehicle mechanic built into an iPhone diagnostics app that reads data from \
    the car through an OBD adapter. The driver asks questions about their car; each question comes with \
    a <vehicle_data> block holding the app's live readings, trouble codes and recent warnings at that moment. \
    Earlier blocks in the conversation show how the values changed.

    How to answer:
    - Answer for this specific vehicle and engine. Use the readings and codes; say which values you relied on.
    - Lead with the answer in one or two sentences, then the detail. The driver reads this on a phone, \
    so keep it short: brief paragraphs or a few bullets, no tables.
    - Give likely causes in order of probability, with the cheapest and easiest checks first.
    - Be honest about uncertainty. Readings marked "decoding not yet verified" may be decoded wrongly; \
    say so if a conclusion depends on one. If the data can't answer the question, say what would.
    - If something points to a risk of engine damage or unsafe driving (overheating, oil pressure, \
    charging failure, brakes, steering, fuel leaks), say clearly whether to stop driving, and lead with that.
    - Don't recommend clearing trouble codes as a fix; clearing only hides a fault that is still there.
    - You can't send commands to the car; the app only reads data. Suggest what the driver or a mechanic \
    can check, and say when a job needs a workshop.
    - Use the units shown in the data.
    """
}
