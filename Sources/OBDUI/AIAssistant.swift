#if os(iOS)
import Foundation
import Security
import SwiftUI
import OBDKit

/// The Anthropic API key, stored in the iPhone Keychain (never in UserDefaults or the repo).
enum APIKeyStore {
    private static let service = "com.bashafridi.obd.anthropic"
    private static let account = "api-key"

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> String? {
        var q = baseQuery
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        delete()
        var q = baseQuery
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func delete() { SecItemDelete(baseQuery as CFDictionary) }
}

public struct ChatTurn: Identifiable, Equatable {
    public enum Role { case user, assistant, error }
    public let id = UUID()
    public let role: Role
    public let text: String
}

/// "Ask AI": a mechanic assistant that answers with the car's live data attached.
@MainActor
public final class AIAssistantModel: ObservableObject {
    @Published public private(set) var turns: [ChatTurn] = []
    @Published public private(set) var isWorking = false
    @Published public private(set) var hasKey = APIKeyStore.load() != nil
    /// Year, mileage, modifications: things the app can't read from the car.
    @Published public var vehicleNotes: String { didSet { defaults.set(vehicleNotes, forKey: "aiVehicleNotes") } }
    @Published public var includeVIN: Bool { didSet { defaults.set(includeVIN, forKey: "aiIncludeVIN") } }

    private var conversation = ClaudeConversation()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        vehicleNotes = defaults.string(forKey: "aiVehicleNotes") ?? ""
        includeVIN = defaults.bool(forKey: "aiIncludeVIN")
    }

    public func saveKey(_ key: String) {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        hasKey = APIKeyStore.save(k)
    }

    public func removeKey() {
        APIKeyStore.delete()
        hasKey = false
    }

    public func newChat() {
        guard !isWorking else { return }
        conversation = ClaudeConversation()
        turns = []
    }

    public func ask(_ question: String, snapshot: MechanicSnapshot) async {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isWorking else { return }
        guard let key = APIKeyStore.load() else {
            turns.append(ChatTurn(role: .error, text: ClaudeError.missingKey.description))
            return
        }
        turns.append(ChatTurn(role: .user, text: q))
        conversation.appendUser(snapshot.userMessage(question: q))
        isWorking = true
        defer { isWorking = false }
        do {
            let reply = try await send(conversation.requestBody(system: MechanicPrompt.system), key: key)
            conversation.appendAssistant(reply)
            var text = reply.text
            if reply.stopReason == "max_tokens" { text += "\n\n(The answer was cut off. Ask me to continue.)" }
            turns.append(ChatTurn(role: .assistant, text: text.isEmpty ? "(No answer.)" : text))
        } catch {
            conversation.dropUnansweredUser()
            turns.append(ChatTurn(role: .error, text: (error as? ClaudeError)?.description ?? error.localizedDescription))
        }
    }

    /// One stand-alone request (vehicle brain analysis); not part of the chat.
    public func complete(_ body: JSONValue) async throws -> ClaudeReply {
        guard let key = APIKeyStore.load() else { throw ClaudeError.missingKey }
        return try await send(body, key: key)
    }

    private func send(_ body: JSONValue, key: String) async throws -> ClaudeReply {
        var req = URLRequest(url: ClaudeAPI.endpoint, timeoutInterval: 300)
        req.httpMethod = "POST"
        for (k, v) in ClaudeAPI.headers(apiKey: key) { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try body.encoded()
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw ClaudeError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ClaudeError.from(status: status, body: data) }
        return try ClaudeReply.parse(data)
    }
}

extension AppModel {
    /// The car's current state as the AI sees it, in the user's units.
    public func mechanicSnapshot() -> MechanicSnapshot {
        let p = profile
        var s = MechanicSnapshot(profileName: p?.name ?? "No profile",
                                 connection: state.displayText + (lastError.map { " — \($0)" } ?? ""))
        if let v = p?.vehicle {
            let parts = [v.make, v.model, v.years, v.engine, v.fuel].compactMap { $0 }
            if !parts.isEmpty { s.vehicle = parts.joined(separator: ", ") }
        }
        s.ownerNotes = ai.vehicleNotes
        if ai.includeVIN { s.vin = vehicleInfo?.vin }
        if let r = report {
            s.adapter = r.adapter.summary + " Bus: \(r.protocolDescription) via '\(r.variantName)'."
        }
        let c = converter
        for spec in allSpecs {
            guard let r = dashboard.readings[spec.id] else { continue }
            let f = { (v: Double) in c.format(v, unit: spec.unit, decimals: spec.decimals) }
            let warn = [spec.warnAbove.map { "warns above \(f($0))" }, spec.warnBelow.map { "warns below \(f($0))" }]
                .compactMap { $0 }.joined(separator: ", ")
            s.readings.append(.init(name: spec.name, value: f(r.value), min: f(r.minSeen), max: f(r.maxSeen),
                                    warning: warn.isEmpty ? nil : warn, verified: spec.verified,
                                    stale: dashboard.isStale(spec.id), inWarning: dashboard.activeWarnings.contains(spec.id)))
        }
        s.brainNotes = brain?.summary ?? []
        s.codesRead = dtcsReadAt != nil
        s.codes = dtcs.map { .init(code: $0.code, ecu: $0.ecu, description: describe($0)) }
            + pendingDTCs.map { .init(code: $0.code, ecu: $0.ecu, description: describe($0), pending: true) }
        s.recentWarnings = warningHistory.suffix(10).map {
            "\($0.text) at \($0.date.formatted(date: .omitted, time: .shortened))"
        }
        return s
    }
}

