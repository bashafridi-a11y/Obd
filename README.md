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

## Bundled community data

* **Community PID library**: manufacturer requests for about 550 vehicles, from OBDb (CC BY-SA 4.0),
  A Better Routeplanner's ev-obd-pids and MG-EV-OBD-PID (Apache-2.0). Open it under Diagnostics → Vehicle brain →
  Community library. Each request opens in learn mode, which reads it from your car and keeps only signals
  that check out. The OBDb conversions reproduce all 211,398 values in OBDb's own recorded test replies.
* **Trouble codes**: OBDex (CC0) gives titles, causes, symptoms and repair notes for 9,533 generic codes;
  dtc-database (MIT) gives manufacturer codes for 32 makes, looked up by your car's make.
* **VIN**: offline decoder, plus an optional online lookup with NHTSA vPIC.

Sources, licences and how to regenerate the data: [CREDITS.md](CREDITS.md).

## Trips and navigation

The **Trips** tab (phone) and **Trip** tab (CarPlay) record a drive: GPS track, distance,
moving/stopped time, stops (≥ 20 s), elevation gain/loss (5 m hysteresis against GPS noise),
fuel used (fuel-rate PID, injection quantity × rpm, or MAF), and manifold pressure / boost
on every track point. Trips save to Application Support/Trips and export as GPX (with the
engine data as extensions) or CSV. Recording continues in the background.

Navigation opens **Google Maps** (`comgooglemaps://`, or google.com/maps when the app is
not installed); on CarPlay it opens the Google Maps CarPlay app. A driving-task CarPlay app
cannot draw its own map: that needs Apple's CarPlay *navigation* entitlement. The recorded
track is drawn on the phone with MapKit, which needs no API key.

## Status

* Phase 1 and the Phase 2 core are implemented: the transport layer, ProtocolEngine, K-Line
  initializer, PIDParser, the diagnostic services, and the Python tooling.
* `swift build` / `swift test` pass on Linux (Swift 6.0.3) with zero warnings, 32 XCTests:
  * unit tests for the formula engine, parsers, ISO-TP, DTCs, clone profiling, the K-Line probe,
    and the OBD-II services;
  * end-to-end tests that run the real `ELM327SessionManager` over TCP against
    `tools/elm327_emulator.py`: Toyota K-Line on a v1.5 clone, the auto-probe on a genuine chip,
    a stripped v2.1 clone on CAN, the EV multi-frame path, and polling.
* CI (`.github/workflows/ci.yml`) also builds on macOS: the package tests, `TCPTransport` and
  `BLETransport`, `OBDUI` for iOS, and the full app from `project.yml`. All pass with no
  warnings in our code. Not yet run on a real phone or in the car.
* 21 Python tests pass (analyzer, formulas, emulator).
* The Toyota Mode 21 and EV DID byte positions in the bundled profiles are **unverified
  candidates**. Capture a session with `REF` values and confirm them with the analyzer.
* Phase 2b UI: dashboard (dial/bar/digital/graph gauges, pages, alarms, trip computer),
  diagnostics (DTCs, VIN, readiness, Mode 06), Raw Terminal with macros and the 1-click K-Line
  probe, CAN/K-Line sniffer, settings, and a CarPlay driving-task scene. The view logic lives in
  `OBDKit/Presentation` and is unit-tested (43 XCTests in total); the SwiftUI/CarPlay layer
  (`OBDUI`) is iOS-only.
* "Ask AI" mechanic assistant (phone only): explains trouble codes and answers questions with
  the live readings attached, using Claude with your own Anthropic API key (stored in the
  Keychain). See `docs/ARCHITECTURE.md` section 8.

## Building the app

Step-by-step for a new Mac: **[docs/MAC_SETUP.md](docs/MAC_SETUP.md)**.

```bash
brew install xcodegen
xcodegen generate          # creates OBD.xcodeproj from project.yml
open OBD.xcodeproj         # set your team and bundle id, run on a device
```

CarPlay needs the `com.apple.developer.carplay-driving-task` entitlement from Apple. Until Apple assigns
it, device builds sign with the empty `App/OBD.entitlements`; then set `CODE_SIGN_ENTITLEMENTS:
App/OBD-CarPlay.entitlements` in `project.yml` and re-run `xcodegen generate`. Test the car screen
in Xcode's CarPlay simulator (I/O → External Displays → CarPlay; *Device → CarPlay* in Xcode 27's Device Hub).
