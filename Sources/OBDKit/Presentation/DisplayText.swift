import Foundation

extension ELM327SessionManager.State {
    /// Short label for status bars and CarPlay.
    public var displayText: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connectingTransport: return "Connecting to adapter…"
        case .resettingAdapter: return "Resetting adapter…"
        case .configuringAdapter: return "Configuring adapter…"
        case .initializingBus(let v, let i): return "Initialising bus (\(i + 1)): \(v)"
        case .ready: return "Connected"
        case .polling: return "Live"
        case .recovering(let n): return "Reconnecting (attempt \(n))…"
        case .failed(let why): return "Failed: \(why)"
        }
    }
}

extension KLineProbeEvent {
    public var displayText: String {
        switch self {
        case .started(let n): return "Probing up to \(n) init combinations"
        case .initAttempt(let a): return "→ \(a)"
        case .initResult(_, let ok, let detail): return ok ? "  init OK \(detail)" : "  init failed: \(detail)"
        case .keyBytes(let kb): return "  key bytes \(kb)"
        case .probeReply(let h, let lines): return "  [\(h)] " + (lines.isEmpty ? "(no reply)" : lines.joined(separator: " | "))
        case .discoveryReply(let h, let req, let payload):
            return "  ★ ECU answered \(req) on header \(h): \(Hex.string(payload))"
                + (payload.first == 0x7F ? " (negative reply: the address works, the request does not)" : "")
        case .locked(let r): return "✓ Locked on \(r.attempt), request \(r.probeRequest), ECU \(r.source)"
        case .exhausted: return "✗ No combination answered"
        }
    }
}
