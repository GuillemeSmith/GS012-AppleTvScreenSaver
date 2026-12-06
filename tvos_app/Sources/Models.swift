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
    var mute_videos: Bool = false
    var show_clock: Bool = true
    var show_qr_on_tv: Bool = false
    var layout_mode: String = "mosaic"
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
