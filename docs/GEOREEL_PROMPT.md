# GeoReel — build prompt (v2)

> Paste everything below the line into a new session. Values marked **[decide]** are defaults I
> picked; change them before pasting if they don't match what you want.

---

## Context

Build **GeoReel**, a native iOS app that turns a recorded trip into a vertical social video:

1. Record a trip's route in the background (CoreLocation).
2. Find the photos and videos taken during the trip and place them on the route (Photos).
3. Render a map flyover of the route (MapKit snapshots, animated with Core Image).
4. Cut the map intro, photos and clips to the beats of a song the user imports (AVFoundation + Accelerate).
5. Write titles, captions and hashtags for TikTok, YouTube Shorts and Instagram Reels from the
   trip's places (MapKit geocoding + an LLM, with an offline fallback).

**Where it lives.** Repository `bashafridi-a11y/Obd`, next to the existing OBD app. GeoReel code
goes in `GeoReel/`, `GeoReelTests/`, `georeel.yml`; don't touch the OBD sources. Read `CLAUDE.md`
first. It documents the layout, the commands and the architecture rules, and it wins if it
conflicts with this prompt.

**Status.** Phase 1 and Step 1 are done: GeoReelCore (route math, GPX, simulated trip), the
SwiftData models, the app shell, the XcodeGen spec, the CI job and `CLAUDE.md`. Continue from Step 1b.

## Platform and toolchain

- Minimum iOS 17.0. Use iOS 18/26 APIs behind `if #available` only where noted.
- Swift 6 language mode with complete strict concurrency **[decide]**. SwiftUI, SwiftData.
- Apple frameworks only. A third-party dependency needs a one-line reason in the commit message.
- Build with XcodeGen (`georeel.yml`). The `.xcodeproj` is generated and git-ignored.

## How to verify (this session may run on Linux without Xcode)

- **Pure logic.** Put it in `GeoReel/Core` (the `GeoReelCore` SwiftPM target, Foundation only) and
  verify with `swift test --filter GeoReelTests`. It runs anywhere.
- **iOS code.** Verify through the `georeel-ios` GitHub Actions job (`tools/georeel_test.sh test` on
  macOS). If a Mac is attached to the session, run the script there instead.
- A step is done when both are green and its acceptance criteria below are covered by tests.
  Never report a step as compiled or passing without that evidence.
- Hide platform services behind protocols so services can be tested with fakes and fixtures:
  `LocationProvider`, `MediaLibrary`, `MapSnapshotProvider`, `Geocoder`, `CaptionModel`.

## Workflow

- Do the steps in order. Commit after each step on the session branch and push, then wait for CI
  before starting the next step.
- Don't open a pull request unless I ask.
- Ask me only for: the Apple Team ID (needed only for device builds), an LLM API key (it goes in
  the Keychain at runtime, never in the repository), or a choice that changes scope.
  Otherwise pick the default here and note it in the commit message.

## Output specification (the final reel)

| Property | Value |
|---|---|
| Size and frame rate | 1080×1920, 60 fps, constant frame rate |
| Video | H.264 High, about 16 Mbps, SDR Rec.709 **[decide: HDR export later]** |
| HDR sources | HLG and Dolby Vision clips are tone-mapped to SDR in the compositor |
| Audio | AAC, 48 kHz stereo, 256 kbps |
| Container | `.mp4`, written to `FileManager.default.temporaryDirectory` |
| Length | User picks 15, 30 or 60 s, or song length; default 30 s, maximum 90 s |
| Variants | With music, and without music (platforms often mute copyrighted audio) |
| Safe zones | No text in the bottom 20 % or the right 12 % (platform UI covers them) |
| Attribution | Apple Maps logo and legal text stay visible on every map frame |

Write the file with `AVAssetReader` and `AVAssetWriter` using explicit output settings. Don't use
`AVAssetExportSession` presets, which can't guarantee these settings.

## Steps

### Step 1b: Swift 6 migration and value-type groundwork
- Turn on Swift 6 mode for the app and GeoReelCore. Fix all diagnostics without
  `@unchecked Sendable` or `nonisolated(unsafe)` unless a comment justifies it.
- Add `TripStop` to Core. A notable stop is a dwell of at least 5 minutes within 75 m, with
  thresholds as parameters. Add stop detection with tests against `MockTripFixture` (it contains
  one 15-minute stop).
