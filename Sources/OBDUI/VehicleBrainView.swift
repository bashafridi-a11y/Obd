#if os(iOS)
import SwiftUI
import OBDKit

/// Diagnostics → Vehicle brain: what the app has learned about this car, and learn mode for
/// manufacturer data. Every learned signal is checked against captured replies before it is kept.
struct VehicleBrainView: View {
    @ObservedObject var model: AppModel
    @State private var confirmForget = false

    var body: some View {
        List {
            Section {
                LabeledContent("Car", value: model.brainVehicleName)
                if let vin = model.brain?.vin { LabeledContent("VIN", value: vin) }
                if let pids = model.brain?.supportedPIDs {
                    LabeledContent("Standard PIDs", value: "\(pids.count) supported")
                } else {
                    Text("Not discovered yet").foregroundColor(.secondary)
                }
                Button {
                    Task { await model.discoverVehicle() }
                } label: {
                    Label(model.brain?.supportedPIDs == nil ? "Discover this car" : "Discover again",
                          systemImage: "dot.radiowaves.left.and.right")
                }
                .disabled(model.session == nil || model.isBusy)
            } header: {
                Text("Generic data")
            } footer: {
                Text("Asks the engine computer which standard readings it supports. Gauges for "
                     + "readings this car does not have are removed, so polling is faster.")
            }

            Section {
                let learned = model.brain?.learned ?? []
                if learned.isEmpty {
                    Text("Nothing learned yet").foregroundColor(.secondary)
                }
                ForEach(learned) { r in
                    ForEach(r.signals) { s in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(s.name)
                                Spacer()
                                Text(s.verified == true ? "Verified" : "Unverified")
                                    .font(.caption)
                                    .foregroundColor(s.verified == true ? .green : .orange)
                            }
                            Text(learnedDetail(r, s))
                                .font(.caption.monospaced()).foregroundColor(.secondary)
                        }
                        .swipeActions {
                            Button(role: .destructive) { model.forgetLearned(signalID: s.id) } label: { Label("Forget", systemImage: "trash") }
                        }
                    }
                }
            } header: {
                Text("Learned signals")
            } footer: {
                Text("Learned signals appear in the gauge list (Dashboard → Edit) and in CarPlay.")
            }

            Section {
                ForEach(BrainCandidates.ranked(make: model.brainMake)) { c in
                    NavigationLink {
                        LearnView(model: model, request: c.learnedRequest, hints: c.hints, title: c.name,
                                  source: c.source)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name)
                            Text([c.vehicle, c.years].compactMap { $0 }.joined(separator: ", "))
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
                NavigationLink {
                    CommunityLibraryView(model: model)
                } label: {
                    Label("Community library (\(CommunityLibrary.vehicles().count) vehicles)", systemImage: "books.vertical")
                }
                NavigationLink {
                    CustomLearnRequestView(model: model)
                } label: {
                    Label("Custom request", systemImage: "square.and.pencil")
                }
            } header: {
                Text("Learn manufacturer data")
            } footer: {
                Text("Learn mode only sends read requests. Capture replies while noting what the dash shows; "
                     + "the app finds the matching bytes and the AI suggests what the rest means. "
                     + "Community data © OBDb contributors (CC BY-SA 4.0), ev-obd-pids and MG-EV-OBD-PID (Apache-2.0).")
            }

            if model.brain != nil {
                Section {
                    Button("Forget everything learned about this car", role: .destructive) { confirmForget = true }
                }
            }
        }
        .navigationTitle("Vehicle brain")
        .confirmationDialog("Forget this car's brain?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { model.forgetBrain() }
        } message: {
            Text("Supported PIDs, captures and learned signals are deleted.")
        }
    }
}

/// Enter any read-only request by hand.
private struct CustomLearnRequestView: View {
    @ObservedObject var model: AppModel
    @State private var header = ""
    @State private var receive = ""
    @State private var command = "21 01"

