#if os(iOS)
import SwiftUI
import OBDKit

public struct TerminalView: View {
    @ObservedObject var model: AppModel
    @State private var input = ""
    @State private var pendingDisruptive: String?
    @State private var showProbe = false
    @FocusState private var focused: Bool

    public init(model: AppModel) { self.model = model }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(model.terminal.lines) { line in
                                Text(prefix(line.kind) + line.text)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(color(line.kind))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(line.id)
                            }
                        }
                        .padding(8)
                    }
                    .background(Color.black)
                    .onChange(of: model.terminal.lines.last?.id) { id in
                        if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                    }
                }
                inputBar
            }
            .navigationTitle("Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Menu {
                        ForEach(TerminalMacro.builtins(for: model.profile?.family)) { m in
                            Button(m.name) { Task { await model.runMacro(m) } }
                        }
                    } label: {
                        Label("Macros", systemImage: "list.bullet.rectangle")
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if model.profile?.family == .toyotaMOBD {
                        Button { showProbe = true } label: { Label("K-Line probe", systemImage: "bolt.horizontal") }
                    }
                    Menu {
                        Toggle("Show decoded frames", isOn: $model.terminal.showDecoded)
                        ShareLink("Share transcript", item: model.terminal.transcript())
                        Button("Clear", role: .destructive) { model.terminal.clear() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showProbe) { ProbeView(model: model) }
            .confirmationDialog("Send \(pendingDisruptive ?? "")?",
                                isPresented: Binding(get: { pendingDisruptive != nil }, set: { if !$0 { pendingDisruptive = nil } }),
                                titleVisibility: .visible) {
                Button("Send", role: .destructive) {
                    if let c = pendingDisruptive { submit(c, confirmed: true) }
                }
            } message: {
                Text("This command resets the adapter or clears ECU data.")
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button { if let c = model.terminal.recall(.older) { input = c } } label: { Image(systemName: "chevron.up") }
            Button { if let c = model.terminal.recall(.newer) { input = c } } label: { Image(systemName: "chevron.down") }
            TextField("AT command or hex request", text: $input)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .submitLabel(.send)
                .focused($focused)
                .onSubmit { submit(input, confirmed: false) }
                .textFieldStyle(.roundedBorder)
            Button("Send") { submit(input, confirmed: false) }
                .buttonStyle(.borderedProminent)
                .disabled(TerminalState.normalize(input) == nil)
        }
        .padding(8)
        .background(.bar)
    }

    private func submit(_ text: String, confirmed: Bool) {
        guard let cmd = TerminalState.normalize(text) else { return }
        if !confirmed && TerminalState.isDisruptive(cmd) { pendingDisruptive = cmd; return }
        pendingDisruptive = nil
        input = ""
        focused = true
        Task { await model.sendTerminal(cmd) }
    }

    private func prefix(_ k: TerminalLine.Kind) -> String {
        switch k {
        case .command: return "> "
        case .decoded: return "  = "
        case .info: return "  # "
        case .error: return "  ! "
        case .response: return "  "
        }
    }

    private func color(_ k: TerminalLine.Kind) -> Color {
        switch k {
        case .command: return .yellow
        case .response: return .green
        case .decoded: return .cyan
        case .info: return .gray
        case .error: return .red
        }
    }
}

/// 1-click Toyota K-Line auto-probe with a live log.
struct ProbeView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await model.runKLineProbe() }
                    } label: {
                        HStack {
                            Label("Run auto-probe", systemImage: "bolt.horizontal.fill")
                            Spacer()
                            if model.isProbing { ProgressView() }
                        }
                    }
                    .disabled(model.isProbing || model.session == nil)
                } footer: {
                    Text("Tries ATSP 4/3/5 × 9600/10400 baud × init address 13/10/01 × headers 81 13 F1, 82 13 F0, 68 6A F1 until 21 01 answers. Ignition on, engine running or off. Takes up to a few minutes on a slow ECU.")
                }
                if let r = model.probeResult {
                    Section("Result") { Text(r).font(.subheadline.weight(.semibold)) }
                }
                Section("Log") {
                    ForEach(Array(model.probeLog.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(size: 12, design: .monospaced))
                    }
                }
            }
            .navigationTitle("K-Line probe")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
#endif
