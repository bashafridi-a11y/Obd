# OBDKit – Architecture

Clean-room iOS / CarPlay OBD-II diagnostics for ELM327 (genuine and clone) and STN adapters over
Wi-Fi (TCP) and BLE. It covers three vehicle families with one engine driven by JSON profiles:
Toyota K-Line M-OBD, standard OBD-II, and EV UDS.

## 1. Layering

```
┌──────────────────────────────────────────────────────────────────────────────┐
│ DashboardUI (Phase 2b)  SwiftUI gauges · Raw Terminal · Sniffer · DTC · Trip │
│                         CarPlay scene (CPListTemplate / CPTabBarTemplate)     │
├──────────────────────────────────────────────────────────────────────────────┤
│ Diagnostics             OBD2Services (supported PIDs, readiness, freeze frame,│
│                         VIN/CalID/CVN, Mode 06) · FuelEconomy · TripComputer │
│                         DataLogger (CSV) · DTCLibrary                         │
├──────────────────────────────────────────────────────────────────────────────┤
│ ProtocolEngine          ELM327SessionManager (state machine, bus lock,        │
│                         polling, keep-alive, recovery, DTC, Raw Terminal API) │
│                         AdapterProfiler (chip verification + clone quirks)    │
│                         ToyotaKLineInitializer (1-click K-Line auto-probe)    │
│                         ELMReply / FrameParser / ISOTPAssembler               │
│                         ResponseMatcher / DTCDecoder                          │
├──────────────────────────────────────────────────────────────────────────────┤
│ PIDParser               Formula: compiled expression evaluator for byte maths │
├──────────────────────────────────────────────────────────────────────────────┤
│ TransportLayer          OBDTransport ← TCPTransport (Network.framework)       │
│                                      ← BLETransport (CoreBluetooth)           │
│                         ELMCommandChannel: FIFO command queue, '>' framing,   │
│                         timeouts, safe resync, ATMA monitor, clone pacing     │
├──────────────────────────────────────────────────────────────────────────────┤
│ Model / Logging         VehicleProfile (Codable JSON) · TrafficLog (TX/RX)     │
└──────────────────────────────────────────────────────────────────────────────┘
```

```
Sources/OBDKit/
├── Transport/      OBDTransport.swift  TCPTransport.swift  BLETransport.swift  ELMCommandChannel.swift
├── Protocol/       ELM327SessionManager.swift  ToyotaKLineInitializer.swift  AdapterProfiler.swift
│                   ELMReply.swift (status, BusKind, FrameParser, ISOTPAssembler)
│                   DiagnosticDecoding.swift (NRC, ResponseMatcher, DTCDecoder)  SessionSupport.swift
├── PIDParser/      Formula.swift
├── Diagnostics/    OBD2Services.swift  FuelAndTrip.swift  DTCLibrary.swift
├── Model/          VehicleProfile.swift (+ ProfileStore, Hex)
├── Logging/        TrafficLog.swift
└── Resources/Profiles/
    ├── schema/vehicle-profile.schema.json
    ├── toyota-lc100-1hdfte-mobd.json  generic-obd2.json  generic-ev-uds-bms.json
    └── dtc/generic-sae.json
tools/              obd_log_analyzer.py  obdformula.py  elm327_emulator.py  test_*.py
Tests/OBDKitTests/  XCTest suites (formula vectors shared with the Python tests)
```

## 2. Transport layer

