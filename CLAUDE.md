# Repository guide

This repository holds two independent projects:

* **OBDKit / OBD app** — `Sources/`, `Tests/`, `App/`, `project.yml`. See `README.md` and `docs/`.
* **GeoReel** — iOS GPS trip timelapse and auto-reel generator. Everything below is about GeoReel.

# GeoReel

Native iOS 17+ app (Swift 6 language mode with complete strict concurrency, SwiftUI, SwiftData;
the OBD targets stay in Swift 5 mode via `swiftLanguageModes` in `Package.swift`). Full build spec
and per-step acceptance criteria: `docs/GEOREEL_PROMPT.md`. Records a trip with background GPS, renders
a map flyover timelapse, places the trip's photos/videos on the route, cuts them into a
beat-synced 1080×1920 60 fps reel, and writes TikTok / YouTube Shorts / Instagram Reels copy.

## Layout

| Path | What | Builds on |
|---|---|---|
| `GeoReel/Core/` | **GeoReelCore** SwiftPM target (`Package.swift`): `GeoCoordinate`, `RouteSample`, `GeoMath`, `RouteStatistics`, `RouteTimeline`, `PolylineSimplifier`, `StopDetector`/`TripStop`, `ElevationProfile`, `GPX`, `SocialCaptionBundle`, `SimulatedTripGenerator`; `Tracking/`: `TripMode`, `LocationProvider`/`ReplayLocationProvider`, `FixFilter`, `KalmanFilter2D`, `LiveTripStatistics`, `TripRecordingPipeline` (pause/resume, innovation gate), `GPXTripImporter`; `Media/`: `MediaMatcher` (`MediaLibrary` protocol, `MediaAssetDescriptor`, `InMemoryMediaLibrary`), `RouteDisplay` (pause segments, elevation-banded map lines); `MapTimelapse/`: `WebMercator`, `MapTimelapsePlan` (snapshot framing, camera path, constant-speed reveal, pin pop-in — the whole flyover as per-frame geometry). `GPX` reads/writes waypoints and track segments. Foundation only. | Linux + Apple |
| `GeoReel/App/` | `GeoReelApp` (entry), `AppState`, `PermissionsManager`, `Info.plist` | iOS |
| `GeoReel/Models/` | SwiftData `@Model`s: `TripSession`, `RoutePoint`, `TripMediaItem`, `TripWaypoint`; `GeoReelSchema` | iOS |
| `GeoReel/Services/Location/` | `LiveLocationProvider` (`CLLocationUpdate.liveUpdates` + `CLBackgroundActivitySession`), `TripStore` (`@ModelActor` batch writer), `LocationTrackingService` (`@MainActor` façade publishing `TrackingSnapshot`s) | iOS |
| `GeoReel/Services/Import/` | `GPXImportService` — security-scoped read, parse/filter off-main, save via `TripStore` | iOS |
| `GeoReel/Services/Media/` | `PhotoKitMediaLibrary` (metadata-only `PHAsset` fetch), `MediaMatcherService` (match off-main, upsert via `TripStore.replaceMedia`), `MediaThumbnailLoader` (`PHCachingImageManager`, target-size only, iCloud progress, purge on memory warning) | iOS |
| `GeoReel/Services/MapRenderer/` | `MapSnapshotProviding` (`MapKitSnapshotProvider` at 2×, `DiskCachedSnapshotProvider` JPEG cache in Caches), `MapTimelapseRenderer` actor: one snapshot cropped per frame with Core Image + Core Graphics overlays → `AVAssetWriter`, progress as `AsyncThrowingStream<MapTimelapseEvent>` | iOS |
| `GeoReel/Services/VideoEngine/` | `AutoVideoComposer` — beat tracking + cut plan in Core, custom `AVVideoCompositing` compositor, `AVAssetWriter` export (Step 5) | iOS |
| `GeoReel/Services/SocialAI/` | `SocialMetadataGenerator` — MapKit/`CLGeocoder` reverse geocoding, Foundation Models / cloud LLM / offline templates (Step 6) | iOS |
| `GeoReel/UI/` | `RootView`, `TripRecorderView`, `RouteTimelineView` (elevation-coloured route, media pins, scrubbable elevation chart, media strip, limited-library picker), `AssetThumbnailView`, `FlyoverPreviewView` (render + play the map flyover); `ReelPreviewAndExportView` later | iOS |
| `GeoReelTests/Core/` | Pure-logic tests (SwiftPM and Xcode) | Linux + Apple |
| `GeoReelTests/AppTests/` | SwiftData / app tests, `@testable import GeoReel` (Xcode only; excluded in `Package.swift`) | iOS |
| `GeoReelTests/Fixtures/` | `MockTripFixture` (Trail Ridge Road: 50 fixes, 6 media, 15-min stop recorded as arrival + departure fixes) + `TrailRidgeRoad.gpx`; `NoisyTripFixture` (seeded 1 Hz version with GPS noise and 5 % outliers) | — |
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
In DEBUG builds the trip list's wand button inserts the whole simulated trip into SwiftData, and the
scheme environment variable `GEOREEL_REPLAY=1` makes the recorder replay that drive (5 fixes/s)
instead of using GPS.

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
4. **Output format**: 1080×1920, 60 fps CFR, H.264 High ~16 Mbps, SDR Rec.709 (HDR sources
   tone-mapped), AAC 48 kHz stereo, `.mp4` in `FileManager.default.temporaryDirectory`, cleaned up
   after export or save. Write with `AVAssetReader`/`AVAssetWriter` and explicit settings, not
   `AVAssetExportSession` presets. Keep Apple Maps attribution on map frames and text out of the
   platform UI safe zones (bottom 20 %, right 12 %).
