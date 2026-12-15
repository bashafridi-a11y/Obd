import XCTest
import AVFoundation
import CoreGraphics
import Darwin
import GeoReelCore
@testable import GeoReel

/// A snapshot provider that never touches MapKit: a gradient with a dark "logo" corner, plus a
/// call counter.
private final class FakeSnapshotProvider: MapSnapshotProviding, @unchecked Sendable {
    // @unchecked: `calls` is only touched under `lock`.
    private let lock = NSLock()
    private var calls = 0

    var callCount: Int { lock.withLock { calls } }

    func snapshot(for spec: MapSnapshotSpec, style: MapTimelapseStyle) async throws -> CGImage {
        lock.withLock { calls += 1 }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: spec.pixelWidth, height: spec.pixelHeight, bitsPerComponent: 8,
                                bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        let gradient = CGGradient(colorsSpace: space, colors: [CGColor(red: 0.2, green: 0.5, blue: 0.3, alpha: 1),
                                                                CGColor(red: 0.8, green: 0.85, blue: 0.9, alpha: 1)] as CFArray,
                                  locations: [0, 1])!
        context.drawLinearGradient(gradient, start: .zero,
                                   end: CGPoint(x: spec.pixelWidth, y: spec.pixelHeight), options: [])
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 60))      // bottom-left in CG = the logo corner
        return context.makeImage()!
    }
}

final class MapTimelapseRendererTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory.appending(path: "MapTimelapseTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    private func makePlan(duration: TimeInterval = 6) throws -> MapTimelapsePlan {
        let trip = MockTripFixture.trip
        let pins = MediaMatcher().match(trip.media.map(MediaAssetDescriptor.init), route: trip.samples).matched.map {
            TimelapsePin(id: $0.id, coordinate: $0.coordinate, routeDistance: $0.routeDistance, kind: $0.asset.kind)
        }
        return try XCTUnwrap(MapTimelapsePlan(route: trip.samples, pins: pins,
                                              configuration: MapTimelapseConfiguration(duration: duration)))
    }

    /// The process's physical footprint (what jetsam counts), in bytes.
    private static func physicalFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    func testSixSecondIntroHasTheRightFramesSizeAndDurationWithinTheMemoryBudget() async throws {
        let plan = try makePlan()
        let renderer = MapTimelapseRenderer(snapshots: FakeSnapshotProvider())
        let url = temporaryDirectory.appending(path: "intro.mp4")

        // Sample the footprint while rendering; the budget is for the render's own growth.
        let baseline = Self.physicalFootprint()
        let sampler = Task.detached { () -> UInt64 in
            var peak: UInt64 = 0
            while !Task.isCancelled {
                peak = max(peak, Self.physicalFootprint())
                try? await Task.sleep(for: .milliseconds(5))
            }
            return peak
        }

        var progress: [Double] = []
        var finished: URL?
        var sawSnapshot = false
        for try await event in renderer.render(plan, to: url) {
            switch event {
            case .snapshotReady: sawSnapshot = true
            case .progress(let value): progress.append(value)
            case .finished(let file): finished = file
            }
        }
        sampler.cancel()
        let peak = await sampler.value
        let growthMB = Double(peak.saturatingSubtract(baseline)) / 1_048_576
        print("MapTimelapseRenderer: 6 s intro, footprint growth \(String(format: "%.1f", growthMB)) MB")
        XCTAssertLessThan(growthMB, 250)

        XCTAssertTrue(sawSnapshot)
        XCTAssertEqual(finished, url)
        XCTAssertEqual(progress, progress.sorted())
        XCTAssertEqual(progress.last, 1)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 6, accuracy: 1.0 / 60 + 1e-6)
        let track = try XCTUnwrap(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        let frameRate = try await track.load(.nominalFrameRate)
        XCTAssertEqual(Double(frameRate), 60, accuracy: 0.5)
        let formats = try await track.load(.formatDescriptions)
        XCTAssertEqual(formats.first.map(CMFormatDescriptionGetMediaSubType), kCMVideoCodecType_H264)

        // Count the frames.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var frames = 0
        while let sample = output.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(sample) }
        XCTAssertEqual(frames, 360)
        XCTAssertEqual(reader.status, .completed)

        // The map was actually drawn: a frame from the middle is not black.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: 3, preferredTimescale: 600)).image
        XCTAssertGreaterThan(Self.meanLuminance(of: image), 0.15)
    }

    func testSnapshotIsCachedOnDisk() async throws {
        let plan = try makePlan(duration: 0.5)
        let fake = FakeSnapshotProvider()
        let cached = DiskCachedSnapshotProvider(base: fake, directory: temporaryDirectory.appending(path: "cache"))
        let renderer = MapTimelapseRenderer(snapshots: cached)

        let first = try await renderer.renderFile(plan, to: temporaryDirectory.appending(path: "a.mp4"))
        let second = try await renderer.renderFile(plan, to: temporaryDirectory.appending(path: "b.mp4"))
        XCTAssertEqual(fake.callCount, 1, "second render reads the JPEG from disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.fileURL(for: plan.snapshot, style: .standard).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))

        _ = try await renderer.renderFile(plan, style: .satellite, to: temporaryDirectory.appending(path: "c.mp4"))
        XCTAssertEqual(fake.callCount, 2, "another style is another snapshot")
    }

    func testCancellingDeletesThePartialFile() async throws {
        let plan = try makePlan(duration: 20)
        let renderer = MapTimelapseRenderer(snapshots: FakeSnapshotProvider())
        let url = temporaryDirectory.appending(path: "cancelled.mp4")
        let task = Task { try await renderer.renderFile(plan, to: url) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testVideoSettingsMatchTheReelFormat() {
        let settings = MapTimelapseRenderer.videoSettings(MapTimelapseConfiguration())
        XCTAssertEqual(settings[AVVideoWidthKey] as? Int, 1080)
        XCTAssertEqual(settings[AVVideoHeightKey] as? Int, 1920)
        let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
        XCTAssertEqual(compression?[AVVideoAverageBitRateKey] as? Int, 16_000_000)
        XCTAssertEqual(compression?[AVVideoProfileLevelKey] as? String, AVVideoProfileLevelH264HighAutoLevel)
        let color = settings[AVVideoColorPropertiesKey] as? [String: String]
        XCTAssertEqual(color?[AVVideoColorPrimariesKey], AVVideoColorPrimaries_ITU_R_709_2)
    }

    private static func meanLuminance(of image: CGImage) -> Double {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var sum = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            sum += 0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])
        }
        return sum / Double(side * side) / 255
    }
}

private extension UInt64 {
    func saturatingSubtract(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
}
