import Foundation

/// Fan-out of a value stream to any number of `AsyncStream` subscribers
/// (dashboard, CarPlay scene, recorder can all listen at once).
public final class Broadcaster<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    private let buffering: AsyncStream<Element>.Continuation.BufferingPolicy

    public init(buffering: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(256)) {
        self.buffering = buffering
    }

    public func subscribe() -> AsyncStream<Element> {
        let id = UUID()
        var cont: AsyncStream<Element>.Continuation!
        let stream = AsyncStream<Element>(bufferingPolicy: buffering) { cont = $0 }
        cont.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.continuations[id] = nil; self.lock.unlock()
        }
        lock.lock(); continuations[id] = cont; lock.unlock()
        return stream
    }

    public func yield(_ value: Element) {
        lock.lock(); let all = Array(continuations.values); lock.unlock()
        all.forEach { $0.yield(value) }
    }

    public func finish() {
        lock.lock(); let all = Array(continuations.values); continuations.removeAll(); lock.unlock()
        all.forEach { $0.finish() }
    }
}

/// Mirror of the adapter's volatile settings, so the engine can skip redundant
/// ATSH/ATCRA/ATFC* commands and knows how to parse replies (headers on/off).
/// Updated for every command that goes out, including Raw Terminal input.
struct ELMSettings: Equatable {
    var headersOn = false
    var header: String?
    var receiveFilter: String?
    var fcHeader: String?
    var fcData: String?
    var fcMode: Int?
    var protocolNumber: String?

    enum Effect { case none, adapterReset, busInvalidated }

    static func normalize(_ s: String) -> String { s.uppercased().filter { !$0.isWhitespace } }

    @discardableResult
    mutating func apply(_ command: String) -> Effect {
        let c = Self.normalize(command)
        guard c.hasPrefix("AT") else { return .none }
        let body = c.dropFirst(2)

        func rest(after prefix: String) -> String? {
            body.hasPrefix(prefix) ? String(body.dropFirst(prefix.count)) : nil
        }

        switch body {
        case "Z", "D", "WS":
            self = ELMSettings()
            return .adapterReset
        case "H1": headersOn = true; return .none
        case "H0": headersOn = false; return .none
        case "AR": receiveFilter = nil; return .none
        case "PC": return .busInvalidated
        default: break
        }
        if let v = rest(after: "SH") { header = v; return .none }
        if let v = rest(after: "CRA") { receiveFilter = v.isEmpty ? nil : v; return .none }
        if let v = rest(after: "FCSH") { fcHeader = v; return .none }
        if let v = rest(after: "FCSD") { fcData = v; return .none }
        if let v = rest(after: "FCSM") { fcMode = Int(v); return .none }
        if let v = rest(after: "SP") ?? rest(after: "TP") {
            protocolNumber = v.hasPrefix("A") && v.count == 2 ? String(v.dropFirst()) : v
            return .busInvalidated
        }
        if rest(after: "IB") != nil || rest(after: "IIA") != nil { return .busInvalidated }
        return .none
    }
}
