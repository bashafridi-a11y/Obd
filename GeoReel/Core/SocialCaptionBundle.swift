import Foundation

public enum SocialPlatform: String, Codable, CaseIterable, Sendable {
    case tiktok
    case youtubeShorts
    case instagramReels

    public var displayName: String {
        switch self {
        case .tiktok: "TikTok"
        case .youtubeShorts: "YouTube Shorts"
        case .instagramReels: "Instagram Reels"
        }
    }

    /// YouTube truncates Shorts titles past ~60 characters in the feed; the others have no title.
    public var maxTitleLength: Int? { self == .youtubeShorts ? 60 : nil }
}

/// Copy for one platform.
public struct PlatformCaption: Codable, Equatable, Sendable {
    public var platform: SocialPlatform
    public var title: String?
    public var caption: String
    /// Normalized, each with a leading `#`.
    public var hashtags: [String]

    public init(platform: SocialPlatform, title: String? = nil, caption: String, hashtags: [String]) {
        self.platform = platform
        self.title = title
        self.caption = caption
        var seen = Set<String>()
        self.hashtags = hashtags.compactMap(Hashtag.normalize).filter { seen.insert($0.lowercased()).inserted }
    }

    /// What the one-tap "Copy" button puts on the pasteboard.
    public var copyText: String {
        [title, caption, hashtags.isEmpty ? nil : hashtags.joined(separator: " ")]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n\n")
    }
}

/// Titles, captions and hashtags for every platform, generated together for one trip.
public struct SocialCaptionBundle: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        case llm
        case offlineTemplate
    }

    public var generatedAt: Date
    public var source: Source
    public var captions: [PlatformCaption]

    public init(generatedAt: Date, source: Source, captions: [PlatformCaption]) {
        self.generatedAt = generatedAt
        self.source = source
        self.captions = captions
    }

    public subscript(platform: SocialPlatform) -> PlatformCaption? {
        captions.first { $0.platform == platform }
    }
}

public enum Hashtag {
    /// `"Rocky Mountains!"` → `"#RockyMountains"`; `"##shorts"` → `"#shorts"`. Letters (any script),
    /// digits and `_` survive; returns nil when nothing does or the tag would be all digits.
    public static func normalize(_ raw: String) -> String? {
        let body = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "_"
        }))
        guard !body.isEmpty, !body.allSatisfy(\.isNumber) else { return nil }
        return "#" + body
    }
}
