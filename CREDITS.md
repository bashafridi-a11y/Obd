# Data sources and licences

The app's own code is not covered by the licences below. They apply to the data files listed,
which are kept apart from the code. The full licence texts ship inside the app
(`Sources/OBDKit/Resources/Community/licenses/`) and can be read in the app under
Diagnostics → Data sources & licences.

> **Personal build.** This app includes WiCAN data under the GPL-3.0. That is fine for your own use. Before giving
> the app to anyone else, either publish the whole app's source under the GPL, or re-run
> `tools/import_community.py` without `--wican`. That removes every `wican-` vehicle.

## Bundled data

| Data in the app | Source | Licence | What was changed |
|---|---|---|---|
| `Resources/Community/` entries with `"source": "OBDb …"` (about 530 vehicles) | [OBDb](https://github.com/OBDb), the `signalsets/v3/default.json` of each vehicle repository. © OBDb contributors | [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) | Converted by `tools/import_community.py` from bit-field definitions to OBDKit formulas. Left out: debug scans, enumerations, and requests that need a diagnostic session or CAN extended addressing. The converted files are CC BY-SA 4.0 too. |
| `Resources/Community/` entries with `"source": "iternio/ev-obd-pids …"` | [iternio/ev-obd-pids](https://github.com/iternio/ev-obd-pids) (A Better Routeplanner and contributors) | Apache-2.0 | Equations rewritten in the OBDKit formula grammar; entries the grammar cannot express were left out. |
| `Resources/Community/` entries with `"source": "peternixon/MG-EV-OBD-PID …"` | [peternixon/MG-EV-OBD-PID](https://github.com/peternixon/MG-EV-OBD-PID) | Apache-2.0 | Torque CSV rows converted to OBDKit formulas. |
| `Resources/Community/` entries with id `wican-…` (about 80 vehicles) | [meatpiHQ/wican-fw](https://github.com/meatpiHQ/wican-fw) `vehicle_profiles.json` | **GPL-3.0** | Converted to OBDKit formulas. WiCAN numbers raw CAN-frame bytes, so frame header bytes were removed. Checked against OBDb's recorded Leaf and Ioniq 5 replies: 46 shared signals agree exactly. |
| `Resources/Profiles/dtc/generic-obdex.json`, `Resources/DTCDetails/obdex.json` | [OBDex](https://github.com/foerbsnavi/OBDex) | CC0-1.0 | English text only; reduced to the fields the app shows. |
| `Resources/Profiles/dtc/make-*.json` | [dtc-database](https://github.com/Wal33D/dtc-database) © 2024 Wal33D (Waleed Judah) | MIT | Manufacturer rows split into one file per make. |
| `Resources/Profiles/dtc/generic-mytrile.json` | [obd-trouble-codes](https://github.com/mytrile/obd-trouble-codes) © 2014 Dimitar Kostov | MIT | CSV converted to JSON. |

OBDb asks anyone shipping a product with its data to contact them before launch
(support@clutch.engineering) and to credit it as described at https://github.com/OBDb.

## Used online, on request

* **NHTSA vPIC** (https://vpic.nhtsa.dot.gov/api/): US government data. The VIN screen sends a VIN to it
  only when the user taps "Look up online".

## Used as reference only (not copied into the app)

* **FreeSSM** (Comer352L/FreeSSM),
  **HondaDiagnosticSuite**, **obd_brz_gauge**, **OBD2_K-line_Reader** (muki01): GPL-3.0. Not embedded,
  because GPL code or data would bind the whole app to the GPL.
* **tronikos/elm327_obdii** (Apache-2.0): its OBDb `fmt` evaluator confirmed the bit-numbering rules
  that the importer uses. No code copied.
* **loryanstrant/BYD-PID-list**, **ConnorHowell/vag-uds-ids**: no licence given. Facts only, no copied tables.
* **openvehicles/OVMS3**, **mercedes-benz/odxtools**: code libraries with no ready-made PID tables to import.

## Regenerating

```sh
# OBDb: one default.json per vehicle repo, saved as <Repo-Name>.json
python3 tools/import_community.py --obdb DIR --obdb-tests OBDB_REPO_CLONES... \
    --abrp ev-obd-pids/ --torque-csv MG-EV-OBD-PID/extendedpids \
    --wican wican-fw/vehicle_profiles.json \
    --fixtures-out Tests/OBDKitTests/Fixtures/obdb-cases.json --out Sources/OBDKit/Resources/Community
python3 tools/import_dtc.py --obdex OBDex/ --dtcdb dtc-database/data/dtc_codes.db \
    --mytrile obd-trouble-codes/obd-trouble-codes.csv --out Sources/OBDKit/Resources
```

`--obdb-tests` runs every recorded reply in the given OBDb repos through the converted formulas.
The current data reproduces all 211,398 values recorded for the Prius, RAV4 Hybrid, Leaf and Ioniq 5.
