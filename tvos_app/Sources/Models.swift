import Foundation

enum SlideTiming {
    /// Duration of the crossfade between two mosaics.
    static let fadeSec: Double = 0.9
    /// How long before the end of a video the next mosaic starts fading in,
    /// so the crossfade finishes right when the video ends.
    static let videoLeadSec: Double = 1.0
}

enum MediaOrientation: String, Codable {
    case portrait
    case landscape
    case square
    case unknown

    static func classify(width: Double, height: Double) -> MediaOrientation {
        guard width > 0, height > 0 else { return .unknown }
        if height > width * 1.05 { return .portrait }
        if width >= height * 1.05 { return .landscape }
        return .square
    }
}

struct MediaItem: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let kind: String
    let mime_type: String
    let size: Int64
    let mtime: Double
    let width: Int?
    let height: Int?
    let orientation: String?

    var isVideo: Bool { kind == "video" }

    var resolvedOrientation: MediaOrientation {
        if let orientation, let parsed = MediaOrientation(rawValue: orientation), parsed != .unknown {
            return parsed
        }
        if let w = width, let h = height, w > 0, h > 0 {
            return MediaOrientation.classify(width: Double(w), height: Double(h))
        }
        return .unknown
    }
}

struct SlideshowSettings: Codable, Equatable {
    var photo_duration_sec: Int = 8
    var shuffle: Bool = true
    var mute_videos: Bool = true
    var show_clock: Bool = true
    var show_qr_on_tv: Bool = false
    var layout_mode: String = "mosaic"
    var language: String = "en"

    var isFrench: Bool { language == "fr" }

    enum CodingKeys: String, CodingKey {
        case photo_duration_sec
        case shuffle
        case mute_videos
        case show_clock
        case show_qr_on_tv
        case layout_mode
        case language
    }

    init(
        photo_duration_sec: Int = 8,
        shuffle: Bool = true,
        mute_videos: Bool = true,
        show_clock: Bool = true,
        show_qr_on_tv: Bool = false,
        layout_mode: String = "mosaic",
        language: String = "en"
    ) {
        self.photo_duration_sec = photo_duration_sec
        self.shuffle = shuffle
        self.mute_videos = mute_videos
        self.show_clock = show_clock
        self.show_qr_on_tv = show_qr_on_tv
        self.layout_mode = layout_mode
        self.language = language
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.photo_duration_sec = try c.decodeIfPresent(Int.self, forKey: .photo_duration_sec) ?? 8
        self.shuffle = try c.decodeIfPresent(Bool.self, forKey: .shuffle) ?? true
        self.mute_videos = try c.decodeIfPresent(Bool.self, forKey: .mute_videos) ?? true
        self.show_clock = try c.decodeIfPresent(Bool.self, forKey: .show_clock) ?? true
        self.show_qr_on_tv = try c.decodeIfPresent(Bool.self, forKey: .show_qr_on_tv) ?? false
        self.layout_mode = try c.decodeIfPresent(String.self, forKey: .layout_mode) ?? "mosaic"
        self.language = try c.decodeIfPresent(String.self, forKey: .language) ?? "en"
    }
}

struct DriveStatusSnapshot: Equatable {
    var connected: Bool = false
    var folderName: String = "AppleTV-Souvenirs"
    var folderId: String = ""
    var folderURL: String = ""
    var clientId: String = ""
    var hasClientSecret: Bool = false
    var scopeMode: String = "full"
    var needsReauth: Bool = false
}

enum TileLayoutKind: String, Equatable {
    case trioPortrait
    case duoPortrait
    case bentoLeft
    case bentoRight
    case grid2x2
    case heroSingle
}

struct SlideDescriptor: Identifiable, Equatable {
    let id: UUID
    let layout: TileLayoutKind
    var tiles: [MediaItem]
    let variantSeed: Int

    var hasVideo: Bool {
        tiles.contains(where: { $0.isVideo })
    }
}
