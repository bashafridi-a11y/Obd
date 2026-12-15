import Foundation
import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import GeoReelCore

enum MapTimelapseEvent: Sendable, Equatable {
    /// The map snapshot is ready (from MapKit or the disk cache); frames start now.
    case snapshotReady
    /// Fraction of frames written, 0…1.
    case progress(Double)
    case finished(URL)
}

enum MapTimelapseError: Error {
    case writerFailed(String)
    case noPixelBuffer
}

/// Renders a `MapTimelapsePlan` to a 1080×1920 60 fps H.264 `.mp4`.
///
/// One map snapshot is cut per frame with Core Image (GPU), then the growing route, the head and
/// the media pins are drawn with Core Graphics into the same pixel buffer from the writer's pool.
/// Frames are written with back-pressure on `isReadyForMoreMediaData` and an autorelease pool per
/// frame, so memory stays at the snapshot plus a few buffers.
actor MapTimelapseRenderer {
    private let snapshots: any MapSnapshotProviding
    private let context = CIContext(options: [.cacheIntermediates: false, .name: "GeoReel.MapTimelapse"])

    init(snapshots: any MapSnapshotProviding = DiskCachedSnapshotProvider()) {
        self.snapshots = snapshots
    }

    /// Renders in the background; cancelling the stream's consumer cancels the render and
    /// deletes the partial file.
    nonisolated func render(_ plan: MapTimelapsePlan, style: MapTimelapseStyle = .standard,
                            to url: URL? = nil) -> AsyncThrowingStream<MapTimelapseEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let file = try await self.renderFile(plan, style: style, to: url) { continuation.yield($0) }
                    continuation.yield(.finished(file))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func renderFile(_ plan: MapTimelapsePlan, style: MapTimelapseStyle = .standard, to url: URL? = nil,
                    events: @Sendable (MapTimelapseEvent) -> Void = { _ in }) async throws -> URL {
        let url = url ?? URL.temporaryDirectory.appending(path: "GeoReel-map-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: url)
        let snapshot = try await snapshots.snapshot(for: plan.snapshot, style: style)
        events(.snapshotReady)
        do {
            try await write(plan, snapshot: snapshot, to: url, events: events)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    // MARK: - Writing

    private func write(_ plan: MapTimelapsePlan, snapshot: CGImage, to url: URL,
                       events: @Sendable (MapTimelapseEvent) -> Void) async throws {
        let c = plan.configuration
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: Self.videoSettings(c))
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: c.outputWidth,
            kCVPixelBufferHeightKey as String: c.outputHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ])
        guard writer.canAdd(input) else { throw MapTimelapseError.writerFailed("cannot add video input") }
        writer.add(input)
        guard writer.startWriting() else {
            throw MapTimelapseError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let painter = FramePainter(plan: plan, snapshot: snapshot)
        var reported = 0.0
        do {
            for index in 0..<plan.frameCount {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        throw MapTimelapseError.writerFailed(writer.error?.localizedDescription ?? "writer stopped")
                    }
                    try await Task.sleep(for: .milliseconds(2))
                }
                try autoreleasepool {
                    guard let pool = adaptor.pixelBufferPool else { throw MapTimelapseError.noPixelBuffer }
                    var buffer: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                    guard let buffer else { throw MapTimelapseError.noPixelBuffer }
                    painter.paint(plan.frame(at: index), into: buffer, context: context)
                    let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(c.framesPerSecond))
                    guard adaptor.append(buffer, withPresentationTime: time) else {
                        throw MapTimelapseError.writerFailed(writer.error?.localizedDescription ?? "append failed")
                    }
                }
                let progress = Double(index + 1) / Double(plan.frameCount)
                if progress - reported >= 0.01 || index == plan.frameCount - 1 {
                    reported = progress
                    events(.progress(progress))
                }
            }
        } catch {
            writer.cancelWriting()
            throw error
        }

        input.markAsFinished()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        guard writer.status == .completed else {
            throw MapTimelapseError.writerFailed(writer.error?.localizedDescription ?? "finishWriting failed")
        }
    }

    /// The reel's video format (CLAUDE.md rule 4): H.264 High ~16 Mbps, Rec.709 SDR, 1 s GOP.
    static func videoSettings(_ c: MapTimelapseConfiguration) -> [String: Any] {
        [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: c.outputWidth,
            AVVideoHeightKey: c.outputHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 16_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: c.framesPerSecond,
                AVVideoMaxKeyFrameIntervalKey: c.framesPerSecond,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
            ] as [String: Any],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
    }
}

/// Draws one frame. Holds the snapshot as a `CIImage` (decoded once) and the attribution patches.
private struct FramePainter {
    let plan: MapTimelapsePlan
    let map: CIImage
    /// Snapshot image pixels per plan snapshot pixel (1 unless the provider returned another size).
    let imageScale: Double
    let imageHeight: Double
    let attribution: [(image: CGImage, size: CGSize)]
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(plan: MapTimelapsePlan, snapshot: CGImage) {
        self.plan = plan
        map = CIImage(cgImage: snapshot).clampedToExtent()
        imageScale = Double(snapshot.width) / Double(plan.snapshot.pixelWidth)
        imageHeight = Double(snapshot.height)
        attribution = Self.attributionPatches(of: snapshot)
    }

