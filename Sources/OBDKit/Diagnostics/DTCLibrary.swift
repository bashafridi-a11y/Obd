import Foundation

/// DTC descriptions loaded from JSON (`Resources/Profiles/dtc/*.json`), so manufacturer
/// tables (Toyota, an EV make) can be added as files like vehicle profiles.
/// Format: `{ "source": "...", "codes": { "P0420": "Catalyst efficiency below threshold (Bank 1)" } }`
public struct DTCLibrary: Sendable {
    private var tables: [(source: String, codes: [String: String])] = []

    public init() {}

    public static func bundled() -> DTCLibrary {
        var lib = DTCLibrary()
        guard let dir = Bundle.module.url(forResource: "Profiles", withExtension: nil)?.appendingPathComponent("dtc"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return lib }
        for f in files where f.pathExtension == "json" {
            if let data = try? Data(contentsOf: f) { try? lib.add(json: data) }
        }
        return lib
    }

    public mutating func add(json: Data) throws {
        struct File: Decodable { let source: String; let codes: [String: String] }
        let f = try JSONDecoder().decode(File.self, from: json)
        // Later (manufacturer) tables take precedence over the generic one.
        tables.insert((f.source, f.codes), at: 0)
    }

    /// Looks up "P0301" or a UDS code with failure type ("P0A80-1C" falls back to "P0A80").
    public func describe(_ code: String) -> (text: String, source: String)? {
        let base = String(code.prefix(5)).uppercased()
        for t in tables {
            if let d = t.codes[code.uppercased()] ?? t.codes[base] { return (d, t.source) }
        }
        if base.count == 5, base.dropFirst().first == "1" || base.dropFirst().first == "3" {
            return ("Manufacturer-specific code", "SAE J2012 range")
        }
        return nil
    }
}
