#if os(iOS)
import SwiftUI
import UIKit
import OBDKit

/// Diagnostics → VIN decoder: type, paste or read the VIN from the car; works offline.
struct VINDecoderView: View {
    @ObservedObject var model: AppModel
    @State private var input = ""
    @State private var online: VPIC.Result?
    @State private var onlineVIN = ""
    @State private var onlineError: String?
    @State private var onlineBusy = false

    private var result: VINDecoder.Result { VINDecoder.decode(input) }

    var body: some View {
        List {
            Section {
                TextField("VIN or Japanese frame number", text: $input)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                HStack {
                    Button {
                        if let s = UIPasteboard.general.string { input = s }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button {
                        Task {
                            await model.readVehicleInfo()
                            if let vin = model.vehicleInfo?.vin { input = vin }
                        }
                    } label: {
                        Label("Read from car", systemImage: "car")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.session == nil || model.isBusy)
                }
            } footer: {
                Text("The VIN is on the windscreen, the driver's door pillar and the registration papers. "
                     + "Japanese imports may have a frame number such as HDJ101-0012345 instead.")
            }

            if !input.trimmingCharacters(in: .whitespaces).isEmpty {
                let r = result
                if !r.problems.isEmpty {
                    Section {
                        ForEach(r.problems, id: \.self) { Text($0).foregroundColor(.red) }
                    }
                }
                vehicleSection(r)
                if r.wmi != nil { structureSection(r) }
                profileSection(r)
                if r.vin.count == 17 { onlineSection(r.vin) }
            }
        }
        .navigationTitle("VIN decoder")
        .onAppear {
            if input.isEmpty, let vin = model.vehicleInfo?.vin ?? model.brain?.vin { input = vin }
        }
    }

    @ViewBuilder
    private func onlineSection(_ vin: String) -> some View {
        Section {
            if let online, onlineVIN == vin {
                if let e = online.errorText { Text(e).foregroundColor(.orange) }
                if online.fields.isEmpty { Text("NHTSA has no details for this VIN.").foregroundColor(.secondary) }
                ForEach(online.fields, id: \.0) { f in LabeledContent(f.0, value: f.1) }
            } else {
                Button {
                    Task { await lookUp(vin) }
                } label: {
                    Label(onlineBusy ? "Looking up…" : "Look up online (NHTSA)", systemImage: "globe")
                }
                .disabled(onlineBusy)
                if let onlineError { Text(onlineError).foregroundColor(.red) }
            }
        } header: {
            Text("Online lookup")
        } footer: {
            Text("Sends the VIN to the US government's vPIC service. Best for cars sold in North America.")
        }
    }

    private func lookUp(_ vin: String) async {
        onlineBusy = true
        onlineError = nil
        defer { onlineBusy = false }
        do {
            online = try await VPIC.lookup(vin: vin)
            onlineVIN = vin
        } catch {
            onlineError = "Lookup failed: \(error.localizedDescription)"
        }
    }

    private func vehicleSection(_ r: VINDecoder.Result) -> some View {
        Section("Vehicle") {
            row("Make", r.manufacturer ?? "Unknown manufacturer code")
            if let name = r.frameModelName { row("Model", name) }
            if let code = r.frameModelCode, r.frameModelName == nil { row("Model code", code) }
            if let c = r.country { row("Built in", c) }
            if let reg = r.region { row("Region", reg) }
            if let y = r.modelYear { row("Model year", yearText(y, r.alternateModelYear)) }
        }
    }

    private func structureSection(_ r: VINDecoder.Result) -> some View {
        Section {
            row("Manufacturer code (1–3)", r.wmi ?? "")
            row("Vehicle description (4–9)", r.vds ?? "")
            row("Identifier (10–17)", r.vis ?? "")
            row("Plant (11)", r.plantCode ?? "")
            row("Serial (12–17)", r.serial ?? "")
            row("Check digit (9)", checkText(r.checkDigit))
        } header: {
            Text("Structure")
        } footer: {
            Text("Model, engine and trim are coded in positions 4–9 in a way each manufacturer defines; "
                 + "the app does not guess them.")
        }
    }

    private func profileSection(_ r: VINDecoder.Result) -> some View {
        Section("Suggested vehicle profile") {
            ForEach(r.suggestedProfiles, id: \.id) { s in
                let name = model.profiles.first { $0.id == s.id }?.name ?? s.id
                let current = model.settings.profileID == s.id
                Button {
                    model.selectProfile(s.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).foregroundColor(.primary)
                            Text(s.reason).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        if current { Image(systemName: "checkmark").foregroundColor(.accentColor) }
                    }
                }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).font(.body.monospaced()).multilineTextAlignment(.trailing) }
    }

    private func yearText(_ y: Int, _ alt: Int?) -> String {
        guard let alt else { return String(y) }
        return String(y) + " (or " + String(alt) + ")"
    }

    private func checkText(_ c: VINDecoder.CheckDigit) -> String {
        switch c {
        case .valid: return "Correct"
        case .invalid(let e): return "Wrong, expected " + String(e)
        case .notApplicable: return "Not used for this market"
        }
    }
}
#endif
