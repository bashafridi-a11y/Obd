#!/usr/bin/env bash
# Generate GeoReel.xcodeproj, then build and unit-test GeoReel on the newest available iPhone
# simulator. macOS + Xcode 15.3+ + xcodegen. Usage: tools/georeel_test.sh [build|test]  (default test)
set -euo pipefail
cd "$(dirname "$0")/.."
action="${1:-test}"

xcodegen generate --spec georeel.yml --quiet

udid="${GEOREEL_SIM_UDID:-$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
phones = [(runtime, d) for runtime, ds in devices.items() if ".iOS-" in runtime
          for d in ds if d["name"].startswith("iPhone")]
if not phones:
    sys.exit("no available iPhone simulator")
version = lambda r: [int(p) for p in r.rsplit("iOS-", 1)[1].split("-")]
print(max(phones, key=lambda p: version(p[0]))[1]["udid"])
')}"
echo "Simulator: $udid"

mkdir -p build
log=build/georeel-xcodebuild.log
status=0
xcodebuild -project GeoReel.xcodeproj -scheme GeoReel \
  -destination "id=$udid" -derivedDataPath build/GeoReel \
  -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO \
  "$action" > "$log" 2>&1 || status=$?
grep -E "error:|Test Case .*(passed|failed)|Executed [0-9]+ test|\*\* (BUILD|TEST) " "$log" | sort -u | tail -n 80 || true
echo "xcodebuild $action exit status: $status (full log: $log)"
exit "$status"