    private var request: VehicleBrain.LearnedRequest? {
        guard let bytes = Hex.bytes(command), BrainSafety.isReadOnly(bytes) else { return nil }
        let h = header.trimmingCharacters(in: .whitespaces).uppercased()
        let rx = receive.trimmingCharacters(in: .whitespaces).uppercased()
        let id = "brain_custom_" + (h.isEmpty ? "" : h + "_") + Hex.string(bytes, separator: "")
        let name = h.isEmpty ? Hex.string(bytes) : h + " " + Hex.string(bytes)
        return VehicleBrain.LearnedRequest(id: id, name: name,
                                           header: h.isEmpty ? nil : h, receiveFilter: rx.isEmpty ? nil : rx,
                                           flowControlHeader: h.isEmpty || rx.isEmpty ? nil : h, command: Hex.string(bytes))
    }

    var body: some View {
        Form {
            Section {
                TextField("Header, e.g. 7E2 (blank: current)", text: $header)
                TextField("Reply from, e.g. 7EA (CAN only)", text: $receive)
                TextField("Request, e.g. 21 01 or 22 12 48", text: $command)
            } footer: {
                Text("Allowed services: 01, 02, 09, 21, 22, 1A (reads only).")
            }
            if let r = request {
                NavigationLink("Continue") {
                    LearnView(model: model, request: r, hints: [], title: r.name, source: "a custom request")
                }
            } else {
                Text("Enter a read request (service 01, 02, 09, 21, 22 or 1A).").foregroundColor(.secondary)
            }
        }
        .textInputAutocapitalization(.characters)
        .autocorrectionDisabled()
        .navigationTitle("Custom request")
    }
}

/// One request in learn mode: capture, compare, fit, ask the AI, accept.
struct LearnView: View {
    @ObservedObject var model: AppModel
    let request: VehicleBrain.LearnedRequest
    let hints: [BrainCandidate.Hint]
    let title: String
    let source: String

    @State private var refKey = ""
    @State private var refValue = ""
    @State private var capturing = false
    @State private var aiWorking = false
    @State private var aiNotes: String?
    @State private var aiResults: [AIResult] = []
    @State private var aiError: String?
    @State private var fitName = ""
    @State private var fitUnit = ""

    private var captures: [VehicleBrain.Capture] { model.brain?.captures(for: request.id) ?? [] }
    private var referenceKeys: [String] { Array(Set(captures.flatMap { $0.references.keys })).sorted() }

    var body: some View {
        List {
            captureSection
            if !captures.isEmpty { capturesSection }
            if !hints.isEmpty { hintsSection }
            ForEach(referenceKeys, id: \.self) { key in fitSection(key) }
            aiSection
        }
        .navigationTitle(title)
        .onAppear { if refKey.isEmpty { refKey = hints.first?.id ?? "value" } }
    }

    // MARK: Capture

