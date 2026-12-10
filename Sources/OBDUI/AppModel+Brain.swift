#if os(iOS)
import Foundation
import OBDKit

/// Vehicle brain: discovery, learn-mode captures, local fitting, AI analysis, accepting signals.
extension AppModel {
    static func activeBrainKey(_ profileID: String) -> String { "brain.active." + profileID }

    static func loadBrain(profileID: String, defaults: UserDefaults, store: BrainStore) -> VehicleBrain? {
        let key = defaults.string(forKey: activeBrainKey(profileID)) ?? VehicleBrain.key(vin: nil, profileID: profileID)
        return store.load(key: key)
    }

    /// The brain for the current car, created on first use.
    var workingBrain: VehicleBrain {
        if let brain { return brain }
        let id = settings.profileID
        let vin = vehicleInfo?.vin
        var b = VehicleBrain(key: VehicleBrain.key(vin: vin, profileID: id), vin: vin, profileID: id)
        if let v = baseProfile?.vehicle {
            b.vehicleDescription = [v.make, v.model, v.years, v.engine].compactMap { $0 }.joined(separator: " ")
        }
        return b
    }

    public var brainVehicleName: String {
        if let vin = brain?.vin ?? vehicleInfo?.vin {
            let d = VINDecoder.decode(vin)
            return [d.manufacturer, d.modelYear.map(String.init)].compactMap { $0 }.joined(separator: " ")
        }
        return brain?.vehicleDescription ?? baseProfile?.name ?? "This car"
    }

    public var brainMake: String? {
        (brain?.vin ?? vehicleInfo?.vin).flatMap { VINDecoder.decode($0).manufacturer } ?? baseProfile?.vehicle?.make
    }

    /// Saves the brain and puts what it learned into effect (gauges, polling) without a bus re-init.
    func commitBrain(_ b: VehicleBrain) {
        brain = b
        try? brainStore.save(b)
        defaults.set(b.key, forKey: Self.activeBrainKey(b.profileID))
        guard let p = profile else { return }
        specs = Dictionary(uniqueKeysWithValues: GaugeCatalog.specs(for: p).map { ($0.id, $0) })
        let pruned = layout.pruned(keeping: Set(specs.keys))
        if pruned != layout, !(pruned.pages.first ?? []).isEmpty { layout = pruned }
        if let session {
            Task {
                try? await session.updateSignals(p)
                self.restartPolling()
            }
        }
    }

    /// Asks the engine computer which standard PIDs it supports, and reads the VIN where it can.
    public func discoverVehicle() async {
        guard let session else { lastError = "Connect first"; return }
        let services = OBD2Services(session: session)
        await perform("Discovering this car") {
            var b = self.workingBrain
            if self.vehicleInfo?.vin == nil, let info = try? await services.vehicleInformation() {
                self.vehicleInfo = info
            }
            if let vin = self.vehicleInfo?.vin, b.vin == nil {
                // A VIN gives the car its own brain; keep what was learned before it was known.
                let vinKey = VehicleBrain.key(vin: vin, profileID: b.profileID)
                if let existing = self.brainStore.load(key: vinKey) { b = existing } else { b.key = vinKey; b.vin = vin }
            }
            let pids = try await services.supportedPIDs()
            guard !pids.isEmpty else {
                throw SessionError.unsupportedOperation("The engine computer did not list any supported PIDs.")
            }
            b.supportedPIDs = pids.sorted()
            b.discoveredAt = Date()
            self.commitBrain(b)
        }
    }

    /// Learn mode: one read of a candidate request; the reply is kept as evidence.
    @discardableResult
    public func captureLearn(_ request: VehicleBrain.LearnedRequest, references: [String: Double]) async -> VehicleBrain.Capture? {
        guard let session else { lastError = "Connect first"; return nil }
        var req = request.profileRequest
        req.pollMs = 0
        do {
            let m = try await session.learnRead(req, ecu: request.ecu)
            var b = workingBrain
            let c = VehicleBrain.Capture(requestID: request.id, data: m.data, references: references)
            b.captures.append(c)
            if b.captures.count > 600 { b.captures.removeFirst(b.captures.count - 600) }
            b.addNote("\(request.header.map { "ECU \($0)" } ?? "Engine computer") answers \(request.command) "
                      + "(\(m.data.count) data bytes)")
            brain = b
            try? brainStore.save(b)
            defaults.set(b.key, forKey: Self.activeBrainKey(b.profileID))
            return c
        } catch {
            lastError = "\(request.command): \(error)"
            return nil
        }
    }

    public func clearCaptures(for requestID: String) {
        guard var b = brain else { return }
        b.captures.removeAll { $0.requestID == requestID }
        commitBrain(b)
    }

    public func acceptLearned(_ signal: VehicleProfile.Signal, request: VehicleBrain.LearnedRequest, addToDashboard: Bool) {
        var b = workingBrain
        b.add(signal, to: request)
        commitBrain(b)
        if addToDashboard, !(layout.pages.first ?? []).contains(signal.id) { layout.toggle(signal.id) }
    }

    /// Keeps several signals of one request in a single save (e.g. every cell voltage of a pack).
    /// They go to the gauge list, not onto the dashboard.
    public func acceptLearned(_ signals: [VehicleProfile.Signal], request: VehicleBrain.LearnedRequest) {
        guard !signals.isEmpty else { return }
        var b = workingBrain
        for s in signals { b.add(s, to: request) }
        commitBrain(b)
    }

    public func forgetLearned(signalID: String) {
        guard var b = brain else { return }
        b.removeSignal(id: signalID)
        commitBrain(b)
    }

    public func forgetBrain() {
        guard let b = brain else { return }
        brainStore.delete(key: b.key)
        defaults.removeObject(forKey: Self.activeBrainKey(b.profileID))
        brain = nil
        commitBrainCleared()
    }

    private func commitBrainCleared() {
        guard let p = profile else { return }
        specs = Dictionary(uniqueKeysWithValues: GaugeCatalog.specs(for: p).map { ($0.id, $0) })
        if let session {
            Task {
                try? await session.updateSignals(p)
                self.restartPolling()
            }
        }
    }

    /// The AI step: Claude proposes signals; the app checks each against the captures.
    public func analyseWithAI(_ request: VehicleBrain.LearnedRequest, hints: [BrainCandidate.Hint])
        async throws -> (notes: String, results: [(proposal: BrainAI.Proposal, report: BrainValidator.Report)]) {
        let caps = brain?.captures(for: request.id) ?? []
        guard caps.count >= 3 else {
            throw SessionError.unsupportedOperation("Capture at least 3 replies first (ideally while the value changes).")
        }
        let keys = Set(caps.flatMap { $0.references.keys })
        var fits: [String: [SignalFitter.Candidate]] = [:]
        for k in keys {
            let samples = caps.compactMap { c in c.references[k].map { (c.data, $0) } }
            if case .found(let f) = SignalFitter.fit(samples) { fits[k] = f }
        }
        let prompt = BrainAI.prompt(vehicle: brainVehicleName, request: request, captures: caps,
                                    hints: hints, fitterResults: fits)
        let reply = try await ai.complete(BrainAI.requestBody(prompt: prompt))
        let answer = try BrainAI.parse(reply)
        return (answer.notes, BrainAI.validate(answer, captures: caps))
    }
}
#endif
