# Repository guide

This repository is **OBDKit / OBD app**: `Sources/`, `Tests/`, `App/`, `project.yml`. See `README.md`
and `docs/` for setup, architecture and the test-drive checklist.

GeoReel (the GPS trip reel app) moved to its own repository, `bashafridi-a11y/GeoReel`, with its
full history.

## Commands

```bash
swift test                      # OBDKit tests (Linux or macOS)
python3 tools/test_tools.py && python3 tools/test_emulator.py && python3 tools/test_importers.py
xcodegen generate               # OBD.xcodeproj (git-ignored), then build in Xcode
```