    private var captureSection: some View {
        Section {
            HStack {
                TextField("Quantity", text: $refKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Dash shows", text: $refValue).keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
            }
            Button {
                Task { await capture(times: 1) }
            } label: {
                Label(refValue.isEmpty ? "Capture reply" : "Capture with \(refKey) = \(refValue)", systemImage: "record.circle")
            }
            .disabled(model.session == nil || capturing)
            Button {
                Task { await capture(times: 10) }
            } label: {
                Label("Capture 10 replies (while driving or charging)", systemImage: "repeat")
            }
            .disabled(model.session == nil || capturing)
        } header: {
            Text("Capture")
        } footer: {
            Text(captureFooter)
        }
    }

    private func capture(times: Int) async {
        capturing = true
        defer { capturing = false }
        var refs: [String: Double] = [:]
        let key = refKey.trimmingCharacters(in: .whitespaces)
        if let v = Double(refValue.replacingOccurrences(of: ",", with: ".")), !key.isEmpty, times == 1 { refs[key] = v }
        for i in 0..<times {
            guard await model.captureLearn(request, references: refs) != nil else { break }
            if i < times - 1 { try? await Task.sleep(for: .seconds(1)) }
        }
        if !refs.isEmpty { refValue = "" }
    }

    private var capturesSection: some View {
        Section {
            ForEach(Array(captures.suffix(8).reversed())) { c in
                VStack(alignment: .leading, spacing: 2) {
                    Text(Hex.string(c.data)).font(.caption.monospaced()).lineLimit(3)
                    if !c.references.isEmpty {
                        Text(c.referenceText).font(.caption).foregroundColor(.blue)
                    }
                }
            }
            Button("Delete these captures", role: .destructive) { model.clearCaptures(for: request.id) }
        } header: {
            Text("Captures (\(captures.count))")
        }
    }

    // MARK: Community hints

    /// Hints whose formula decodes every capture inside its range without contradicting a reference.
    private var plausibleHints: [(BrainCandidate.Hint, Bool)] {
        guard !captures.isEmpty else { return [] }
        return hints.compactMap { h in
            let r = BrainValidator.check(formula: h.formula, captures: captures,
                                         referenceKey: referenceKeys.contains(h.id) ? h.id : nil,
                                         min: h.min, max: h.max)
            return r.plausible ? (h, r.verified) : nil
        }
    }

    @ViewBuilder
    private var acceptAllButton: some View {
        let ok = hints.count > 1 ? plausibleHints : []
        if ok.count > 1 {
            Button {
                model.acceptLearned(ok.map { BrainCandidate.Hint.signal($0.0, verified: $0.1, source: source) },
                                    request: request)
            } label: {
                Label("Add all \(ok.count) plausible signals to the gauge list", systemImage: "plus.rectangle.on.rectangle")
            }
        }
    }

    private var hintsSection: some View {
        Section {
            acceptAllButton
            ForEach(hints, id: \.self) { h in
                let report = BrainValidator.check(formula: h.formula, captures: captures,
                                                  referenceKey: referenceKeys.contains(h.id) ? h.id : nil,
                                                  min: h.min, max: h.max)
                VStack(alignment: .leading, spacing: 4) {
                    Text(h.name).font(.headline)
                    Text(withUnit(h.formula, h.unit)).font(.caption.monospaced())
                    if let check = h.check { Text("Check: \(check)").font(.caption).foregroundColor(.secondary) }
                    if !captures.isEmpty {
                        if let last = report.decoded.last {
                            Text(latestText(last, unit: h.unit)).font(.caption)
                        }
                        Text(report.summary).font(.caption).foregroundColor(report.verified ? .green : .secondary)
                    }
                    acceptButtons(report: report) { verified in
                        BrainCandidate.Hint.signal(h, verified: verified, source: source)
                    }
                }
            }
        } header: {
            Text("Community hints")
        } footer: {
            Text("To verify a hint, capture with its name (e.g. \(hints.first?.id ?? "")) as the quantity.")
        }
    }

    // MARK: Local fit

    private func fitSection(_ key: String) -> some View {
        let samples = captures.compactMap { c in c.references[key].map { (data: c.data, reference: $0) } }
        let outcome = SignalFitter.fit(samples)
        let hint = hints.first { $0.id == key }
        return Section {
            switch outcome {
            case .needMoreData(let why):
                Text(why).foregroundColor(.secondary)
            case .found(let cands) where cands.isEmpty:
                Text("No byte position matches these readings. Check the values, or capture more.")
                    .foregroundColor(.secondary)
            case .found(let cands):
                if hint == nil {
                    TextField("Name for \(key)", text: $fitName)
                    TextField("Unit", text: $fitUnit)
                }
                ForEach(cands) { c in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(c.formula).font(.body.monospaced())
                        Text(String(format: "Largest difference %.2f over %d readings", c.maxError, samples.count))
                            .font(.caption).foregroundColor(.secondary)
                        let report = BrainValidator.check(formula: c.formula, captures: captures, referenceKey: key,
                                                          min: nil, max: nil)
                        acceptButtons(report: report) { verified in
                            fitSignal(c.formula, key: key, hint: hint, readings: samples.count, verified: verified)
                        }
                    }
                }
                if cands.count > 1 {
                    Text("Several positions fit. Capture at more different values to tell them apart.")
                        .font(.caption).foregroundColor(.orange)
                }
            }
        } header: {
            Text("Byte search: \(key)")
        }
    }

    private var captureFooter: String {
        let target = request.header.map { " to ECU " + $0 } ?? ""
        return "Request " + request.command + target + ". For each reading, type the value the dash "
            + "(or a trusted gauge) shows at that moment. Three or more readings at different values "
            + "let the app find the bytes on its own."
    }

