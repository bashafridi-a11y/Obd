# Repository guide

This repository holds two independent projects:

* **OBDKit / OBD app** — `Sources/`, `Tests/`, `App/`, `project.yml`. See `README.md` and `docs/`.
* **GeoReel** — iOS GPS trip timelapse and auto-reel generator. Everything below is about GeoReel.

# GeoReel

Native iOS 17+ app (Swift 5.9+, SwiftUI, SwiftData). Records a trip with background GPS, renders
a map flyover timelapse, places the trip's photos/videos on the route, cuts them into a
beat-synced 1080×1920 60 fps reel, and writes TikTok / YouTube Shorts / Instagram Reels copy.

## Layout

| Path | What | Builds on |
|---|---|---|
| `GeoReel/Core/` | **GeoReelCore** SwiftPM target (`Package.swift`): `GeoCoordinate`, `RouteSample`, `GeoMath`, `RouteStatistics`, `RouteTimeline`, `PolylineSimplifier`, `GPX`, `SocialCaptionBundle`, `SimulatedTripGenerator`. Foundation only. | Linux + Apple |
| `GeoReel/App/` | `GeoReelApp` (entry), `AppState`, `PermissionsManager`, `Info.plist` | iOS |
| `GeoReel/Models/` | SwiftData `@Model`s: `TripSession`, `RoutePoint`, `TripMediaItem`; `GeoReelSchema` | iOS |
| `GeoReel/Services/Location/` | `LocationTrackingService` — background GPS, accuracy filter, live stats (Step 2) | iOS |
| `GeoReel/Services/Media/` | `MediaMatcherService` — `PHAsset` window query, GPS or route interpolation (Step 3) | iOS |
| `GeoReel/Services/MapRenderer/` | `MapTimelapseRenderer` — `MKMapSnapshotter` frames → `AVAssetWriter` (Step 4) | iOS |
| `GeoReel/Services/VideoEngine/` | `AutoVideoComposer` — vDSP onset detection, `AVMutableComposition` (Step 5) | iOS |
| `GeoReel/Services/SocialAI/` | `SocialMetadataGenerator` — `CLGeocoder`, LLM + offline templates (Step 6) | iOS |
| `GeoReel/UI/` | `RootView` now; `TripRecorderView`, `RouteTimelineView`, `ReelPreviewAndExportView` later | iOS |
| `GeoReelTests/Core/` | Pure-logic tests (SwiftPM and Xcode) | Linux + Apple |
| `GeoReelTests/AppTests/` | SwiftData / app tests, `@testable import GeoReel` (Xcode only; excluded in `Package.swift`) | iOS |
| `GeoReelTests/Fixtures/` | `MockTripFixture` (Trail Ridge Road: 50 fixes, 6 media, 15-min stop) + `TrailRidgeRoad.gpx` | — |
| `georeel.yml` | XcodeGen spec → `GeoReel.xcodeproj` (generated, git-ignored) | — |

Put any logic that does not need an Apple framework in `GeoReel/Core` so it is tested on Linux CI.
Apple-only conveniences inside Core go behind `#if canImport(CoreLocation)` etc.

## Commands

Pure logic (Linux or macOS, no Xcode project needed):

```bash
swift test --filter GeoReelTests
# After changing SimulatedTripGenerator, regenerate the committed GPX:
GEOREEL_WRITE_FIXTURES=1 swift test --filter GeoReelTests.MockTripFixtureTests
```

iOS app (macOS, Xcode 15.3+, `brew install xcodegen`):

```bash
tools/georeel_test.sh test      # xcodegen + build + all unit tests on the newest iPhone simulator
tools/georeel_test.sh build     # build only
```

What the script runs, if you want it by hand:

```bash
xcodegen generate --spec georeel.yml
xcrun simctl list devices available            # pick an iPhone, iOS 17+
xcodebuild -project GeoReel.xcodeproj -scheme GeoReel \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  -derivedDataPath build/GeoReel CODE_SIGNING_ALLOWED=NO test
# One test class / method:
xcodebuild ... test -only-testing:GeoReelTests/SwiftDataModelTests
xcodebuild ... test -only-testing:GeoReelTests/RouteTimelineTests/testInterpolatesBetweenFixes
```

