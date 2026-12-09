import Foundation

/// One complete adapter reply: everything the ELM printed between our command
/// and its `>` prompt, split into trimmed lines with the echo removed.
public struct ELMRawReply: Sendable, Equatable {
    public let command: String
    public let text: String
    public let lines: [String]
    public let elapsed: Duration
}

public enum ChannelError: Error, Sendable, Equatable, CustomStringConvertible {
    case timeout(command: String, partial: String)
    case transportClosed
    case notStarted
    case monitorActive

    public var description: String {
        switch self {
        case .timeout(let c, let p): return "No prompt after '\(c)'" + (p.isEmpty ? "" : " (partial: \(p))")
        case .transportClosed: return "Adapter link closed"
        case .notStarted: return "Not connected to the adapter. Tap Connect first; the Terminal keeps working even if the car does not answer."
        case .monitorActive: return "Bus monitor is running"
        }
    }
}

/// Serialises commands to the adapter. The ELM327 is strictly half-duplex:
/// one command in flight, reply terminated by `>`. Anything else (two
/// callers interleaving, keep-alive colliding with a poll) corrupts the
/// stream, so every caller funnels through `send(_:timeout:)`.
public actor ELMCommandChannel {
    private let transport: OBDTransport
    private let log: TrafficLog?

    private var buffer: [UInt8] = []
    private var readerTask: Task<Void, Never>?
    private var started = false

    // In-flight reply bookkeeping.
    private var expecting = false
    /// Prompts that arrived while a command was in flight but before its waiter was installed.
    private var completedReplies: [String] = []
    /// Previous command, to recognise a late reply to it (echo of the wrong command).
    private var previousCommand: String?
    private var waiter: (token: UInt64, continuation: CheckedContinuation<String, Error>)?
    private var timeoutTask: Task<Void, Never>?
    private var nextToken: UInt64 = 0

    // FIFO mutex (actor methods are re-entrant across awaits, so we need our own).
    private var busy = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []

    // Monitor (ATMA / STM) streaming.
    private var monitoring = false
    private var monitorContinuation: AsyncStream<String>.Continuation?

    /// Last time a command completed. Used by the keep-alive scheduler.
    public private(set) var lastActivity: ContinuousClock.Instant = .now

    // Clone pacing: some Wi-Fi/BLE clones lose bytes if a command follows the prompt too quickly.
    private var minCommandGap: Duration = .zero
    private var extraTimeout: Duration = .zero
    private var lastPromptAt: ContinuousClock.Instant = .now

    /// Apply adapter quirks (see `AdapterQuirks`).
    public func configure(minCommandGap: Duration, extraTimeout: Duration) {
        self.minCommandGap = minCommandGap
        self.extraTimeout = extraTimeout
    }

    public init(transport: OBDTransport, log: TrafficLog? = nil) {
        self.transport = transport
        self.log = log
    }

    /// Begin consuming `transport.incoming`. Call after every successful `transport.connect()`.
    public func start() {
        readerTask?.cancel()
        buffer.removeAll()
        completedReplies.removeAll()
        started = true
        let stream = transport.incoming
        readerTask = Task { [weak self] in
            for await chunk in stream {
                await self?.ingest(chunk)
            }
            await self?.transportClosed()
        }
    }

    public func stop() {
        readerTask?.cancel()
        readerTask = nil
        transportClosed()
    }

    // MARK: Commands

    /// Send one command and wait for the `>` prompt.
    public func send(_ command: String, timeout: Duration) async throws -> ELMRawReply {
        guard started else { throw ChannelError.notStarted }
        await acquire()
        defer { release() }
        guard !monitoring else { throw ChannelError.monitorActive }
        return try await sendLocked(command, timeout: timeout)
    }

    private func sendLocked(_ command: String, timeout: Duration) async throws -> ELMRawReply {
        let sinceLast = ContinuousClock.now - lastPromptAt
        if sinceLast < minCommandGap { try await Task.sleep(for: minCommandGap - sinceLast) }

        buffer.removeAll(keepingCapacity: true)
        completedReplies.removeAll()
        expecting = true
        defer { expecting = false; lastPromptAt = .now }

        let startedAt = ContinuousClock.now
        await log?.record(.tx, command)
        try await transport.write(Data((command + "\r").utf8))

        var text: String
        do {
            text = try await waitForPrompt(timeout: timeout + extraTimeout)
            // Skip stale prompts: an adapter's connect greeting, or a late reply to the previous
            // command after a timeout. Without this every later reply is shifted by one.
            var skipped = 0
            while skipped < 3, Self.isStale(text, command: command, previous: previousCommand) {
                skipped += 1
                await log?.record(.event, "discarded stale reply before '\(command)': \(Self.oneLine(text))")
                text = try await waitForPrompt(timeout: timeout + extraTimeout)
            }
        } catch ChannelError.timeout(_, let partial) {
            await log?.record(.event, "timeout after '\(command)', resyncing")
            previousCommand = command
            await resync()
            throw ChannelError.timeout(command: command, partial: partial)
        }
        previousCommand = command

        lastActivity = .now
        let lines = Self.splitLines(text, echo: command)
        for line in lines { await log?.record(.rx, line) }
        return ELMRawReply(command: command, text: text, lines: lines, elapsed: .now - startedAt)
    }

    // MARK: Monitor mode (bus sniffing)

    /// Starts a monitor command (ATMA, ATMR xx, ATMT xx, STM...) and streams received lines.
    /// The channel stays locked until `stopMonitor()`; other `send` calls wait.
    public func startMonitor(_ command: String = "ATMA") async throws -> AsyncStream<String> {
        guard started else { throw ChannelError.notStarted }
        await acquire()
        monitoring = true
        buffer.removeAll()
        completedReplies.removeAll()
        expecting = true
        var c: AsyncStream<String>.Continuation!
        let stream = AsyncStream<String>(bufferingPolicy: .bufferingNewest(5000)) { c = $0 }
        monitorContinuation = c
        await log?.record(.tx, command)
        do {
            try await transport.write(Data((command + "\r").utf8))
        } catch {
            endMonitorState()
            release()
            throw error
        }
        return stream
    }

    /// Interrupts the monitor (any byte stops it) and waits for the prompt.
    public func stopMonitor() async {
        guard monitoring else { return }
        if monitorContinuation != nil {
            try? await transport.write(Data("\r".utf8))
            _ = try? await waitForPrompt(timeout: .seconds(2))
        }
        endMonitorState()
        lastActivity = .now
        release()
    }

    private func endMonitorState() {
        monitorContinuation?.finish()
        monitorContinuation = nil
        monitoring = false
        expecting = false
        completedReplies.removeAll()
        buffer.removeAll()
    }

    // MARK: Input

    private func ingest(_ data: Data) {
        for byte in data where byte != 0x00 {   // some clones emit NULs
            if monitoring, let mc = monitorContinuation {
                if byte == 0x0D || byte == 0x0A {
                    if !buffer.isEmpty {
                        let line = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                        buffer.removeAll(keepingCapacity: true)
                        if !line.isEmpty {
                            mc.yield(line)
                            let log = self.log
                            Task { await log?.record(.rx, line) }
                        }
                    }
                    continue
                }
                if byte == UInt8(ascii: ">") {
                    // Monitor ended (stopped by us, BUFFER FULL, etc.).
                    mc.finish()
                    monitorContinuation = nil
                    deliver(String(decoding: buffer, as: UTF8.self))
                    buffer.removeAll(keepingCapacity: true)
                    continue
                }
                buffer.append(byte)
                continue
            }

            if byte == UInt8(ascii: ">") {
                let text = String(decoding: buffer, as: UTF8.self)
                buffer.removeAll(keepingCapacity: true)
                deliver(text)
            } else {
                buffer.append(byte)
            }
        }
    }

    private func deliver(_ text: String) {
        if let w = waiter {
            waiter = nil
            timeoutTask?.cancel()
            w.continuation.resume(returning: text)
        } else if expecting {
            completedReplies.append(text)
        } else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let log = self.log
                Task { await log?.record(.event, "unsolicited: \(trimmed)") }
            }
        }
    }

    private func waitForPrompt(timeout: Duration) async throws -> String {
        if !completedReplies.isEmpty {
            return completedReplies.removeFirst()
        }
        guard started else { throw ChannelError.transportClosed }
        nextToken &+= 1
        let token = nextToken
        return try await withCheckedThrowingContinuation { continuation in
            waiter = (token, continuation)
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.fireTimeout(token)
            }
        }
    }

    private func fireTimeout(_ token: UInt64) {
        guard let w = waiter, w.token == token else { return }
        waiter = nil
        let partial = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        w.continuation.resume(throwing: ChannelError.timeout(command: "", partial: partial))
    }

    /// Recover framing after a timeout without blindly sending a bare CR
    /// (a bare CR makes an idle ELM repeat the last command, e.g. a DTC clear).
    private func resync() async {
        // 1. The adapter may just be slow (bus init, SEARCHING...). Wait passively.
        if (try? await waitForPrompt(timeout: .milliseconds(1500))) != nil {
            buffer.removeAll(); return
        }
        // 2. Interrupt: any byte stops a busy ELM; if it was idle, ATI is harmless.
        try? await transport.write(Data("ATI\r".utf8))
        // 3. Drain prompts until the line goes quiet.
        while (try? await waitForPrompt(timeout: .milliseconds(400))) != nil {}
        buffer.removeAll()
        completedReplies.removeAll()
    }

    private func transportClosed() {
        started = false
        timeoutTask?.cancel()
        if let w = waiter {
            waiter = nil
            w.continuation.resume(throwing: ChannelError.transportClosed)
        }
        monitorContinuation?.finish()
        monitorContinuation = nil
    }

    // MARK: Mutex

    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { lockWaiters.append($0) }
    }

    private func release() {
        if lockWaiters.isEmpty {
            busy = false
        } else {
            lockWaiters.removeFirst().resume()   // ownership passes directly
        }
    }

    // MARK: Line splitting

    static func splitLines(_ text: String, echo command: String) -> [String] {
        var lines = text
            .split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let first = lines.first, normalize(first) == normalize(command) {
            lines.removeFirst()   // echo still on (before ATE0) or clone ignoring ATE0
        }
        return lines
    }

    /// A real ELM reply is never empty (it prints OK, ?, data or a status), and with echo on it
    /// starts with *this* command, not the previous one.
    static func isStale(_ text: String, command: String, previous: String?) -> Bool {
        let lines = text.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return true }
        if let previous, normalize(previous) != normalize(command), normalize(first) == normalize(previous) {
            return true
        }
        return false
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).joined(separator: " | ")
    }

    static func normalize(_ s: String) -> String {
        s.uppercased().filter { !$0.isWhitespace }
    }
}