5. **Location**: `CLLocationUpdate.liveUpdates` (car `.automotiveNavigation`, bike
   `.otherNavigation`, foot `.fitness`) kept alive by `CLBackgroundActivitySession`; on foot/bike
   fixes within 5 m of the last are dropped. `FixFilter` drops fixes with
   `horizontalAccuracy < 0 || > 25`, older than 10 s, out of order, or implying > 85 m/s (after
   allowing both fixes' accuracy), and re-anchors after 5 consecutive jumps. Store raw accepted
   fixes; the Kalman estimate is for display/stats only. Distance accumulates between Kalman
   estimates while moving, in steps ≥ `TripMode.distanceStepMeters` (tuned: +1 % on the noisy
   fixture across seeds). Persist in batches (≤ 30 s / 50 fixes) through `TripStore`, never one
   save per fix; create `TripStore` off the main actor (`TripStore.make`). After the cheap checks
   the pipeline rejects fixes more than 4σ from the Kalman prediction (`offTrack`; re-anchors after
   5 in a row) — this is what protects GPX imports, which carry no accuracy. Paused fixes are
   ignored (not rejections); pauses are stored on the trip and the gap adds no distance, moving
   time or climb. GPX imports replay through the same pipeline; `<trkseg>` gaps become pauses.
   Media matching (`MediaMatcher`): window = trip ± 10 min; the asset's own GPS if present (dropped
   as `farFromRoute` beyond 5 km), else the route position at `creationDate` — never interpolated
   across a pause (pinned to the fix before it); screenshots excluded; order by (route index,
   creation date, identifier). Store `routePointIndex` + `routeDistance` on every item.
   Map flyover (2D): one `MKMapSnapshotter` image of the padded route box at the output aspect,
   4096 px tall (cached on disk), never one snapshot per frame. The follow camera crops exactly
   1 snapshot px per output px (no upscaling). Apple's logo/legal corners of the snapshot are
   copied onto every frame just above the bottom 20 % safe zone.
6. **SwiftData**: to-many relationships are unordered — read routes via
   `TripSession.sortedRoutePoints` / `routeSamples` and media via `sortedMediaItems`. Cache
   aggregate stats on `TripSession` (`apply(_:)`) instead of recomputing in list views.
7. **Secrets**: LLM API tokens live in the Keychain only — never in `UserDefaults`, plists, logs or
   the repository. The offline template generator must always work without a network.
8. **Concurrency**: no `@unchecked Sendable` / `nonisolated(unsafe)` without a comment saying why it
   is safe. Bridge delegate callbacks into `@MainActor` types with `AsyncStream` (see
   `PermissionsManager`) rather than nonisolated delegate methods.
9. **Tests**: every Core change gets a Linux-runnable test; use `MockTripFixture` /
   `SimulatedTripGenerator` rather than ad-hoc coordinates. Keep generators deterministic.
