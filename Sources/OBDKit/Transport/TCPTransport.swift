#if canImport(Network)
import Foundation
import Network

/// Wi-Fi ELM327/STN adapter over a raw TCP socket (typically 192.168.0.10:35000).
///
/// Info.plist needs `NSLocalNetworkUsageDescription` (iOS 14+ local network privacy).
/// Wi-Fi adapters have no internet uplink; `requireWiFi` pins the socket to the
/// Wi-Fi interface so iOS does not try to route it over cellular.
public final class TCPTransport: OBDTransport, @unchecked Sendable {
    public let host: String
    public let port: UInt16
    public let connectTimeout: Duration
    public let requireWiFi: Bool

    public var endpointDescription: String { "\(host):\(port)" }

    private let queue = DispatchQueue(label: "obdkit.transport.tcp")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var incomingContinuation: AsyncStream<Data>.Continuation?
    private var _incoming: AsyncStream<Data>
    private let stateContinuation: AsyncStream<TransportState>.Continuation
    public let stateUpdates: AsyncStream<TransportState>

    public var incoming: AsyncStream<Data> {
        lock.lock(); defer { lock.unlock() }
        return _incoming
    }

    public init(host: String = "192.168.0.10",
                port: UInt16 = 35000,
                connectTimeout: Duration = .seconds(6),
                requireWiFi: Bool = true) {
        self.host = host
        self.port = port
        self.connectTimeout = connectTimeout
        self.requireWiFi = requireWiFi
        self._incoming = AsyncStream { $0.finish() }
        var sc: AsyncStream<TransportState>.Continuation!
        self.stateUpdates = AsyncStream(bufferingPolicy: .bufferingNewest(8)) { sc = $0 }
        self.stateContinuation = sc
    }

    deinit {
        connection?.cancel()
        incomingContinuation?.finish()
        stateContinuation.finish()
    }

    public func connect() async throws {
        await disconnect()
        stateContinuation.yield(.connecting)

        var ic: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data>(bufferingPolicy: .unbounded) { ic = $0 }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true               // ELM commands are tiny; never Nagle them.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        // Loopback (simulator + tools/elm327_emulator.py on the Mac) never runs over Wi-Fi.
        if requireWiFi && !TransportAddress.isLoopback(host) { params.requiredInterfaceType = .wifi }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw TransportError.connectionFailed("invalid port \(port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        lock.withLock {
            connection = conn
            incomingContinuation = ic
            _incoming = stream
        }

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = OneShot<Void>(c)
            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    once.resume(with: .success(()))
                    self.stateContinuation.yield(.connected)
                    self.receiveLoop(conn)
                case .waiting(let error):
                    // Connection refused / no route: fail fast instead of waiting forever.
                    if once.isPending {
                        once.resume(with: .failure(TransportError.connectionFailed(self.explain(error))))
                        conn.cancel()
                    }
                case .failed(let error):
                    once.resume(with: .failure(TransportError.connectionFailed(self.explain(error))))
                    self.handleDrop(conn, reason: error.debugDescription)
                case .cancelled:
                    once.resume(with: .failure(TransportError.notConnected))
                    self.handleDrop(conn, reason: nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)

            let timeout = connectTimeout
            Task {
                try? await Task.sleep(for: timeout)
                if once.isPending {
                    once.resume(with: .failure(TransportError.connectTimeout))
                    conn.cancel()
                }
            }
        }
    }

    /// Plain-language reason for the common socket errors, instead of "POSIXErrorCode(rawValue: 61)".
    func explain(_ error: NWError) -> String {
        if case .posix(let code) = error {
            return TransportAddress.explain(posixCode: code.rawValue, host: host, port: port) ?? error.debugDescription
        }
        return error.debugDescription
    }

    public func write(_ data: Data) async throws {
        let conn = lock.withLock { connection }
        guard let conn, conn.state == .ready else { throw TransportError.notConnected }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    c.resume(throwing: TransportError.writeFailed(error.debugDescription))
                } else {
                    c.resume()
                }
            })
        }
    }

    public func disconnect() async {
        let conn = lock.withLock { connection }
        conn?.cancel()
        if let conn { handleDrop(conn, reason: nil) }
    }

    // MARK: Private

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.lock(); let ic = self.incomingContinuation; self.lock.unlock()
                ic?.yield(data)
            }
            if let error {
                self.handleDrop(conn, reason: error.debugDescription)
                conn.cancel()
            } else if isComplete {
                self.handleDrop(conn, reason: "adapter closed the socket")
                conn.cancel()
            } else {
                self.receiveLoop(conn)
            }
        }
    }

    /// Idempotent: only the first drop for the current connection is reported.
    private func handleDrop(_ conn: NWConnection, reason: String?) {
        lock.lock()
        guard connection === conn else { lock.unlock(); return }
        connection = nil
        let ic = incomingContinuation
        incomingContinuation = nil
        lock.unlock()
        ic?.finish()
        stateContinuation.yield(.disconnected(reason: reason))
    }
}
#endif