* **`OBDTransport`** is just a byte pipe: `connect`, `write`, `incoming: AsyncStream<Data>`, `stateUpdates`.
* **`TCPTransport`** uses `NWConnection` with TCP_NODELAY, keep-alive and `requiredInterfaceType = .wifi`
  (the adapter's AP has no internet, and iOS would otherwise prefer cellular). It fails fast on
  `.waiting` (connection refused) instead of hanging.
* **`BLETransport`** scans (picker stream or first match), connects, discovers *all* services, and
  picks the UART pair: known UUIDs first (FFF0/FFF1/FFF2, FFE0/FFE1, 18F0/2AF0/2AF1, E7810A71…),
  then any service with notify + write. Writes are chunked to `maximumWriteValueLength`, use
  write-without-response with `canSendWriteWithoutResponse` back-pressure, or with-response and ack
  sequencing.
* **`ELMCommandChannel`** (actor) is the single funnel to the adapter:
  * FIFO mutex: one command in flight (the ELM327 is half-duplex).
  * Reply = everything up to `>`. It handles replies that arrive before the waiter is installed,
    strips NUL bytes (clone quirk), removes echo when a clone ignores `ATE0`.
  * Timeout recovery never sends a bare CR, because an idle ELM repeats the last command on CR and
    that could re-send a DTC clear. It waits passively first, then sends `ATI` (harmless when idle,
    interrupts when busy) and drains prompts.
  * Monitor mode (`ATMA`, `ATMR`, `STM`) streams lines for the sniffer and holds the lock until stopped.
  * Clone pacing: `minCommandGap` + `extraTimeout` from `AdapterQuirks`.

## 3. Adapter verification and clone support

`AdapterProfiler` runs right after `ATZ`, before any profile configuration, and ends with `ATD`.

| Step | Purpose |
|---|---|
| `ATI`, `AT@1` | banner + device string (clones print anything, so this is a hint only) |
| `STI`, `STDI` | STN detection (OBDLink etc.) |
| one probe per feature | `ATIB96 ATIIA33 ATKW0 ATSW92 ATWM… ATCRA ATCF7E8 ATFCSH7E0 ATFCSD300000 ATFCSM0 ATCAF1 ATAT1 ATS0 ATH1 ATPC ATDPN ATRV` → `?` = unsupported |

Classification: **STN** · **full ELM-compatible** (all core commands work; includes "v1.5"
PIC18F25K80 boards. ELM Electronics never released a v1.5, so that banner means clone firmware,
usually with a complete v1.4b-class command set) · **stripped clone** (core commands missing,
typically cheap "v2.1") · **unknown**. Software cannot read the silicon; the chip label is inferred
from behaviour.

Fallbacks (`ELM327SessionManager.run` → `substitute`):

| Missing on adapter | What OBDKit does |
|---|---|
| `ATCRA` | use `ATCF`+`ATCM`; if those are missing too, filter replies by CAN id in software (physical addressing already limits replies to one ECU) |
| `ATFCSH/SD/SM` | rely on the ELM's automatic flow control (fine for 7E0–7E7 / 7E8–7EF pairs) |
| `ATIB96` | skip 9600-baud attempts and warn: 9600-baud Toyota M-OBD ECUs need an adapter that supports it |
| `ATKW0` | skip; ECUs with non-standard key bytes will then fail init (reported) |
| `ATSI` / `ATFI` | implicit init on the first request (`BUS INIT: …` parsed from the reply) |
| `ATSW` / `ATWM` | app-side heartbeat only (the default anyway) |
| `ATS0`, `ATAT`, `ATPC` | skip; the parser handles spaces on/off |
| `ATE0` ignored | echo line removed by the channel |
| NUL bytes, slow `ATZ` | stripped; reset retried with a 6 s timeout |
| `?` at runtime for a command that passed the probe | feature marked unsupported on the fly, fallback applied |

## 4. Protocol engine state machine

```
disconnected
  └─ connectingTransport ───────── TCP / BLE up, channel started
      └─ resettingAdapter ──────── ATZ (retry once with longer timeout)
          └─ configuringAdapter ── AdapterProfiler → quirks → profile.adapter.commands
              └─ initializingBus ─ [learned variant] → [last winner] → profile variants
                  │                 each: setup → busInit (ATSI/ATFI) → ATKW → postInit → probe
                  │                 failure: ATPC, next variant
                  │                 all failed + toyota_mobd: ToyotaKLineInitializer matrix
                  └─ ready ⇄ polling
                         ├─ keep-alive heartbeat (idle ≥ idleThresholdMs → 3E 01)
                         └─ recovering(n) ── backoff → reconnect transport if dropped → re-init
                                └─ failed
```

* **Bus lock**: polls, keep-alive, DTC, Raw Terminal and `query()` share one FIFO lock, so an
  `ATSH` and its request are never split.
* **Header cache**: `ELMSettings` mirrors every AT command that goes out (including Raw Terminal
  input), so `ATSH/ATCRA/ATFC*` are only sent when they change. The poll scheduler prefers due
  requests on the ECU already selected.
* **Request cycle**: select ECU → send → frame parse → ISO-TP → match SID+0x40 and echo → NRC
  handling (`78` pending / `21` busy → retry, `7E/7F` → reopen ECU session, `11/12/31` on a
  never-answered request → drop it from polling instead of re-initialising the bus).
* **Recovery**: link-loss errors or `maxConsecutiveFailures` → backoff from the profile.

### Toyota 1HD-FTE K-Line

The engine never sends `01 00` on `toyota_mobd`. Variants come from the profile; if all fail, the
**auto-probe** runs (also available as a 1-click button via `runKLineAutoProbe(progress:)`):

```
for protocol in 4, 3, 5
  for baud in 96, 10                 (96 skipped when ATIB96 is missing)
    for address in 13, 10, 01        (fast init: once per header instead)
      ATPC ATSP ATIB ATIIA ATKW0 ATSW00 ATSTFF ATSH
      ATSI|ATFI → BUS INIT: ...OK  |  ...ERROR → wait W5 (400 ms), next address
      ATKW      → KW1/KW2 logged (ISO 9141 / KWP2000 / non-standard)
      for header in 81 13 F1, 82 13 F0, 68 6A F1:  ATSH h; 21 01 → 61 01 ? LOCK
```

One bus init serves all headers. The winner becomes a learned variant that is tried first on the
next connect. Keep-alive: `3E 01` whenever the bus has been idle for 1.5 s (P3max is 5 s), with
`ATSW 00` so the ELM sends no wakeups of its own. The alternative `adapter` mode uses
`ATWM 81 13 F1 3E` + `ATSW 4B` (75 × 20 ms = 1.5 s).

### EV UDS multi-frame

`ATSP6`, `ATH1`, `ATCAF1`, `ATS0`; per-ECU `ATSH 7E4`, `ATCRA 7EC`, `ATFCSH 7E4`, `ATFCSD 30 00 00`,
`ATFCSM 1` (each sent only when it changes, with fallbacks on clones). The adapter sends flow control.
`ISOTPAssembler` reassembles FF (`1x`) and CF (`2x`) frames per CAN id, checks sequence numbers, and
also handles the `ATH0` "`LEN` / `n:`" format. `22 DID` replies are matched on `62 DID`.

## 5. Profile schema (summary)

See `Resources/Profiles/schema/vehicle-profile.schema.json` (draft 2020-12; all bundled profiles validate).

| Key | Meaning |
|---|---|
| `family` | `toyota_mobd` · `obd2` · `uds_ev` |
| `adapter.reset/commands` | ATZ + base config (`optional: true` tolerates clones) |
| `connection.variants[]` | `protocol`, `setup[]`, `busInit` (ATSI/ATFI), `postInit[]`, `probe` |
| `kLineProbe` | protocols, baudRates, initAddresses, headers, probeRequest/expectResponse, timings |
| `keepAlive` | `app` (idle-triggered request) or `adapter` (ATWM/ATSW) |
| `ecus[]` | `header`, `receiveFilter`, `flowControl`, `session` (e.g. `10 03`) |
| `requests[]` | `command`, `echoBytes`, `pollMs`, `signals[]` with `formula`, `unit`, `min/max`, `verified` |
| `derived[]` | formulas over `{signal_id}` (e.g. HV power = V×I) |
| `dtc.read/readPending/clear` | alternatives per ECU, with formats `obd03 kwp13 kwp18 uds19 ack` |

Formula language: `A..Z`, `[n]`, `{id}`, `+ - * / % & | ^ << >> ~`,
`u16 s16 u16le s16le u24 u32 s32` (byte index), `s8 s16v bit bits min max abs pow round floor ceil sqrt`.

## 6. Phase 1 tools

| Tool | What it does |
|---|---|
| Raw Terminal API | `sendRaw`, `frames(of:)`, `startMonitor/stopMonitor` (ATMA), `runKLineAutoProbe(progress:)`, `TrafficLog.subscribe/exportText` |
| `tools/obd_log_analyzer.py analyze` | per request: byte classes (const/counter/flags/analog), bit toggles, BE/LE 16-bit detection from wrap correlation, signed hints, REF-based least-squares scale/offset fit snapped to "nice" formulas |
| `… decode -p profile.json` | runs a profile's formulas over a capture before it goes into the app |
| `tools/elm327_emulator.py` | TCP emulator: genuine / v1.5 / stripped v2.1 / STN × Toyota K-Line / CAN OBD-II / EV |

Log format (`TrafficLog.exportText`): `ISO8601 TX|RX|REF|NOTE|EV text`. Add `REF name=value`
lines (read off the dash, a multimeter, or a scan tool) so the analyzer can fit formulas.

## 7. Feature parity with commercial OBD apps (clean-room)

These are functions that apps like OBD Fusion offer, rebuilt from public standards (SAE J1979/J2012,
ISO 14229/14230/15765). None of their code, PID packs or assets are used. Manufacturer-enhanced
PIDs come from your own JSON profiles.

| Capability | Status |
|---|---|
| Wi-Fi + BLE ELM327/STN, genuine and clones | ✅ engine |
| Protocol auto-detect (ATSP0) + manual protocols | ✅ |
| Live data: Mode 01 (28 standard PIDs), custom/enhanced PIDs via JSON + formulas | ✅ |
| Supported-PID discovery (00/20/40… bitmap chain) | ✅ `OBD2Services.supportedPIDs` |
| Read/clear DTCs (03/07/04, KWP 13/18/14, UDS 19/14) + descriptions | ✅ DTC library is a starter subset; add tables as JSON |
| Freeze frame (Mode 02) + triggering DTC | ✅ |
| I/M readiness monitors (spark and compression) | ✅ |
| Mode 06 on-board test results | ✅ CAN; partial unit/scaling table |
| Vehicle info: VIN, calibration IDs, CVN, ECU names (Mode 09) | ✅ |
| Fuel economy (fuel-rate PID, diesel injection volume, MAF+λ), trip computer, cost | ✅ |
| Data logging → CSV export | ✅ `DataLogger` |
| Multi-ECU / manufacturer modes (Toyota 21, UDS 22) | ✅ |
| Raw terminal (history, macros, decoded frames), bus sniffer, protocol logs | ✅ `TerminalView`, `SnifferView` |
| Dashboards (dial/bar/digital/graph gauges, pages, alarms), unit systems | ✅ `DashboardView` |
| CarPlay read-out (live values, DTC read, alarms) | ✅ `CarPlaySceneDelegate` (needs Apple entitlement) |
| Performance timing (0–100 km/h), graph playback | ⏳ Phase 3 |

## 8. UI layer (Phase 2b) and CarPlay

The UI is split so most of it is testable without a Mac:

* `Sources/OBDKit/Presentation/` (platform-neutral, unit-tested on Linux):
  `GaugeSpec`/`GaugeCatalog` (gauges from profile signals, default ranges and alarm thresholds),
  `DashboardLayout` (pages, order, style overrides; Codable, saved per profile), `DashboardState`
  (smoothing, min/max, sparkline history, staleness, alarm raise/clear), `PollPlanner` (dashboard
  signals → requests, following derived-signal formulas), `DisplayUnitConverter` (metric / US / UK),
  `TerminalState` (transcript, history recall, disruptive-command check, macros), `SnifferState`
  (ATMA lines → one row per CAN id or K-Line header, changed bytes, change counts, rate).
* `Sources/OBDUI/` (iOS only): `AppModel` (`@MainActor ObservableObject`, shared by phone and car,
  coalesces samples to ~10 Hz), SwiftUI views (Dashboard, Diagnostics, Terminal + K-Line probe,
  Sniffer, Settings) and `CarPlaySceneDelegate`.
* `App/` + `project.yml`: the iOS app target (`xcodegen generate`).

CarPlay only allows Apple's templates, and driving-task apps only list, grid, information, tab bar,
alert and action sheet. The car screen gets a tab bar: **Live** (`CPListTemplate`: one row per gauge
with a rendered mini-dial image and the value, refreshed once a second, plus economy, connect/disconnect
and **Choose gauges**) and **Codes**
(`CPListTemplate`, read DTCs). Gauge alarms show as `CPAlertTemplate`, at most once a minute per
signal. The CarPlay gauges are customisable: `DashboardLayout.carPlay` holds up to 8 signal ids
(empty = follow the first dashboard page). They are chosen and reordered on the phone (Settings →
CarPlay gauges) or shown/hidden on CarPlay itself, and CarPlay-only gauges are polled too.
Clearing codes, the terminal and the sniffer stay on the phone. The entitlement
`com.apple.developer.carplay-driving-task` has to be requested from Apple. Until it is granted the app is
signed with the empty `App/OBD.entitlements`; afterwards point `CODE_SIGN_ENTITLEMENTS` in `project.yml`
at `App/OBD-CarPlay.entitlements`.

### AI mechanic assistant ("Ask AI")

On the phone only, never on CarPlay. `Sources/OBDKit/AI/` (unit-tested) builds raw Messages API
requests (Swift has no official SDK): model `claude-opus-5-5`, `anthropic-version: 2026-10-21`,
effort `medium`, adaptive thinking (the default; it can't be disabled on this model), top-level
`cache_control` so follow-up questions reuse the cached conversation, and `fallbacks: "default"`
(beta `server-side-fallback-2026-07-01`) so a classifier decline is retried on another model.
Each question is sent with a `MechanicSnapshot`: readings in the user's units with min/max,
warning thresholds and an "unverified decoding" flag, stored and pending DTCs, recent warnings and
the owner's notes. The VIN is sent only when the user turns that on. The conversation is
append-only and returns assistant content unchanged, thinking blocks included. `OBDUI/AIAssistant.swift`
stores the user's own API key in the Keychain and makes the request. The assistant only reads; it
has no way to send commands to the car.

## 9. App integration notes

* Info.plist: `NSLocalNetworkUsageDescription`, `NSBluetoothAlwaysUsageDescription`,
  `UIBackgroundModes: bluetooth-central` (if logging continues in the background).
* `AppModel` consumes `stateUpdates()` and `samples()`. Both are multicast, so the dashboard,
  `DataLogger` and CarPlay can all subscribe.
* All Toyota Mode 21 and EV DID signal positions in the bundled profiles are **candidates**
  (`verified: false`). Confirm them on the real vehicle with the analyzer before relying on them.