    private func fitSignal(_ formula: String, key: String, hint: BrainCandidate.Hint?, readings: Int,
                           verified: Bool) -> VehicleProfile.Signal {
        let name = fitName.isEmpty ? key : fitName
        let unit = fitUnit.isEmpty ? nil : fitUnit
        return VehicleProfile.Signal(id: hint?.id ?? Self.slug(name), name: hint?.name ?? name,
                                     unit: hint?.unit ?? unit, formula: formula, min: hint?.min, max: hint?.max,
                                     verified: verified,
                                     note: "Found by the app's byte search against \(readings) dash readings")
    }

    static func slug(_ s: String) -> String {
        let base = s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return "learned_" + String(base)
    }

    // MARK: AI

    private var aiSection: some View {
        Section {
            Button {
                Task {
                    aiWorking = true
                    aiError = nil
                    defer { aiWorking = false }
                    do {
                        let r = try await model.analyseWithAI(request, hints: hints)
                        aiNotes = r.notes
                        aiResults = r.results.map { AIResult(proposal: $0.proposal, report: $0.report) }
                    } catch {
                        aiError = (error as? ClaudeError)?.description ?? "\(error)"
                    }
                }
            } label: {
                HStack {
                    Label("Ask the AI to analyse the captures", systemImage: "sparkles")
                    if aiWorking { Spacer(); ProgressView() }
                }
            }
            .disabled(aiWorking || captures.count < 3)
            if let aiError { Text(aiError).foregroundColor(.red).font(.caption) }
            if let aiNotes, !aiNotes.isEmpty { Text(aiNotes).font(.caption) }
            ForEach(aiResults) { item in
                let p = item.proposal
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(p.name).font(.headline)
                        Spacer()
                        Text("AI: \(p.confidence)").font(.caption).foregroundColor(.secondary)
                    }
                    Text(withUnit(p.formula, p.unit)).font(.caption.monospaced())
                    Text(p.reasoning).font(.caption).foregroundColor(.secondary)
                    Text("App check: " + item.report.summary).font(.caption)
                        .foregroundColor(item.report.verified ? .green : .secondary)
                    acceptButtons(report: item.report) { verified in p.signal(verified: verified) }
                }
            }
        } header: {
            Text("AI analysis")
        } footer: {
            Text("Sends the captured bytes and your readings (not your VIN) to Claude with your API key. "
                 + "The app checks every suggestion against the captures; the AI's word alone adds nothing.")
        }
    }

    // MARK: Accept

    @ViewBuilder
    private func acceptButtons(report: BrainValidator.Report,
                               make: @escaping (Bool) -> VehicleProfile.Signal) -> some View {
        if report.verified {
            Button {
                model.acceptLearned(make(true), request: request, addToDashboard: true)
            } label: {
                Label("Add as verified gauge", systemImage: "checkmark.seal")
            }
            .buttonStyle(.borderless)
        } else if report.plausible {
            Button {
                model.acceptLearned(make(false), request: request, addToDashboard: true)
            } label: {
                Label("Add as unverified gauge", systemImage: "plus.circle")
            }
            .buttonStyle(.borderless)
        }
    }
}

func withUnit(_ text: String, _ unit: String?) -> String {
    guard let unit, !unit.isEmpty else { return text }
    return text + " " + unit
}

func latestText(_ value: Double, unit: String?) -> String {
    withUnit("Latest: " + SignalFitter.formatNumber((value * 100).rounded() / 100), unit)
}

func learnedDetail(_ r: VehicleBrain.LearnedRequest, _ s: VehicleProfile.Signal) -> String {
    let ecu = r.header.map { "ECU " + $0 + " · " } ?? ""
    return withUnit(ecu + r.command + " · " + s.formula, s.unit)
}

struct AIResult: Identifiable {
    var proposal: BrainAI.Proposal
    var report: BrainValidator.Report
    var id: String { proposal.id }
}

extension BrainCandidate.Hint {
    static func signal(_ h: BrainCandidate.Hint, verified: Bool, source: String) -> VehicleProfile.Signal {
        VehicleProfile.Signal(id: h.id, name: h.name, unit: h.unit, formula: h.formula, min: h.min, max: h.max,
                              verified: verified, note: "Learned in the app from \(source)")
    }
}
#endif