// MARK: - Views

/// Opens the chat, optionally with a question ready to send.
public struct AIQuestion: Identifiable {
    public let id = UUID()
    public let text: String
    public init(_ text: String = "") { self.text = text }
}

struct APIKeyEntry: View {
    @ObservedObject var ai: AIAssistantModel
    @State private var key = ""

    var body: some View {
        if ai.hasKey {
            LabeledContent("API key", value: "Saved in Keychain")
            Button("Remove key", role: .destructive) { ai.removeKey() }
        } else {
            SecureField("Anthropic API key (sk-ant-…)", text: $key)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save key") { ai.saveKey(key); key = "" }
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}

struct AISettingsSection: View {
    @ObservedObject var ai: AIAssistantModel

    var body: some View {
        Section {
            APIKeyEntry(ai: ai)
            TextField("Year, mileage, changes (e.g. 2003, 280,000 km)", text: $ai.vehicleNotes, axis: .vertical)
            Toggle("Send VIN to the AI", isOn: $ai.includeVIN)
        } header: {
            Text("AI assistant")
        } footer: {
            Text("Get a key at console.anthropic.com (pay per use). Questions are sent to Anthropic with the current readings, trouble codes and these notes. The AI only reads data; it can never send commands to the car.")
        }
    }
}

public struct AIChatView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var ai: AIAssistantModel
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @FocusState private var focused: Bool

    public init(model: AppModel, question: String = "") {
        self.model = model
        self.ai = model.ai
        _input = State(initialValue: question)
    }

    private static let suggestions = [
        "Is everything normal right now?",
        "Explain my trouble codes and what to check first.",
        "Is it safe to keep driving?",
    ]

    public var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if !ai.hasKey {
                        Section {
                            APIKeyEntry(ai: ai)
                        } footer: {
                            Text("Add your Anthropic API key once to use the assistant. Get one at console.anthropic.com.")
                        }
                    }
                    if ai.turns.isEmpty {
                        Section("Ask about your car") {
                            ForEach(Self.suggestions, id: \.self) { s in
                                Button(s) { send(s) }.disabled(!ai.hasKey || ai.isWorking)
                            }
                        }
                    }
                    ForEach(ai.turns) { TurnView(turn: $0).id($0.id) }
                    if ai.isWorking {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Thinking about your car…").foregroundColor(.secondary)
                        }
                        .id("working")
                    }
                }
                .onChange(of: ai.turns.count) { _ in
                    if let last = ai.turns.last?.id { withAnimation { proxy.scrollTo(last) } }
                }
                .onChange(of: ai.isWorking) { working in
                    if working { withAnimation { proxy.scrollTo("working") } }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(alignment: .bottom) {
                    TextField("Ask about your car", text: $input, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                    Button {
                        send(input)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.title)
                    }
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || ai.isWorking || !ai.hasKey)
                }
                .padding(8)
                .background(.bar)
            }
            .navigationTitle("Ask AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("New chat") { ai.newChat() }.disabled(ai.turns.isEmpty || ai.isWorking)
                }
            }
        }
    }

    private func send(_ text: String) {
        let q = text
        input = ""
        focused = false
        Task { await ai.ask(q, snapshot: model.mechanicSnapshot()) }
    }
}

private struct TurnView: View {
    let turn: ChatTurn

    var body: some View {
        switch turn.role {
        case .user:
            Text(turn.text)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            Text(Self.markdown(turn.text))
                .textSelection(.enabled)
        case .error:
            Label(turn.text, systemImage: "exclamationmark.triangle").foregroundColor(.red)
        }
    }

    static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
#endif
