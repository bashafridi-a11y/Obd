import Foundation

/// The bundled community PID library: manufacturer requests for about 550 vehicles, made by
/// `tools/import_community.py` from
///   * OBDb (github.com/OBDb), CC BY-SA 4.0. Each conversion was checked against OBDb's
///     own recorded replies.
///   * iternio/ev-obd-pids (A Better Routeplanner), Apache-2.0
///   * peternixon/MG-EV-OBD-PID, Apache-2.0
///
/// Nothing here is trusted on a particular car. Each request becomes a learn-mode candidate:
/// it is sent read-only, and its signals are kept only after this car's replies pass the checks.
public enum CommunityLibrary {
    public struct Vehicle: Sendable, Codable, Identifiable, Hashable {
        public var id: String
        public var make: String
        public var model: String
        public var source: String
        public var requests: Int
        public var signals: Int

        public var title: String { make + " " + model }
    }

    struct File: Decodable {
        struct Request: Decodable {
            var h: String
            var r: String?
            var fc: Bool?
            var c: String
            var y: String?
            var s: [Signal]
        }

        struct Signal: Decodable {
            var i: String
            var n: String
            var u: String?
            var f: String
            var lo: Double?
            var hi: Double?
            var p: String?
        }

        var id: String
        var make: String
        var model: String
        var source: String
        var url: String?
        var requests: [Request]
    }

    static var root: URL? { Bundle.module.url(forResource: "Community", withExtension: nil) }

    private static let cache = IndexCache()

    /// Every vehicle in the library, sorted by make and model.
    public static func vehicles() -> [Vehicle] { cache.index() }

    /// Vehicles of this make (matched loosely: "Toyota Motor" ↔ Toyota, Lexus ↔ Lexus and Toyota).
    public static func matching(make: String?) -> [Vehicle] {
        let makes = DTCLibrary.tableMakes(for: make)
        guard !makes.isEmpty else { return [] }
        return vehicles().filter { v in
            let m = v.make.lowercased()
            return makes.contains { m.contains($0) || $0.contains(m) }
        }
    }

    /// Vehicles of this make first, then all the others.
    public static func ranked(make: String?) -> [Vehicle] {
        let hits = matching(make: make)
        let ids = Set(hits.map(\.id))
        return hits + vehicles().filter { !ids.contains($0.id) }
    }

    /// The learn-mode candidates for one vehicle (one per request), in file order.
    public static func candidates(for vehicleID: String) throws -> [BrainCandidate] {
        guard let url = root?.appendingPathComponent("vehicles").appendingPathComponent(vehicleID + ".json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try candidates(json: Data(contentsOf: url))
    }

    static func candidates(json: Data) throws -> [BrainCandidate] {
        let f = try JSONDecoder().decode(File.self, from: json)
        var seen: [String: Int] = [:]
        return f.requests.map { r in
            let base = f.id + "_" + r.h + "_" + r.c.replacingOccurrences(of: " ", with: "")
            seen[base, default: 0] += 1
            let id = seen[base]! > 1 ? base + "_\(seen[base]!)" : base
            let groups = Array(Set(r.s.compactMap(\.p))).sorted()
            let first = r.s.first?.n ?? r.c
            let name = r.s.count == 1 ? first : first + " +\(r.s.count - 1) more"
            return BrainCandidate(
                id: id.lowercased(), vehicle: f.make + " " + f.model, makes: [f.make.lowercased()], years: r.y,
                name: name, header: r.h, receiveFilter: r.r,
                flowControlHeader: r.fc == true ? r.h : nil, command: r.c,
                hints: r.s.map {
                    .init(id: $0.i.lowercased(), name: $0.n, unit: $0.u, formula: $0.f, min: $0.lo, max: $0.hi,
                          check: nil)
                },
                source: f.source, group: groups.isEmpty ? nil : groups.joined(separator: ", "))
        }
    }

    /// Licence texts of the bundled data (file name without extension, text), for the credits screen.
    public static func licenceTexts() -> [(name: String, text: String)] {
        guard let dir = root?.appendingPathComponent("licenses"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return [] }
        return files.filter { $0.pathExtension == "txt" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { f in (try? String(contentsOf: f, encoding: .utf8)).map { (f.deletingPathExtension().lastPathComponent, $0) } }
    }

    final class IndexCache: @unchecked Sendable {
        private let lock = NSLock()
        private var vehicles: [Vehicle]?

        func index() -> [Vehicle] {
            lock.lock(); defer { lock.unlock() }
            if let vehicles { return vehicles }
            struct Index: Decodable { let vehicles: [Vehicle] }
            let v = CommunityLibrary.root.flatMap { try? Data(contentsOf: $0.appendingPathComponent("index.json")) }
                .flatMap { try? JSONDecoder().decode(Index.self, from: $0).vehicles } ?? []
            vehicles = v
            return v
        }
    }
}
