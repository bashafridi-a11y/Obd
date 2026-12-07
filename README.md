# OBDKit

Swift package (iOS 16+ / macOS 13+) for ELM327 / STN OBD-II diagnostics over Wi-Fi and BLE.
It works with genuine adapters and with clones (full-featured "v1.5" PIC18F25K80 boards as well as
stripped "v2.1"). Supported vehicles:

* **Toyota K-Line M-OBD** (Land Cruiser 100 1HD-FTE): 5-baud and fast init, 9600-baud K-Line,
  1-click auto-probe across protocols, addresses and headers, key-byte capture, Mode 21 blocks,
  KWP DTCs, and a P3 keep-alive heartbeat.
* **Standard OBD-II**: auto-search, Mode 01/02/03/04/06/07/09, readiness, VIN, fuel economy.
* **EVs over UDS**: per-ECU header switching, `22 DID`, ISO-TP multi-frame, derived signals (kW).

Vehicles, init sequences and PID formulas are JSON profiles, so adding a car needs no recompile.
See **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)**.

## Quick start (Swift)

```swift
import OBDKit

let profile = ProfileStore.bundledProfiles().first { $0.id == "toyota-lc100-1hdfte-mobd" }!
let session = try ELM327SessionManager(transport: TCPTransport(host: "192.168.0.10", port: 35000),
                                       profile: profile)
let report = try await session.connect()          // profiles adapter, runs K-Line init/probe
print(report.adapter.summary, report.keyBytes ?? "")

Task { for await s in await session.samples() { print(s.name, s.formatted, s.verified ? "" : "(unverified)") } }
await session.startPolling()

// Raw terminal and 1-click probe
let reply = try await session.sendRaw("ATRV")
let probe = try await session.runKLineAutoProbe { event in print(event) }
```

## Phase 1 tools (Python 3, standard library only)

```bash
# Emulated adapter + car for testing the app without a vehicle
python3 tools/elm327_emulator.py --chip v15 --vehicle toyota      # or --chip v21|genuine|stn, --vehicle obd2|ev

# Reverse-engineer a capture (exported from TrafficLog, or a pasted terminal transcript)
python3 tools/obd_log_analyzer.py analyze capture.log
python3 tools/obd_log_analyzer.py decode capture.log -p Sources/OBDKit/Resources/Profiles/generic-ev-uds-bms.json
python3 tools/obd_log_analyzer.py synth demo.log                   # synthetic log with known formulas

# Tests
python3 tools/test_tools.py && python3 tools/test_emulator.py
swift test                                                         # on macOS
```

## Status

* Phase 1 and the Phase 2 core are implemented: the transport layer, ProtocolEngine, K-Line
  initializer, PIDParser, the diagnostic services, and the Python tooling.
* The Python tooling is tested here: 21 tests, including end-to-end runs against the emulator.
* The Swift sources and XCTest suites were written without a Swift compiler available. Run
  `swift build && swift test` on a Mac first and expect a few compile fixes.
* The Toyota Mode 21 and EV DID byte positions in the bundled profiles are **unverified
  candidates**. Capture a session with `REF` values and confirm them with the analyzer.
* Next: Phase 2b DashboardUI (SwiftUI gauges, Raw Terminal/Sniffer views) and CarPlay templates.
