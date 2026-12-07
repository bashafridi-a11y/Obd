#if canImport(CoreBluetooth)
import Foundation
import CoreBluetooth

public struct BLEAdapterCandidate: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let name: String
    public let rssi: Int
}

/// BLE (GATT) transport for ELM327/STN adapters.
///
/// Adapters expose a UART-like service: one characteristic notifies RX bytes,
/// one (sometimes the same) accepts TX writes. Vendors disagree on UUIDs, so we
/// try the well-known pairs first and then fall back to "any service with a
/// notify + write characteristic".
///
/// Info.plist needs `NSBluetoothAlwaysUsageDescription`. Classic Bluetooth (SPP)
/// adapters are not reachable from iOS without MFi; only BLE ones work.
public final class BLETransport: NSObject, OBDTransport, @unchecked Sendable {

    public enum Target: Sendable {
        /// A peripheral remembered from a previous session / picker.
        case identifier(UUID)
        /// First adapter whose name or advertised services look like an OBD dongle.
        case firstMatching
    }

    struct UUIDPair { let service: CBUUID; let notify: CBUUID; let write: CBUUID }

    static let knownPairs: [UUIDPair] = [
        UUIDPair(service: CBUUID(string: "FFF0"), notify: CBUUID(string: "FFF1"), write: CBUUID(string: "FFF2")),
        UUIDPair(service: CBUUID(string: "FFE0"), notify: CBUUID(string: "FFE1"), write: CBUUID(string: "FFE1")),
        UUIDPair(service: CBUUID(string: "18F0"), notify: CBUUID(string: "2AF0"), write: CBUUID(string: "2AF1")),
        UUIDPair(service: CBUUID(string: "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2"),
                 notify: CBUUID(string: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F"),
                 write: CBUUID(string: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F")),
    ]
    static let ignoredServices: Set<CBUUID> = [CBUUID(string: "1800"), CBUUID(string: "1801"), CBUUID(string: "180A")]
    static let nameHints = ["OBD", "ELM", "VLINK", "V-LINK", "VGATE", "VEEPEAK", "OBDLINK", "KONNWEI", "ICAR", "VLINKER", "STN"]

    // MARK: Public surface

    public let target: Target
    public let connectTimeout: Duration
    public var endpointDescription: String {
        queue.sync { peripheral.map { "\($0.name ?? "BLE adapter") (BLE)" } ?? "BLE adapter" }
    }
    public var connectedPeripheralID: UUID? { queue.sync { peripheral?.identifier } }

    public var incoming: AsyncStream<Data> { queue.sync { _incoming } }
    public let stateUpdates: AsyncStream<TransportState>

    // MARK: State (confined to `queue`)

    private let queue = DispatchQueue(label: "obdkit.transport.ble")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var notifyChar: CBCharacteristic?
    private var writeChar: CBCharacteristic?
    private var writeType: CBCharacteristicWriteType = .withoutResponse
    private var pendingServiceDiscoveries = 0

    private var poweredOnWaiters: [OneShot<Void>] = []
    private var connectOnce: OneShot<Void>?
    private var scanContinuation: AsyncStream<BLEAdapterCandidate>.Continuation?
    private var seenCandidates = Set<UUID>()

    private var incomingContinuation: AsyncStream<Data>.Continuation?
    private var _incoming: AsyncStream<Data>
    private let stateContinuation: AsyncStream<TransportState>.Continuation

    private struct WriteJob { var chunks: [Data]; let once: OneShot<Void> }
    private var writeJobs: [WriteJob] = []
    private var awaitingWriteAck = false

    public init(target: Target = .firstMatching, connectTimeout: Duration = .seconds(12)) {
        self.target = target
        self.connectTimeout = connectTimeout
        self._incoming = AsyncStream { $0.finish() }
        var sc: AsyncStream<TransportState>.Continuation!
        self.stateUpdates = AsyncStream(bufferingPolicy: .bufferingNewest(8)) { sc = $0 }
        self.stateContinuation = sc
        super.init()
        central = CBCentralManager(delegate: self, queue: queue,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    // MARK: Scanning (for the adapter picker UI)

    /// Streams plausible OBD adapters until the stream is cancelled or `duration` passes.
    public func scan(duration: Duration = .seconds(10)) -> AsyncStream<BLEAdapterCandidate> {
        AsyncStream { continuation in
            Task {
                do { try await self.waitForPoweredOn() } catch { continuation.finish(); return }
                self.queue.async {
                    self.seenCandidates.removeAll()
                    self.scanContinuation = continuation
                    self.central.scanForPeripherals(withServices: nil,
                                                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                }
                try? await Task.sleep(for: duration)
                self.queue.async { self.stopScan() }
            }
            continuation.onTermination = { [weak self] _ in
                self?.queue.async { self?.stopScan() }
            }
        }
    }

    // MARK: OBDTransport

    public func connect() async throws {
        await disconnect()
        try await waitForPoweredOn()
        stateContinuation.yield(.connecting)

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = OneShot<Void>(c)
            queue.async {
                var ic: AsyncStream<Data>.Continuation!
                self._incoming = AsyncStream(bufferingPolicy: .unbounded) { ic = $0 }
                self.incomingContinuation = ic
                self.connectOnce = once

                switch self.target {
                case .identifier(let uuid):
                    if let p = self.central.retrievePeripherals(withIdentifiers: [uuid]).first {
                        self.beginConnecting(p)
                    } else {
                        self.central.scanForPeripherals(withServices: nil)
                    }
                case .firstMatching:
                    self.central.scanForPeripherals(withServices: nil)
                }
            }
            let timeout = connectTimeout
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard once.isPending else { return }
                self?.queue.async {
                    self?.failConnect(TransportError.connectTimeout)
                }
            }
        }
        stateContinuation.yield(.connected)
    }

    public func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = OneShot<Void>(c)
            queue.async {
                guard let p = self.peripheral, p.state == .connected, self.writeChar != nil else {
                    once.resume(with: .failure(TransportError.notConnected)); return
                }
                let maxLen = max(20, p.maximumWriteValueLength(for: self.writeType))
                var chunks: [Data] = []
                var offset = 0
                while offset < data.count {
                    let end = min(offset + maxLen, data.count)
                    chunks.append(data.subdata(in: offset..<end))
                    offset = end
                }
                self.writeJobs.append(WriteJob(chunks: chunks, once: once))
                self.pumpWrites()
            }
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopScan()
                if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
                self.teardown(reason: nil)
                c.resume()
            }
        }
    }

    // MARK: Private helpers (on queue)

    private func waitForPoweredOn() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = OneShot<Void>(c)
            queue.async {
                switch self.central.state {
                case .poweredOn: once.resume(with: .success(()))
                case .unauthorized: once.resume(with: .failure(TransportError.bluetoothUnavailable("permission denied")))
                case .unsupported: once.resume(with: .failure(TransportError.bluetoothUnavailable("unsupported")))
                case .poweredOff: once.resume(with: .failure(TransportError.bluetoothUnavailable("powered off")))
                default: self.poweredOnWaiters.append(once)   // .unknown / .resetting: wait for update
                }
            }
        }
    }

    private func looksLikeAdapter(name: String?, advertisement: [String: Any]) -> Bool {
        let services = advertisement[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        if services.contains(where: { uuid in Self.knownPairs.contains { $0.service == uuid } }) { return true }
        let n = (name ?? advertisement[CBAdvertisementDataLocalNameKey] as? String ?? "").uppercased()
        return Self.nameHints.contains { n.contains($0) }
    }

    private func beginConnecting(_ p: CBPeripheral) {
        stopScanIfNotPicking()
        peripheral = p
        p.delegate = self
        central.connect(p, options: nil)
    }

    private func stopScanIfNotPicking() {
        if scanContinuation == nil, central.isScanning { central.stopScan() }
    }

    private func stopScan() {
        if central.isScanning, connectOnce == nil || peripheral != nil { central.stopScan() }
        scanContinuation?.finish()
        scanContinuation = nil
    }

    private func failConnect(_ error: Error) {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        if central.isScanning { central.stopScan() }
        connectOnce?.resume(with: .failure(error))
        connectOnce = nil
        teardown(reason: "\(error)")
    }

    private func teardown(reason: String?) {
        let wasConnected = peripheral != nil
        peripheral = nil
        notifyChar = nil
        writeChar = nil
        awaitingWriteAck = false
        let jobs = writeJobs
        writeJobs.removeAll()
        jobs.forEach { $0.once.resume(with: .failure(TransportError.notConnected)) }
        incomingContinuation?.finish()
        incomingContinuation = nil
        if wasConnected { stateContinuation.yield(.disconnected(reason: reason)) }
    }

    private func selectCharacteristics(_ services: [CBService]) -> (CBCharacteristic, CBCharacteristic)? {
        for pair in Self.knownPairs {
            guard let s = services.first(where: { $0.uuid == pair.service }),
                  let n = s.characteristics?.first(where: { $0.uuid == pair.notify && $0.properties.contains(.notify) }),
                  let w = s.characteristics?.first(where: { $0.uuid == pair.write &&
                      ($0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)) })
            else { continue }
            return (n, w)
        }
        for s in services where !Self.ignoredServices.contains(s.uuid) {
            let chars = s.characteristics ?? []
            if let n = chars.first(where: { $0.properties.contains(.notify) || $0.properties.contains(.indicate) }),
               let w = chars.first(where: { $0.properties.contains(.writeWithoutResponse) || $0.properties.contains(.write) }) {
                return (n, w)
            }
        }
        return nil
    }

    private func pumpWrites() {
        guard let p = peripheral, let w = writeChar else { return }
        while !writeJobs.isEmpty {
            if writeJobs[0].chunks.isEmpty {
                writeJobs.removeFirst().once.resume(with: .success(()))
                continue
            }
            if writeType == .withResponse {
                guard !awaitingWriteAck else { return }
                let chunk = writeJobs[0].chunks.removeFirst()
                awaitingWriteAck = true
                p.writeValue(chunk, for: w, type: .withResponse)
                return
            } else {
                guard p.canSendWriteWithoutResponse else { return } // resumed by peripheralIsReady
                let chunk = writeJobs[0].chunks.removeFirst()
                p.writeValue(chunk, for: w, type: .withoutResponse)
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLETransport: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            poweredOnWaiters.forEach { $0.resume(with: .success(())) }
            poweredOnWaiters.removeAll()
        case .poweredOff, .unauthorized, .unsupported:
            let err = TransportError.bluetoothUnavailable("state \(central.state.rawValue)")
            poweredOnWaiters.forEach { $0.resume(with: .failure(err)) }
            poweredOnWaiters.removeAll()
            if connectOnce != nil { failConnect(err) } else { teardown(reason: "Bluetooth turned off") }
        default:
            break
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let plausible = looksLikeAdapter(name: peripheral.name, advertisement: advertisementData)

        if let sc = scanContinuation, plausible, seenCandidates.insert(peripheral.identifier).inserted {
            sc.yield(BLEAdapterCandidate(id: peripheral.identifier,
                                         name: peripheral.name ?? "Unknown adapter",
                                         rssi: RSSI.intValue))
        }

        guard connectOnce != nil, self.peripheral == nil else { return }
        switch target {
        case .identifier(let uuid) where peripheral.identifier == uuid:
            beginConnecting(peripheral)
        case .firstMatching where plausible:
            beginConnecting(peripheral)
        default:
            break
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices(nil)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        failConnect(TransportError.connectionFailed(error?.localizedDescription ?? "unknown"))
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        if connectOnce != nil {
            failConnect(TransportError.connectionFailed(error?.localizedDescription ?? "disconnected during setup"))
        } else {
            teardown(reason: error?.localizedDescription ?? "adapter disconnected")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLETransport: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services, !services.isEmpty else {
            failConnect(TransportError.noUsableCharacteristics); return
        }
        pendingServiceDiscoveries = services.count
        services.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        pendingServiceDiscoveries -= 1
        guard pendingServiceDiscoveries == 0 else { return }
        guard let pair = selectCharacteristics(peripheral.services ?? []) else {
            failConnect(TransportError.noUsableCharacteristics); return
        }
        let (n, w) = pair
        notifyChar = n
        writeChar = w
        writeType = w.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.setNotifyValue(true, for: n)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic == notifyChar else { return }
        if let error {
            failConnect(TransportError.connectionFailed("notify: \(error.localizedDescription)"))
        } else {
            connectOnce?.resume(with: .success(()))
            connectOnce = nil
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic == notifyChar, error == nil, let value = characteristic.value, !value.isEmpty else { return }
        incomingContinuation?.yield(value)
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        awaitingWriteAck = false
        if let error, !writeJobs.isEmpty {
            writeJobs.removeFirst().once.resume(with: .failure(TransportError.writeFailed(error.localizedDescription)))
        }
        pumpWrites()
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pumpWrites()
    }
}
#endif