- **Accept when:** stop detection finds exactly the fixture's stop, and CI is green in Swift 6 mode.

### Step 2: Background GPS tracker (`LocationTrackingService`)
- Use `CLLocationUpdate.liveUpdates(.automotiveNavigation | .otherNavigation | .fitness)` (chosen
  per trip mode), held alive by `CLBackgroundActivitySession`. Ask for When-In-Use, then Always.
- Accuracy is `BestForNavigation` while driving; for walking and cycling use `.best` with a 5 m
  distance filter to save battery.
- The filter goes in Core and is tested with fixtures:
  - drop fixes where `horizontalAccuracy < 0` or `> 25` m
  - drop fixes older than 10 s
  - drop jumps that imply a speed over 85 m/s
  - then apply a 2D constant-velocity Kalman filter in local meters, with measurement noise taken
    from `horizontalAccuracy`
  - store the raw accepted fixes; the Kalman output is only for live display and statistics
- Live statistics come from Core's `RouteStatistics`: distance, elevation gain with 3 m
  hysteresis, average and maximum speed.
- Save fixes in batches of at most every 30 s or 50 fixes, through a `ModelActor`. Don't save once
  per fix.
- **Accept when:**
  - replaying a noisy version of the fixture (Gaussian noise plus 5 % outliers) gives a distance
    within 2 % of the clean route
  - outliers are rejected
  - a 30,000-fix replay saves in under 3 s in a test

### Step 3: Media sequencer (`MediaMatcherService`)
- Query `PHAsset` items whose `creationDate` falls between the trip's start and end, with a
  10-minute margin on each side. Include photos, videos and Live Photos (treated as photos).
- Handle limited library access (prompt with `presentLimitedLibraryPicker`) and iCloud-only
  assets (`isNetworkAccessAllowed`, with progress shown).
- Location rule: keep the asset's own GPS as its displayed coordinate when it has one.
  Otherwise interpolate it from the route at `creationDate` (`RouteTimeline.position(at:)`).
  Always store `routePointIndex`, the route index nearest in time, and order media by it.
- Show media as thumbnail annotations on a SwiftUI `Map` with the simplified `MapPolyline`
  (Douglas–Peucker at 10 m).
- **Accept when:** against a fake `MediaLibrary` built from the fixture's 6 captures:
  - all are placed, the 2 without GPS are interpolated onto the route
  - assets outside the window are excluded
  - ordering is stable
- Seed the Simulator with `xcrun simctl addmedia` using fixture JPEGs that carry GPS EXIF,
  for manual checks.

### Step 4: Map timelapse (`MapTimelapseRenderer`)
- Never render one `MKMapSnapshotter` snapshot per output frame. Pick one of two strategies:
  - **2D (default).** Take one high-resolution snapshot of the route's bounding box (up to
    4096 px, cached on disk). Animate a 1080×1920 crop window along the route with Core Image,
    eased so it moves at constant speed along `RouteTimeline.position(atDistanceFraction:)`.
    Draw the progressive glowing route and the media pins with Core Graphics on top.
  - **3D.** Take one `MKMapSnapshotter` keyframe every 0.5 s with `MKMapCamera` pitch and
    `MKStandardMapConfiguration(elevationStyle: .realistic)`, then interpolate between keyframes
    with crop, zoom and cross-dissolve.
- Write the output with `AVAssetWriter` and a `CVPixelBufferPool` at 60 fps. Respect
  `isReadyForMoreMediaData`, and use an `autoreleasepool` per frame.
- The renderer is an actor and reports progress through an `AsyncStream`.
- **Accept when:**
  - a 6 s intro renders on the CI simulator with the correct frame count, size and duration
    (read back with `AVAsset`)
  - peak memory stays under 250 MB (measured with `XCTMemoryMetric`)
  - the snapshot provider is faked in unit tests

### Step 5: Beat-synced composer (`AutoVideoComposer`)
- **Audio import.** Import with `.fileImporter([.audio])`. Copy the file into the app container
  inside `startAccessingSecurityScopedResource()`. Decode MP3, M4A and WAV with `AVAudioFile`.
- **Beat detection** goes in Core, takes plain `[Float]` input and is tested on Linux:
  - mono 22.05 kHz, 1024-point FFT, hop of 256 samples
  - spectral flux with log compression gives the onset-strength envelope
  - tempo from autocorrelation, 60–180 BPM
  - beat tracking by dynamic programming (Ellis 2007)
  - downbeat guess from accent strength
