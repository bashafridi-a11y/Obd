import Foundation

/// What the app has learned about one particular car: which generic PIDs it answers,
/// manufacturer signals found in learn mode, and evidence for each.
///
/// The brain never invents data. Generic signals are polled only when the car says it
/// supports them; learned signals are kept only once the app has checked them against
/// captured replies (AI suggestions included).
public struct VehicleBrain: Codable, Sendable, Equatable {
    public var schemaVersion: Int = 1
    /// VIN when known, otherwise "profile:<id>".
    public var key: String
    public var vin: String?
    public var profileID: String
    public var vehicleDescription: String?
    /// Mode 01 PIDs the engine computer advertised (from the 01 00/20/40... bitmaps).
    public var supportedPIDs: [UInt8]?
    public var discoveredAt: Date?
    /// Manufacturer requests and the signals learned from them.
    public var learned: [LearnedRequest] = []
    /// Raw replies captured in learn mode, kept as evidence.
    public var captures: [Capture] = []
    /// Short facts for the AI mechanic ("ECU 7E2 answers 21 98").
    public var notes: [String] = []

    public init(key: String, vin: String? = nil, profileID: String, vehicleDescription: String? = nil) {
        self.key = key; self.vin = vin; self.profileID = profileID; self.vehicleDescription = vehicleDescription
    }

    public static func key(vin: String?, profileID: String) -> String {
        if let v = vin?.trimmingCharacters(in: .whitespaces), v.count == 17 { return "vin:" + v.uppercased() }
        return "profile:" + profileID
    }

    /// One learned request: where to send it and what it holds.
    public struct LearnedRequest: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        /// ECU request header ("7E2"); nil sends with the session's current header.
        public var header: String?
        public var receiveFilter: String?
        public var flowControlHeader: String?
        public var command: String
        public var pollMs: Int
        public var signals: [VehicleProfile.Signal]

        public init(id: String, name: String, header: String?, receiveFilter: String?,
                    flowControlHeader: String? = nil, command: String, pollMs: Int = 2000,
                    signals: [VehicleProfile.Signal] = []) {
            self.id = id; self.name = name; self.header = header; self.receiveFilter = receiveFilter
            self.flowControlHeader = flowControlHeader; self.command = command; self.pollMs = pollMs
            self.signals = signals
        }

        public var ecuID: String? { header.map { "brain_" + $0.replacingOccurrences(of: " ", with: "") } }

        public var ecu: VehicleProfile.ECU? {
            guard let header, let id = ecuID else { return nil }
            let fc = flowControlHeader.map { VehicleProfile.ECU.FlowControl(header: $0, data: "30 00 00", mode: 1) }
            return VehicleProfile.ECU(id: id, name: "Learned \(header)", header: header,
                                      receiveFilter: receiveFilter, flowControl: fc, session: nil)
        }

