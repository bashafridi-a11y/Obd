#if os(iOS)
import SwiftUI
import OBDKit

// MARK: - Community PID library

/// Vehicle brain → Community library: manufacturer requests for ~550 vehicles (OBDb,
/// ev-obd-pids, MG-EV-OBD-PID). Each opens in learn mode; nothing is trusted until this car's
/// replies pass the checks.
struct CommunityLibraryView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""

    private var vehicles: [CommunityLibrary.Vehicle] {
        let all = CommunityLibrary.ranked(make: model.brainMake)
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { $0.title.lowercased().contains(q) }
    }

    private var matches: [CommunityLibrary.Vehicle] {
        search.isEmpty ? CommunityLibrary.matching(make: model.brainMake) : []
    }

    var body: some View {
        List {
            let top = matches
            if !top.isEmpty {
                Section("Same make as this car") {
                    ForEach(top) { vehicleLink($0) }
                }
            }
            Section {
                ForEach(rest(excluding: top)) { vehicleLink($0) }
            } header: {
                Text(top.isEmpty ? "Vehicles" : "Other vehicles")
            } footer: {
                Text(CommunityAttribution.text)
            }
        }
        .searchable(text: $search, prompt: "Make or model")
        .navigationTitle("Community library")
    }

    private func rest(excluding top: [CommunityLibrary.Vehicle]) -> [CommunityLibrary.Vehicle] {
        let ids = Set(top.map(\.id))
        return vehicles.filter { !ids.contains($0.id) }
    }

    private func vehicleLink(_ v: CommunityLibrary.Vehicle) -> some View {
        NavigationLink {
            CommunityVehicleView(model: model, vehicle: v)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(v.title)
                Text("\(v.signals) signals · \(CommunityAttribution.shortSource(v.source))")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

enum CommunityAttribution {
    static let text = "Community data: OBDb contributors (CC BY-SA 4.0), A Better Routeplanner's ev-obd-pids "
        + "MG-EV-OBD-PID (Apache-2.0) and WiCAN (GPL-3.0, personal use). Formulas are from other owners' cars: learn mode reads them from "
        + "yours and keeps only what checks out."

    static func shortSource(_ s: String) -> String {
        if s.hasPrefix("OBDb") { return "OBDb" }
        if s.contains("ev-obd-pids") { return "ABRP ev-obd-pids" }
        if s.contains("MG-EV") { return "MG-EV-OBD-PID" }
        if s.contains("wican") { return "WiCAN (GPL)" }
        return s
    }
}

private struct CommunityVehicleView: View {
    @ObservedObject var model: AppModel
    let vehicle: CommunityLibrary.Vehicle
    @State private var candidates: [BrainCandidate] = []
    @State private var error: String?
    @State private var search = ""

    private var filtered: [BrainCandidate] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return candidates }
        return candidates.filter { c in
            c.command.lowercased().contains(q) || c.hints.contains { $0.name.lowercased().contains(q) }
        }
    }

    private var groups: [(String, [BrainCandidate])] {
        let g = Dictionary(grouping: filtered) { $0.group ?? "Other" }
        return g.keys.sorted().map { ($0, g[$0] ?? []) }
    }

    var body: some View {
        List {
            if let error {
                Text(error).foregroundColor(.red)
            }
            ForEach(groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1) { candidateLink($0) }
                }
            }
        }
        .searchable(text: $search, prompt: "Signal or command")
        .navigationTitle(vehicle.model)
        .task {
            guard candidates.isEmpty else { return }
            let id = vehicle.id
            do {
                candidates = try await Task.detached { try CommunityLibrary.candidates(for: id) }.value
            } catch {
                self.error = "Could not load this vehicle: \(error.localizedDescription)"
            }
        }
    }

    private func candidateLink(_ c: BrainCandidate) -> some View {
        NavigationLink {
            LearnView(model: model, request: c.learnedRequest, hints: c.hints, title: c.name, source: c.source)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name)
                Text(subtitle(c)).font(.caption.monospaced()).foregroundColor(.secondary)
            }
        }
    }

    private func subtitle(_ c: BrainCandidate) -> String {
        var parts = [(c.header ?? "") + " → " + c.command]
        if let y = c.years { parts.append(y) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Trouble codes

/// One trouble code: what it means, likely causes, symptoms and repair notes (OBDex, CC0).
struct DTCDetailView: View {
    let code: String
    let title: String
    @State private var detail: DTCDetail?
    @State private var loaded = false

    var body: some View {
        List {
            Section {
                Text(title).font(.headline)
                if let d = detail?.description { Text(d).font(.subheadline) }
            } header: {
                Text(code)
            }
            if let d = detail {
                detailSections(d)
            } else if loaded {
                Section {
                    Text("No further details for this code. Manufacturer-specific codes (the second "
                         + "character is 1 or 3) are described only by the make's own table.")
                        .foregroundColor(.secondary)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(code)
        .task {
            let c = code
            detail = await Task.detached { DTCDetailLibrary.shared.detail(for: c) }.value
            loaded = true
        }
    }

    @ViewBuilder
    private func detailSections(_ d: DTCDetail) -> some View {
        if !d.causes.isEmpty {
            Section("Likely causes") {
                ForEach(d.causes, id: \.self) { c in
                    HStack(alignment: .firstTextBaseline) {
                        Text(c.text)
                        Spacer()
                        Text(c.likelihood).font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        if !d.symptoms.isEmpty {
            Section("What you may notice") {
                ForEach(d.symptoms, id: \.self) { Text($0) }
            }
        }
        if d.repair != nil || !d.flags.isEmpty {
            Section("Repair") {
                if let r = d.repair, !r.summary.isEmpty { Text(r.summary) }
                ForEach(d.flagText, id: \.self) { Text($0).foregroundColor(.secondary) }
            }
        }
        if !d.related.isEmpty {
            Section("Related codes") {
                Text(d.related.joined(separator: ", ")).font(.body.monospaced())
            }
        }
        Section {
            EmptyView()
        } footer: {
            Text("Details: \(DTCDetailLibrary.source). Repair costs are rough European estimates.")
        }
    }
}

/// Look up any code without reading it from the car.
struct DTCLookupView: View {
    @ObservedObject var model: AppModel
    @State private var text = ""

    private var code: String? {
        let c = text.trimmingCharacters(in: .whitespaces).uppercased()
        return c.range(of: "^[PBCU][0-9A-F]{4}$", options: .regularExpression) != nil ? c : nil
    }

    var body: some View {
        List {
            Section {
                TextField("e.g. P0420", text: $text)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
            } footer: {
                Text(model.brainMake.map { "Manufacturer codes are looked up for \($0)." }
                     ?? "Connect or decode a VIN to look up manufacturer-specific codes for your make.")
            }
            if let code {
                let found = model.dtcLibrary.describe(code, make: model.brainMake)
                Section {
                    NavigationLink {
                        DTCDetailView(code: code, title: found?.text ?? "Unknown code")
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(found?.text ?? "Unknown code")
                            if let s = found?.source {
                                Text(s).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Trouble code lookup")
    }
}

// MARK: - Credits

struct CreditsView: View {
    private struct Source: Identifiable {
        let id: String
        let use: String
        let licence: String
        let url: String
    }

    private let embedded: [Source] = [
        .init(id: "OBDb", use: "Manufacturer PIDs for ~550 vehicles (community library, learn-mode hints)",
              licence: "CC BY-SA 4.0. Signal definitions © OBDb contributors; converted, otherwise unchanged",
              url: "https://github.com/OBDb"),
        .init(id: "ev-obd-pids (A Better Routeplanner)", use: "EV battery PIDs (community library)",
              licence: "Apache-2.0", url: "https://github.com/iternio/ev-obd-pids"),
        .init(id: "MG-EV-OBD-PID", use: "MG ZS EV / MG5 PIDs (community library)", licence: "Apache-2.0",
              url: "https://github.com/peternixon/MG-EV-OBD-PID"),
        .init(id: "WiCAN vehicle profiles", use: "EV and car PIDs for ~80 vehicles (community library)",
              licence: "GPL-3.0. Included for personal use; remove before distributing the app (see CREDITS.md)",
              url: "https://github.com/meatpiHQ/wican-fw"),
        .init(id: "OBDex", use: "Generic trouble-code titles, causes, symptoms and repair notes",
              licence: "CC0-1.0", url: "https://github.com/foerbsnavi/OBDex"),
        .init(id: "dtc-database", use: "Manufacturer-specific trouble codes for 32 makes", licence: "MIT",
              url: "https://github.com/Wal33D/dtc-database"),
        .init(id: "obd-trouble-codes", use: "Fallback generic trouble-code list", licence: "MIT",
              url: "https://github.com/mytrile/obd-trouble-codes"),
        .init(id: "NHTSA vPIC", use: "Online VIN lookup (only when you tap it)", licence: "US government public data",
              url: "https://vpic.nhtsa.dot.gov/api/"),
    ]

    var body: some View {
        List {
            Section {
                ForEach(embedded) { s in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.id).font(.headline)
                        Text(s.use).font(.subheadline)
                        Text(s.licence).font(.caption).foregroundColor(.secondary)
                        if let url = URL(string: s.url) {
                            Link(s.url, destination: url).font(.caption)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Data included in the app")
            } footer: {
                Text("Converted to the app's formula format; nothing else changed. OBDb-derived data stays "
                     + "under CC BY-SA 4.0.")
            }
            Section("Licence texts") {
                ForEach(CommunityLibrary.licenceTexts(), id: \.name) { l in
                    NavigationLink(l.name) {
                        ScrollView {
                            Text(l.text).font(.caption.monospaced()).padding()
                        }
                        .navigationTitle(l.name)
                    }
                }
            }
        }
        .navigationTitle("Data sources")
    }
}
#endif