- **Cut plan** (Core, pure function):
  - input: beats, media list, target length
  - output: shots, each with `source`, `start`, `duration` and a transform plan
  - shots are at least 0.6 s and at most 3 s long; cuts snap to beats and prefer downbeats for
    video clips
  - the map intro takes the first 15–20 % of the reel (at most 6 s); an end card shows the map
    with stats
- **Rendering:** a custom `AVVideoCompositing` compositor (Core Image on Metal):
  - each instruction names its sources: a video track, a still photo as a `CIImage` loaded with
    `PHImageManager` at the output size, or the map clip
  - photos get a Ken Burns zoom and pan of 1.0→1.12 scale, aimed at the image centre or a
    detected face
  - video clips are aspect-filled to 9:16 and tone-mapped to SDR
  - a blank track drives the timing for photo-only segments
- **Audio mix:** music fades in over 0.5 s and out over 1.5 s. Original clip audio is ducked to
  20 % under the music, or kept at 100 % in the no-music variant.
- **Accept when:**
  - on synthetic click tracks at 90, 120 and 150 BPM, the detected tempo is within ±1 BPM and
    beats within ±20 ms
  - for the cut plan, the durations sum to the target length exactly and every cut is on a beat
    (property tests)
  - a 30 s reel from the fixture and synthetic clips exports with the specified settings, read
    back and checked
  - on a real device, the export takes under 90 s for 60 s of 4K source on an iPhone 13
    **[decide: target device]**, with peak memory under 500 MB

### Step 6: Social copy (`SocialMetadataGenerator`)
- **Places:**
  - reverse-geocode the start, the midpoint, notable stops (Step 1b) and the destination, at
    most 8 points, at most one request per second, cached by rounded coordinate
  - use MapKit's reverse-geocoding request where the SDK offers it, and `CLGeocoder` otherwise
  - record city, region, country, points of interest, highest elevation, distance and duration
- **Providers** behind one `CaptionModel` protocol, chosen in this order:
  1. **On-device:** Apple Foundation Models (iOS 26 on Apple Intelligence devices). It needs no
     key and no location data leaves the phone.
  2. **Cloud:** Claude or OpenAI with the user's own key from the Keychain, an endpoint and model
     the user sets, structured JSON output validated against a schema, a 20 s timeout and
     one retry.
  3. **Offline templates:** always available and deterministic.
- **Privacy:**
  - ask for explicit consent before any cloud call
  - offer a "hide start and end" option that removes the first and last 500 m of the route from
    the map and geocodes neither point
  - update the App Store privacy label notes in `CLAUDE.md`
- **Platform rules** go in a bundled `PlatformRules.json` so they can change without code:
  - TikTok: hook-first caption plus 3–5 hashtags (trend, niche and place)
  - YouTube Shorts: a title kept to 60 characters for search (YouTube's limit is 100), a
    keyword-rich description, `#Shorts` plus 2–4 hashtags
  - Instagram Reels: a micro-story caption, a location tag, and hashtags tiered into broad,
    niche and local (default 15, capped by the current platform limit, which you verify)
  - validate every output against these rules and repair or trim it before display
- **UI:** a one-tap Copy per platform (`PlatformCaption.copyText`), an editable text field, and
  regenerate.
- **Accept when:**
  - the offline templates pass the rule validation for the fixture trip
  - LLM output that breaks a rule (a title that's too long, a missing `#Shorts`) is repaired
  - a fake geocoder drives all tests, so there are no network calls in CI

## Non-functional rules (also in CLAUDE.md)
- No media decoding, rendering, audio analysis or export on the main actor. SwiftData objects
  never cross actors; pass `PersistentIdentifier` or Core value types instead.
- Memory: never load a whole video or a full-resolution image. Request images at the output size,
  respond to memory warnings, and keep at most a few seconds of decoded frames alive.
- Storage: one `RoutePoint` row per fix is fine up to about 30,000 fixes. Above that, switch to
  packed `Data` chunks of route samples per segment, behind the same `routeSamples` API.
- Secrets live only in the Keychain. Nothing personal (locations, captions, keys) goes in logs.

## Deliverable at the end of each step
A short report with:
- what changed, with file paths
- the test commands and their results: the Linux test count and a link to the CI run
- any **[decide]** defaults you applied
- known limits and the next step