        public var profileRequest: VehicleProfile.Request {
            VehicleProfile.Request(id: id, name: name, ecu: ecuID, command: command, echoBytes: nil,
                                   pollMs: signals.isEmpty ? 0 : pollMs, timeoutMs: nil, minLength: nil,
                                   signals: signals)
        }
    }

    /// One reply, optionally paired with what the dash or a gauge showed at that moment.
    public struct Capture: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID = UUID()
        public var requestID: String
        public var date: Date
        /// Data bytes after the positive SID and echo (formula byte A = data[0]).
        public var data: [UInt8]
        /// Quantity the user read off a reference, e.g. "battery_soc" → 62.
        public var references: [String: Double] = [:]

        /// "dash_soc = 62, temp = 20" for display.
        public var referenceText: String {
            references.sorted { $0.key < $1.key }
                .map { "\($0.key) = \(SignalFitter.formatNumber($0.value))" }
                .joined(separator: ", ")
        }

        public init(requestID: String, date: Date = Date(), data: [UInt8], references: [String: Double] = [:]) {
            self.requestID = requestID; self.date = date; self.data = data; self.references = references
        }
    }

    public func captures(for requestID: String) -> [Capture] { captures.filter { $0.requestID == requestID } }

    public var learnedSignalCount: Int { learned.reduce(0) { $0 + $1.signals.count } }

    /// Adds or replaces a learned signal; keeps the request list in step.
    public mutating func add(_ signal: VehicleProfile.Signal, to request: LearnedRequest) {
        if let i = learned.firstIndex(where: { $0.id == request.id }) {
            learned[i].signals.removeAll { $0.id == signal.id }
            learned[i].signals.append(signal)
        } else {
            var r = request
            r.signals = [signal]
            learned.append(r)
        }
    }

    public mutating func removeSignal(id: String) {
        for i in learned.indices { learned[i].signals.removeAll { $0.id == id } }
        learned.removeAll { $0.signals.isEmpty }
    }

    public mutating func addNote(_ note: String) {
        guard !notes.contains(note) else { return }
        notes.append(note)
        if notes.count > 40 { notes.removeFirst(notes.count - 40) }
    }

    /// Facts for the AI mechanic.
    public var summary: [String] {
        var out: [String] = []
        if let s = supportedPIDs {
            out.append("Engine computer supports \(s.count) standard PIDs: "
                       + s.map { String(format: "%02X", $0) }.joined(separator: " "))
        }
        for r in learned {
            let names = r.signals.map { "\($0.name)\($0.verified == true ? "" : " (unverified)")" }
            out.append("Learned \(r.header.map { "ECU \($0) " } ?? "")\(r.command): " + names.joined(separator: ", "))
        }
        return out + notes
    }

    // MARK: Applying to a profile

    /// The profile as this car should be polled:
    /// - generic Mode 01 requests the car does not advertise are removed (with derived signals
    ///   that need them), so the gauge list shows only what this car has,
    /// - learned manufacturer requests and their ECUs are added.
    public func applied(to profile: VehicleProfile) -> VehicleProfile {
        var p = profile
        if let supported = supportedPIDs.map(Set.init) {
            var removed = Set<String>()
            p.requests.removeAll { r in
                let b = r.commandBytes
                guard b.count == 2, b[0] == 0x01, b[1] % 0x20 != 0, !supported.contains(b[1]) else { return false }
                removed.formUnion((r.signals ?? []).map(\.id))
                return true
            }
            p.derived = p.derived?.filter { d in
                ((try? Formula(d.formula))?.referencedSignals ?? []).isDisjoint(with: removed)
            }
        }
        var requestIDs = Set(p.requests.map(\.id))
        var signalIDs = Set(p.requests.flatMap { $0.signals ?? [] }.map(\.id) + (p.derived ?? []).map(\.id))
        for l in learned where !l.signals.isEmpty {
            guard Hex.bytes(l.command) != nil, BrainSafety.isReadOnly(Hex.bytes(l.command) ?? []) else { continue }
            var r = l.profileRequest
            guard requestIDs.insert(r.id).inserted else { continue }
            r.signals = r.signals?.filter { signalIDs.insert($0.id).inserted }
            if let ecu = l.ecu, p.ecu(id: ecu.id) == nil { p.ecus = (p.ecus ?? []) + [ecu] }
            p.requests.append(r)
        }
        return p
    }
}

/// Learn mode only ever sends requests that read data.
public enum BrainSafety {
    /// 01 current data, 02 freeze frame, 09 vehicle info, 21 KWP read by local id,
    /// 22 read by identifier, 1A KWP read ECU identification.
    public static let readOnlyServices: Set<UInt8> = [0x01, 0x02, 0x09, 0x21, 0x22, 0x1A]

    public static func isReadOnly(_ bytes: [UInt8]) -> Bool {
        guard let sid = bytes.first, readOnlyServices.contains(sid), (2...4).contains(bytes.count) else { return false }
        return true
    }
}

// MARK: - Store

/// One JSON file per car in Application Support/VehicleBrain.
public struct BrainStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public static var `default`: BrainStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return BrainStore(directory: base.appendingPathComponent("VehicleBrain", isDirectory: true))
    }

    func url(for key: String) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return directory.appendingPathComponent(String(safe) + ".json")
    }

    public func load(key: String) -> VehicleBrain? {
        guard let data = try? Data(contentsOf: url(for: key)) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(VehicleBrain.self, from: data)
    }

    public func save(_ brain: VehicleBrain) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(brain).write(to: url(for: brain.key), options: .atomic)
    }

    public func delete(key: String) {
        try? FileManager.default.removeItem(at: url(for: key))
    }
}