    /// MapKit draws the Apple Maps logo bottom-left and the legal link bottom-right of the
    /// snapshot. Cropping would cut them off, so both corners are copied and drawn on every frame.
    static func attributionPatches(of snapshot: CGImage) -> [(image: CGImage, size: CGSize)] {
        // In points at the provider's 2× scale; generous enough for the logo and "Legal".
        let pointScale = 2.0
        let height = 34 * pointScale, logoWidth = 110 * pointScale, legalWidth = 60 * pointScale
        let h = Double(snapshot.height), w = Double(snapshot.width)
        let rects = [CGRect(x: 0, y: h - height, width: logoWidth, height: height),
                     CGRect(x: w - legalWidth, y: h - height, width: legalWidth, height: height)]
        return rects.compactMap { rect in
            snapshot.cropping(to: rect.integral).map { ($0, CGSize(width: rect.width / pointScale * 1.5,
                                                                   height: rect.height / pointScale * 1.5)) }
        }
    }

    func paint(_ frame: TimelapseFrame, into buffer: CVPixelBuffer, context: CIContext) {
        let c = plan.configuration
        let width = Double(c.outputWidth), height = Double(c.outputHeight)

        // 1. Map: crop (top-left plan pixels → bottom-left image pixels) and scale to the output.
        let s = imageScale
        let cropX = frame.crop.x * s
        let cropY = imageHeight - (frame.crop.y + frame.crop.height) * s
        let zoom = width / (frame.crop.width * s)
        let image = map
            .transformed(by: CGAffineTransform(translationX: -cropX, y: -cropY))
            .transformed(by: CGAffineTransform(scaleX: zoom, y: zoom))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)

        // 2. Overlays with Core Graphics, top-left origin.
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let cg = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: c.outputWidth, height: c.outputHeight,
                                 bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        cg.translateBy(x: 0, y: height)
        cg.scaleBy(x: 1, y: -1)

        let toOutput = { (p: PixelPoint) in
            let o = frame.outputPoint(p, outputWidth: c.outputWidth)
            return CGPoint(x: o.x, y: o.y)
        }
        drawRoute(frame.revealedPaths.map { $0.map(toOutput) }, in: cg)
        if let start = frame.revealedPaths.first?.first {
            drawDot(at: toOutput(start), radius: 9, fill: Palette.start, in: cg)
        }
        for (pin, position, scale) in frame.pins {
            drawPin(at: toOutput(position), kind: pin.kind, scale: scale, in: cg)
        }
        if let head = frame.head, frame.revealedDistance < plan.totalDistance {
            drawDot(at: toOutput(head), radius: 11, fill: CGColor(gray: 1, alpha: 1), ring: Palette.route, in: cg)
        }
        drawAttribution(in: cg, outputHeight: height)
    }

    private enum Palette {
        static let route = CGColor(red: 1.0, green: 0.42, blue: 0.12, alpha: 1)
        static let start = CGColor(red: 0.18, green: 0.8, blue: 0.35, alpha: 1)
        static let photo = CGColor(red: 1.0, green: 0.8, blue: 0.1, alpha: 1)
        static let video = CGColor(red: 0.95, green: 0.25, blue: 0.55, alpha: 1)
    }

    private func drawRoute(_ paths: [[CGPoint]], in cg: CGContext) {
        guard !paths.isEmpty else { return }
        let path = CGMutablePath()
        for points in paths where points.count > 1 { path.addLines(between: points) }
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        // Glow, casing, core.
        cg.saveGState()
        cg.setShadow(offset: .zero, blur: 18, color: Palette.route.copy(alpha: 0.9))
        cg.addPath(path)
        cg.setStrokeColor(Palette.route.copy(alpha: 0.55)!)
        cg.setLineWidth(14)
        cg.strokePath()
        cg.restoreGState()
        cg.addPath(path)
        cg.setStrokeColor(Palette.route)
        cg.setLineWidth(7)
        cg.strokePath()
        cg.addPath(path)
        cg.setStrokeColor(CGColor(red: 1, green: 0.93, blue: 0.85, alpha: 0.95))
        cg.setLineWidth(2.5)
        cg.strokePath()
    }

    private func drawDot(at point: CGPoint, radius: CGFloat, fill: CGColor, ring: CGColor? = nil, in cg: CGContext) {
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: CGColor(gray: 0, alpha: 0.4))
        cg.setFillColor(ring ?? CGColor(gray: 1, alpha: 1))
        cg.fillEllipse(in: CGRect(x: point.x - radius - 3, y: point.y - radius - 3, width: 2 * radius + 6, height: 2 * radius + 6))
        cg.restoreGState()
        cg.setFillColor(fill)
        cg.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius))
    }

    private func drawPin(at point: CGPoint, kind: MediaKind, scale: Double, in cg: CGContext) {
        let radius = 20 * max(scale, 0)
        guard radius > 0.5 else { return }
        drawDot(at: point, radius: radius * 0.75, fill: kind == .video ? Palette.video : Palette.photo, in: cg)
        // A small play triangle for videos, a lens dot for photos.
        cg.setFillColor(CGColor(gray: 1, alpha: 0.95))
        let r = radius * 0.3
        if kind == .video {
            cg.beginPath()
            cg.move(to: CGPoint(x: point.x - r * 0.6, y: point.y - r))
            cg.addLine(to: CGPoint(x: point.x + r, y: point.y))
            cg.addLine(to: CGPoint(x: point.x - r * 0.6, y: point.y + r))
            cg.closePath()
            cg.fillPath()
        } else {
            cg.fillEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
        }
    }

    /// Bottom-left, just above the bottom 20 % that the platforms' captions and buttons cover.
    private func drawAttribution(in cg: CGContext, outputHeight: Double) {
        var x = 24.0
        let bottom = outputHeight * 0.8 - 12
        for (image, size) in attribution {
            cg.saveGState()
            // Undo the flip for the image: CGContext.draw expects bottom-left origin.
            cg.translateBy(x: x, y: bottom)
            cg.scaleBy(x: 1, y: -1)
            cg.draw(image, in: CGRect(origin: .zero, size: size))
            cg.restoreGState()
            x += size.width + 8
        }
    }
}
