import SwiftUI
import Photos
import GeoReelCore

/// A square library thumbnail with a video/Live Photo badge and iCloud download progress.
struct AssetThumbnailView: View {
    let localIdentifier: String
    let kind: MediaKind
    var isLivePhoto = false
    var duration: Double?
    var side: CGFloat = 64

    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var downloadProgress: Double?
    @State private var missing = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
                    .overlay {
                        if let downloadProgress {
                            ProgressView(value: downloadProgress).progressViewStyle(.circular).controlSize(.small)
                        } else {
                            Image(systemName: missing ? placeholderSymbol : "photo")
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side / 8))
        .overlay(alignment: .bottomTrailing) { badge.padding(3) }
        .task(id: localIdentifier) { await load() }
        .accessibilityLabel(kind == .video ? "Video" : (isLivePhoto ? "Live Photo" : "Photo"))
    }

    private var placeholderSymbol: String { kind == .video ? "video" : "photo" }

    @ViewBuilder private var badge: some View {
        if kind == .video, let duration {
            Text(Duration.seconds(duration), format: .time(pattern: .minuteSecond))
                .font(.system(size: max(8, side / 7), weight: .semibold).monospacedDigit())
                .padding(.horizontal, 3)
                .background(.black.opacity(0.55), in: Capsule())
                .foregroundStyle(.white)
        } else if isLivePhoto {
            Image(systemName: "livephoto")
                .font(.system(size: max(8, side / 6)))
                .foregroundStyle(.white)
                .shadow(radius: 1)
        }
    }

    @MainActor private func load() async {
        // Progress arrives on a Photos queue; hop it to the main actor through a stream.
        let (updates, continuation) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let watcher = Task { for await value in updates { downloadProgress = value < 1 ? value : nil } }
        let loaded = await MediaThumbnailLoader.shared.thumbnail(
            for: localIdentifier, pointSize: CGSize(width: side, height: side), scale: displayScale,
            progress: { continuation.yield($0) })
        continuation.finish()
        watcher.cancel()
        downloadProgress = nil
        image = loaded
        missing = loaded == nil
    }
}
