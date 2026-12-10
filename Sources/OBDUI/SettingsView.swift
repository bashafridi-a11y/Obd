#if os(iOS)
import SwiftUI
import OBDKit

public struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var portText = ""
    @State private var logText: String?

    public init(model: AppModel) { self.model = model }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Vehicle profile") {
                    Picker("Profile", selection: Binding(get: { model.settings.profileID },
                                                         set: { model.selectProfile($0) })) {
                        ForEach(model.profiles) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.navigationLink)
                    if let v = model.profile?.vehicle {
                        if let e = v.engine { LabeledContent("Engine", value: e) }
                        if let y = v.years { LabeledContent("Years", value: y) }
                        if let n = v.notes { Text(n).font(.footnote).foregroundColor(.secondary) }
                    }
                }

                Section("Adapter") {
                    Picker("Connection", selection: $model.settings.link) {
                        ForEach(AppSettings.Link.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)

                    if model.settings.link == .wifi {
                        TextField("Host", text: $model.settings.host)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("Port", text: $portText)
                            .keyboardType(.numberPad)
                            .onAppear { portText = String(model.settings.port) }
                            .onChange(of: portText) { t in
                                if let p = UInt16(t) { model.settings.port = p }
                            }
                        Text("Join the adapter's Wi-Fi network first (usually \"WiFi_OBDII\", 192.168.0.10:35000).")
                            .font(.footnote).foregroundColor(.secondary)
                    } else {
                        LabeledContent("Adapter", value: model.settings.bleName ?? "First OBD adapter found")
                        Button {
                            model.scanForAdapters()
                        } label: {
                            HStack {
                                Text("Scan for adapters")
                                Spacer()
                                if model.isScanning { ProgressView() }
                            }
                        }
                        ForEach(model.bleCandidates) { c in
                            Button {
                                model.chooseAdapter(c)
                            } label: {
                                HStack {
                                    Text(c.name).foregroundColor(.primary)
                                    Spacer()
                                    Text("\(c.rssi) dBm").font(.caption).foregroundColor(.secondary)
                                    if model.settings.bleID == c.id { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    ConnectButton(model: model)
                }

                Section("CarPlay") {
                    NavigationLink {
                        CarPlayGaugesView(model: model)
                    } label: {
                        LabeledContent("CarPlay gauges", value: "\(model.layout.carPlaySignalIDs.count) shown")
                    }
                }

                AISettingsSection(ai: model.ai)

                Section("Units") {
                    Picker("Units", selection: $model.settings.units) {
                        ForEach(UnitSystem.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Pressure in bar", isOn: $model.settings.pressureInBar)
                        .disabled(model.settings.units != .metric)
                }

                Section {
                    Stepper("Cylinders: \(model.settings.cylinders)", value: $model.settings.cylinders, in: 1...12)
                    TextField("Fuel price per litre", value: Binding(get: { model.settings.fuelPricePerLitre ?? 0 },
                                                                     set: { model.settings.fuelPricePerLitre = $0 > 0 ? $0 : nil }),
                              format: .number)
                        .keyboardType(.decimalPad)
                    Toggle("Vibrate on gauge alarms", isOn: $model.settings.hapticAlarms)
                } header: {
                    Text("Fuel economy")
                } footer: {
                    Text("Cylinder count is used to estimate fuel flow from diesel injection volume when the ECU has no fuel-rate PID.")
                }

                if let r = model.report {
                    Section("Connected adapter") {
                        Text(r.adapter.summary).font(.footnote)
                        LabeledContent("Chip", value: r.adapter.chip.rawValue)
                        if !r.adapter.unsupported.isEmpty {
                            LabeledContent("Missing commands", value: r.adapter.unsupported.map(\.rawValue).sorted().joined(separator: ", "))
                        }
                    }
                }

                Section("Logs") {
                    Button("Prepare traffic log") { Task { logText = await model.exportTrafficLog() } }
                    if let logText {
                        ShareLink("Share traffic log", item: logText)
                        Text("Feed it to tools/obd_log_analyzer.py to confirm Mode 21 / DID byte positions.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
        }
    }
}

public struct RootView: View {
    @ObservedObject var model: AppModel

    public init(model: AppModel) { self.model = model }

    public var body: some View {
        TabView {
            DashboardView(model: model)
                .tabItem { Label("Dashboard", systemImage: "gauge") }
            DiagnosticsView(model: model)
                .tabItem { Label("Diagnostics", systemImage: "stethoscope") }
                .badge(model.dtcs.count)
            TripsView(model: model)
                .tabItem { Label("Trips", systemImage: "map") }
            TerminalView(model: model)
                .tabItem { Label("Terminal", systemImage: "terminal") }
            SnifferView(model: model)
                .tabItem { Label("Sniffer", systemImage: "waveform.path.ecg") }
            SettingsView(model: model)
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
#endif
