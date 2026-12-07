#if os(iOS)
import SwiftUI
import OBDKit

public struct DiagnosticsView: View {
    @ObservedObject var model: AppModel
    @State private var confirmClear = false

    public init(model: AppModel) { self.model = model }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await model.readDTCs() }
                    } label: {
                        Label("Read trouble codes", systemImage: "magnifyingglass")
                    }
                    .disabled(model.session == nil || model.isBusy)
                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Label("Clear trouble codes", systemImage: "trash")
                    }
                    .disabled(model.session == nil || model.isBusy)
                } footer: {
                    if let at = model.dtcsReadAt {
                        Text("Last read \(at.formatted(date: .omitted, time: .standard))")
                    }
                }

                Section("Stored codes (\(model.dtcs.count))") {
                    if model.dtcs.isEmpty {
                        Text(model.dtcsReadAt == nil ? "Not read yet" : "No codes").foregroundColor(.secondary)
                    }
                    ForEach(model.dtcs) { DTCRow(code: $0, text: model.describe($0)) }
                }
                if !model.pendingDTCs.isEmpty {
                    Section("Pending codes (\(model.pendingDTCs.count))") {
                        ForEach(model.pendingDTCs) { DTCRow(code: $0, text: model.describe($0)) }
                    }
                }

                if model.profile?.family == .obd2 {
                    Section {
                        Button {
                            Task { await model.readVehicleInfo() }
                        } label: {
                            Label("Read VIN, readiness and Mode 06", systemImage: "car")
                        }
                        .disabled(model.session == nil || model.isBusy)
                    }
                    if let info = model.vehicleInfo {
                        Section("Vehicle") {
                            LabeledContent("VIN", value: info.vin ?? "—")
                            ForEach(info.calibrationIDs, id: \.self) { LabeledContent("Calibration ID", value: $0) }
                            ForEach(info.ecuNames.sorted(by: { $0.key < $1.key }), id: \.key) { LabeledContent("ECU \($0.key)", value: $0.value) }
                        }
                    }
                    ForEach(model.readiness, id: \.ecu) { r in
                        Section("Readiness — ECU \(r.ecu)") {
                            LabeledContent("Check engine light", value: r.milOn ? "ON" : "off")
                            LabeledContent("Codes reported", value: "\(r.dtcCount)")
                            ForEach(r.monitors) { m in
                                HStack {
                                    Text(m.name)
                                    Spacer()
                                    Image(systemName: m.complete ? "checkmark.circle.fill" : "clock")
                                        .foregroundColor(m.complete ? .green : .orange)
                                }
                            }
                        }
                    }
                    if !model.monitorTests.isEmpty {
                        Section("On-board monitor tests (Mode 06)") {
                            ForEach(model.monitorTests) { t in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(String(format: "MID %02X  TID %02X", t.mid, t.tid)).font(.subheadline.monospaced())
                                        Spacer()
                                        Text(t.passed ? "PASS" : "FAIL").font(.caption.bold())
                                            .foregroundColor(t.passed ? .green : .red)
                                    }
                                    Text(String(format: "%.3f  (%.3f … %.3f) %@", t.value, t.min, t.max, t.unit))
                                        .font(.caption.monospaced()).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }

                if let r = model.report {
                    Section("Adapter") {
                        Text(r.adapter.summary).font(.footnote)
                        LabeledContent("Connection", value: r.variantName)
                        LabeledContent("Protocol", value: r.protocolDescription)
                        if let kb = r.keyBytes { LabeledContent("Key bytes", value: kb.description) }
                    }
                }
            }
            .navigationTitle("Diagnostics")
            .confirmationDialog("Clear all trouble codes?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear codes", role: .destructive) { Task { await model.clearDTCs() } }
            } message: {
                Text("This also turns off the check engine light and resets readiness monitors and freeze-frame data. Engine off, ignition on.")
            }
        }
    }
}

struct DTCRow: View {
    let code: DiagnosticTroubleCode
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(code.code).font(.headline.monospaced())
                Spacer()
                Text("ECU \(code.ecu)").font(.caption).foregroundColor(.secondary)
            }
            Text(text).font(.subheadline)
            if let s = code.status {
                Text(String(format: "Status %02X", s)).font(.caption2).foregroundColor(.secondary)
            }
        }
    }
}
#endif