Signing for a device: `export GEOREEL_TEAM_ID=<your Team ID>` before `xcodegen generate`.
Bundle id: `com.bashafridi.georeel.app`.

Simulated drive in the Simulator: boot it, run the app, then either
* Xcode → Debug → Simulate Location → add `GeoReelTests/Fixtures/TrailRidgeRoad.gpx`, or
* `xcrun simctl location booted start --speed=30 40.3772,-105.5217 40.4126,-105.7390 40.2522,-105.8233`
In DEBUG builds the trip list's wand button inserts the whole simulated trip into SwiftData.

CI (`.github/workflows/ci.yml`): the `linux` job runs `swift test` (GeoReelCore included); the
`georeel-ios` job runs `tools/georeel_test.sh test` on macOS and checks the built Info.plist.

## Info.plist (`GeoReel/App/Info.plist`, `GENERATE_INFOPLIST_FILE = NO`)

| Key | Why |
|---|---|
| `NSLocationWhenInUseUsageDescription` | Foreground route recording |
| `NSLocationAlwaysAndWhenInUseUsageDescription` | Recording with the screen off / app in background |
| `UIBackgroundModes` = [`location`] | Required for `allowsBackgroundLocationUpdates = true` |
| `NSPhotoLibraryUsageDescription` | Reading the trip's photos/videos (`PHAsset`) |
| `NSPhotoLibraryAddUsageDescription` | Saving the finished reel |
| `NSMicrophoneUsageDescription` | Optional voice-over |

Edit the file directly; never move these into XcodeGen `info:` (it would rewrite the file).

## Architecture rules

1. **Apple frameworks first**: CoreLocation, MapKit, Photos, AVFoundation, Accelerate, SwiftData,
   SoundAnalysis. Add a third-party dependency only with a written reason.
2. **No media work on the main actor.** Frame rendering, `AVAssetWriter`, composition building,
   audio analysis and exports run in actors / detached tasks; the UI gets progress via
   `AsyncStream`. Only SwiftUI state and `ModelContext.mainContext` live on `@MainActor`.
   SwiftData objects never cross actors: pass `PersistentIdentifier` or Core value types
   (`RouteSample`, `GeoCoordinate`) and use a `ModelActor` for background writes.
3. **Memory pressure with 4K/HDR iPhone footage**: never load whole videos or full-res images into
   memory. Use `AVAssetImageGenerator`/`PHImageManager` with a `targetSize` of the 1080×1920
   output, `AVAssetReader` with `alwaysCopiesSampleData = false`, `CVPixelBufferPool`s from the
   writer adaptor, `autoreleasepool` per frame, and back-pressure on
   `isReadyForMoreMediaData`. Watch `UIApplication.didReceiveMemoryWarningNotification` and drop
   thumbnail caches. Keep at most a few seconds of decoded frames alive.
4. **Output format**: 1080×1920, 60 fps (map timelapse may render at 30 and be retimed),
   H.264/HEVC in `.mp4`, written to `FileManager.default.temporaryDirectory`, cleaned up after
   export or save.
5. **Location**: `kCLLocationAccuracyBestForNavigation`, `allowsBackgroundLocationUpdates = true`,
   `pausesLocationUpdatesAutomatically = false`; drop fixes with `horizontalAccuracy < 0 || > 25`.
   Persist fixes in batches, not one save per fix.
6. **SwiftData**: to-many relationships are unordered — read routes via
   `TripSession.sortedRoutePoints` / `routeSamples` and media via `sortedMediaItems`. Cache
   aggregate stats on `TripSession` (`apply(_:)`) instead of recomputing in list views.
7. **Secrets**: LLM API tokens live in the Keychain only — never in `UserDefaults`, plists, logs or
   the repository. The offline template generator must always work without a network.
8. **Tests**: every Core change gets a Linux-runnable test; use `MockTripFixture` /
   `SimulatedTripGenerator` rather than ad-hoc coordinates. Keep generators deterministic.
