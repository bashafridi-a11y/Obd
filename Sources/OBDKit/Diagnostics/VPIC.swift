import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Optional online VIN lookup with NHTSA's vPIC service (public-domain US government data).
/// Only used when the user taps "Look up online": the VIN is sent to vpic.nhtsa.dot.gov.
/// Coverage is best for cars sold in North America; other markets may return little.
public enum VPIC {
    public struct Result: Sendable, Equatable {
        /// (label, value) pairs worth showing, in display order, empty values removed.
        public var fields: [(String, String)]
        public var errorText: String?

        public static func == (a: Result, b: Result) -> Bool {
            a.errorText == b.errorText && a.fields.map { $0.0 + "=" + $0.1 } == b.fields.map { $0.0 + "=" + $0.1 }
        }

        public func value(_ label: String) -> String? { fields.first { $0.0 == label }?.1 }
    }

    static let shown: [(key: String, label: String)] = [
        ("Make", "Make"), ("Model", "Model"), ("ModelYear", "Model year"), ("Trim", "Trim"),
        ("Series", "Series"), ("Manufacturer", "Manufacturer"), ("VehicleType", "Vehicle type"),
        ("BodyClass", "Body"), ("DriveType", "Drive"), ("EngineModel", "Engine"),
        ("DisplacementL", "Displacement (L)"), ("EngineCylinders", "Cylinders"),
        ("FuelTypePrimary", "Fuel"), ("ElectrificationLevel", "Electrification"),
        ("TransmissionStyle", "Transmission"), ("PlantCountry", "Built in"), ("PlantCity", "Plant"),
    ]

    public static func url(vin: String) -> URL? {
        let v = vin.uppercased().filter { $0.isLetter || $0.isNumber }
        guard v.count >= 11, v.count <= 17 else { return nil }
        return URL(string: "https://vpic.nhtsa.dot.gov/api/vehicles/DecodeVinValues/\(v)?format=json")
    }

    /// Parses a `DecodeVinValues` reply (`{"Results":[{"Make":"HONDA", ...}]}`).
    public static func parse(_ data: Data) throws -> Result {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (obj["Results"] as? [[String: Any]])?.first
        else { throw CocoaError(.coderReadCorrupt) }
        func text(_ k: String) -> String? {
            guard let s = first[k] as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty || t == "Not Applicable" ? nil : t
        }
        var fields: [(String, String)] = []
        for (k, label) in shown {
            if let v = text(k) { fields.append((label, v)) }
        }
        // ErrorCode "0" = decoded cleanly; anything else carries an explanation worth showing.
        let code = text("ErrorCode") ?? "0"
        let err = code.split(separator: ",").allSatisfy { $0.trimmingCharacters(in: .whitespaces) == "0" }
            ? nil : text("ErrorText")
        return Result(fields: fields, errorText: err)
    }

    public static func lookup(vin: String, session: URLSession = .shared) async throws -> Result {
        guard let url = url(vin: vin) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return try parse(data)
    }
}
