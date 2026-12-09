import Foundation

/// Byte pipe to an ELM327/STN adapter. Implementations know nothing about AT
/// commands or prompts: framing, queuing and timeouts live in `ELMCommandChannel`.
public protocol OBDTransport: AnyObject, Sendable {
    /// Human-readable endpoint, e.g. "192.168.0.10:35000" or "OBDII (BLE)".
    var endpointDescription: String { get }

    /// Raw inbound bytes. Single consumer (the command channel).
    /// Finishes when the link drops; a new stream is created on every `connect()`.
    var incoming: AsyncStream<Data> { get }

    /// Link state changes, for UI and for the session manager's reconnect logic.
    var stateUpdates: AsyncStream<TransportState> { get }

    func connect() async throws
    func write(_ data: Data) async throws
    func disconnect() async
}

public enum TransportState: Sendable, Equatable {
    case idle
    case connecting
    case connected
    case disconnected(reason: String?)
}

public enum TransportError: Error, Sendable, Equatable, CustomStringConvertible {
    case notConnected
    case connectTimeout
    case connectionFailed(String)
    case writeFailed(String)
    case bluetoothUnavailable(String)
    case adapterNotFound
    case noUsableCharacteristics

    public var description: String {
        switch self {
        case .notConnected: return "Adapter not connected"
        case .connectTimeout:
            return "Timed out connecting to the adapter. Check that the adapter has power, the iPhone is on its Wi-Fi, "
                + "Host is the adapter's address (the Router address in the iPhone's Wi-Fi details), and Local Network "
                + "is on for this app (Settings → Privacy & Security → Local Network)."
        case .connectionFailed(let s): return "Connection failed: \(s)"
        case .writeFailed(let s): return "Write failed: \(s)"
        case .bluetoothUnavailable(let s): return "Bluetooth unavailable: \(s)"
        case .adapterNotFound: return "No OBD adapter found"
        case .noUsableCharacteristics: return "Adapter exposes no write/notify characteristic pair"
        }
    }
}

/// Thread-safe one-shot box used to bridge callback APIs into `CheckedContinuation`s
/// without double-resume crashes (timeouts race with completion callbacks).
final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ c: CheckedContinuation<T, Error>) { continuation = c }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }

    var isPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return continuation != nil
    }
}

/// Address helpers shared by the transports (kept platform-neutral so they are unit-tested).
public enum TransportAddress {
    /// True for this machine's own addresses, which are never reached over Wi-Fi.
    public static func isLoopback(_ host: String) -> Bool {
        let h = host.trimmingCharacters(in: .whitespaces).lowercased()
        return h == "localhost" || h == "::1" || h.hasPrefix("127.")
    }

    /// Plain-language reason for common connect errors (Darwin errno values).
    public static func explain(posixCode: Int32, host: String, port: UInt16) -> String? {
        switch posixCode {
        case 61:   // ECONNREFUSED
            return "Nothing is accepting connections at \(host):\(port). Is the adapter (or emulator, started with --host 0.0.0.0) running at that address?"
        case 50, 51, 65:   // ENETDOWN, ENETUNREACH, EHOSTUNREACH
            return "Can't reach \(host). Join the adapter's Wi-Fi network (usually WiFi_OBDII) and check the address."
        case 60:   // ETIMEDOUT
            return "No answer from \(host):\(port). Check the adapter is powered (ignition on) and the address."
        default:
            return nil
        }
    }
}
