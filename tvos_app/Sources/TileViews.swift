import AVFoundation
import CryptoKit
import ImageIO
import SwiftUI
import UIKit

final class ImageMemoryCache {
    static let shared = ImageMemoryCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 60
        return c
    }()
    private let diskDir: URL
    private let maxDiskBytes: Int64 = 400 * 1024 * 1024

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.diskDir = base.appendingPathComponent("SouvenirsPhotos", isDirectory: true)
    }

    func get(_ key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: UIImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    private func diskFileURL(for cacheKey: String) -> URL {
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskDir.appendingPathComponent("\(hex).jpg", isDirectory: false)
    }

    func prune(keepingIds: Set<String>) {
        var validStems = Set<String>()
        for id in keepingIds {
            for rawKey in [id, "thumb:\(id)"] {
                let digest = SHA256.hash(data: Data(rawKey.utf8))
                validStems.insert(digest.map { String(format: "%02x", $0) }.joined())
            }
        }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: diskDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for fileURL in urls {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if !validStems.contains(stem) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    @discardableResult
    func prefetch(
        url: URL? = nil,
        cacheKey: String,
        directDriveFileId: String? = nil,
        directDriveToken: String? = nil,
        driveThumbnailItemId: String? = nil,
        driveThumbnailSize: Int = 480,
        fallbackThumbURL: URL? = nil
    ) async -> UIImage? {
        if let existing = get(cacheKey) {
            return existing
        }

        let localDiskURL = diskFileURL(for: cacheKey)
        if FileManager.default.fileExists(atPath: localDiskURL.path) {
            let diskImg: UIImage? = await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: localDiskURL) else { return nil }
                return Self.decodeDownsampled(data: data, maxPixelSize: 2160)
            }.value
            if let diskImg {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: localDiskURL.path)
                set(diskImg, for: cacheKey)
                return diskImg
            }
        }

        var rawData: Data?
        if cacheKey.hasPrefix("thumb:"), let thumbId = driveThumbnailItemId {
            if let (thumbBytes, _) = await GoogleDriveClient.shared.fetchThumbnail(itemId: thumbId, size: driveThumbnailSize) {
                rawData = thumbBytes
            }
        } else if let fileId = directDriveFileId,
                  let token = directDriveToken,
                  !cacheKey.hasPrefix("thumb:"),
                  let directReq = DirectDriveSession.directDriveMediaRequest(fileId: fileId, token: token, timeout: 30) {
            if let (data, resp) = try? await DirectDriveSession.shared.session.data(for: directReq),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               !data.isEmpty {
                rawData = data
            }
        }

        if rawData == nil, let url {
            if let (data, resp) = try? await URLSession.shared.data(from: url),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               !data.isEmpty {
                rawData = data
            }
        }

        let dirURL = diskDir
        let maxBytes = maxDiskBytes
        var prepared: UIImage?
        if let data = rawData {
            prepared = await Self.decodeAndPersist(data: data, to: localDiskURL, dirURL: dirURL, maxBytes: maxBytes)
        }

        if prepared == nil, !cacheKey.hasPrefix("thumb:"), let thumbId = driveThumbnailItemId {
            if let (thumbData, _) = await GoogleDriveClient.shared.fetchThumbnail(itemId: thumbId, size: 2048),
               !thumbData.isEmpty {
                prepared = await Self.decodeAndPersist(data: thumbData, to: localDiskURL, dirURL: dirURL, maxBytes: maxBytes)
            }
        }

        if prepared == nil, let fallbackURL = fallbackThumbURL, fallbackURL != url {
            if let (thumbData, resp) = try? await URLSession.shared.data(from: fallbackURL),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200,
               !thumbData.isEmpty {
                prepared = await Self.decodeAndPersist(data: thumbData, to: localDiskURL, dirURL: dirURL, maxBytes: maxBytes)
            }
        }

        guard let finalImage = prepared else { return nil }
        set(finalImage, for: cacheKey)
        return finalImage
    }

    nonisolated private static func decodeAndPersist(
        data: Data,
        to localDiskURL: URL,
        dirURL: URL,
        maxBytes: Int64
    ) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let img = Self.decodeDownsampled(data: data, maxPixelSize: 2160) else { return nil }
            if let jpegData = img.jpegData(compressionQuality: 0.88) {
                let fm = FileManager.default
                try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                try? jpegData.write(to: localDiskURL, options: .atomic)
                Self.enforceDiskQuota(dir: dirURL, maxBytes: maxBytes)
            }
            return img
        }.value
    }

    nonisolated private static func decodeDownsampled(data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let count = CGImageSourceGetCount(source)
            if count > 0 {
                let primary = CGImageSourceGetPrimaryImageIndex(source)
                let index = (primary >= 0 && primary < count) ? primary : 0
                let thumbOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, thumbOptions as CFDictionary) {
                    return UIImage(cgImage: cgImage)
                }
                if let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) {
                    return UIImage(cgImage: cgImage)
                }
            }
        }
        return UIImage(data: data)
    }

    nonisolated private static func enforceDiskQuota(dir: URL, maxBytes: Int64) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var entries: [(url: URL, size: Int64, mod: Date)] = []
        var total: Int64 = 0
        for u in urls {
            guard let vals = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let sz = vals.fileSize else { continue }
            let byteSz = Int64(sz)
            total += byteSz
            entries.append((u, byteSz, vals.contentModificationDate ?? .distantPast))
        }
        guard total > maxBytes else { return }
        entries.sort { $0.mod < $1.mod }
        for e in entries {
            guard total > maxBytes else { break }
            if (try? fm.removeItem(at: e.url)) != nil {
                total -= e.size
            }
        }
    }
}

private struct PhotoLayerEntry: Identifiable {
    let id = UUID()
    let itemId: String
    let image: UIImage
    let seed: Int
    var opacity: Double
}

private struct KenBurnsPhotoLayerView: View {
    let entry: PhotoLayerEntry
    let size: CGSize
    let isHero: Bool
    let durationSec: Int
    let isPaused: Bool

    @State private var zoomed = false

    private var animDuration: Double {
        Double(max(3, durationSec)) + 1.6
    }

    private var targetOffset: CGSize {
        switch abs(entry.seed) % 4 {
        case 0: return CGSize(width: -10, height: -8)
        case 1: return CGSize(width: 10, height: -6)
        case 2: return CGSize(width: -8, height: 8)
        default: return CGSize(width: 8, height: 6)
        }
    }

    var body: some View {
        let isPortrait = entry.image.size.height > entry.image.size.width * 1.05
        ZStack {
            if isHero && isPortrait {
                Image(uiImage: entry.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(1.18)
                    .blur(radius: 42)
                    .opacity(0.45)
                    .clipped()
            }

            Image(uiImage: entry.image)
                .resizable()
                .modifier(TileAspectModifier(fill: !isHero))
                .frame(width: size.width, height: size.height)
                .scaleEffect(zoomed ? 1.08 : 1.0)
                .offset(zoomed ? targetOffset : .zero)
                .animation(.linear(duration: animDuration), value: zoomed)
                .clipped()
        }
        .onAppear {
            if !isPaused && !zoomed {
                DispatchQueue.main.async {
                    zoomed = true
                }
            }
        }
        .onChange(of: isPaused) { paused in
            if !paused && !zoomed {
                zoomed = true
            }
        }
    }
}

struct PhotoTileView: View {
    let item: MediaItem
    let url: URL?
    let fallbackThumbURL: URL?
    let directDriveToken: String?
    let isHero: Bool
    let kenBurnsSeed: Int
    let slideDurationSec: Int
    let isPaused: Bool
    let isOutgoing: Bool
    let onOrientationDetected: (CGSize) -> Void

    @State private var layers: [PhotoLayerEntry]
    @State private var layerCounter: Int = 0
    @State private var trimTask: Task<Void, Never>?

    init(
        item: MediaItem,
        url: URL?,
        fallbackThumbURL: URL? = nil,
        directDriveToken: String?,
        isHero: Bool,
        kenBurnsSeed: Int,
        slideDurationSec: Int,
        isPaused: Bool,
        isOutgoing: Bool,
        onOrientationDetected: @escaping (CGSize) -> Void
    ) {
        self.item = item
        self.url = url
        self.fallbackThumbURL = fallbackThumbURL
        self.directDriveToken = directDriveToken
        self.isHero = isHero
        self.kenBurnsSeed = kenBurnsSeed
        self.slideDurationSec = slideDurationSec
        self.isPaused = isPaused
        self.isOutgoing = isOutgoing
        self.onOrientationDetected = onOrientationDetected
        if let cached = ImageMemoryCache.shared.get(item.id) {
            _layers = State(initialValue: [PhotoLayerEntry(itemId: item.id, image: cached, seed: kenBurnsSeed, opacity: 1.0)])
        } else {
            _layers = State(initialValue: [])
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.05, green: 0.08, blue: 0.14)
                ForEach(layers) { layer in
                    KenBurnsPhotoLayerView(
                        entry: layer,
                        size: geo.size,
                        isHero: isHero,
                        durationSec: slideDurationSec,
                        isPaused: isPaused
                    )
                    .opacity(layer.opacity)
                }
            }
        }
        .onAppear {
            if let top = layers.last {
                onOrientationDetected(top.image.size)
            }
        }
        .task(id: item.id) {
            await loadOrCrossfadeToCurrentItem()
        }
        .onDisappear {
            trimTask?.cancel()
            trimTask = nil
        }
    }

    private func loadOrCrossfadeToCurrentItem() async {
        let targetId = item.id
        if let currentTop = layers.last, currentTop.itemId == targetId {
            await MainActor.run {
                onOrientationDetected(currentTop.image.size)
            }
            return
        }

        let newImage: UIImage?
        if let cached = ImageMemoryCache.shared.get(targetId) {
            newImage = cached
        } else {
            newImage = await ImageMemoryCache.shared.prefetch(
                url: url,
                cacheKey: targetId,
                directDriveFileId: directDriveToken != nil ? targetId : nil,
                directDriveToken: directDriveToken,
                driveThumbnailItemId: targetId,
                driveThumbnailSize: 2048,
                fallbackThumbURL: fallbackThumbURL
            )
        }
        guard !Task.isCancelled, let loaded = newImage else { return }

        await MainActor.run {
            onOrientationDetected(loaded.size)
        }

        if layers.isEmpty {
            await MainActor.run {
                layers = [PhotoLayerEntry(itemId: targetId, image: loaded, seed: kenBurnsSeed, opacity: 1.0)]
            }
            return
        }

        let nextSeed = kenBurnsSeed + layerCounter + 1
        let incoming = PhotoLayerEntry(itemId: targetId, image: loaded, seed: nextSeed, opacity: 0.0)
        let incomingId = incoming.id
        await MainActor.run {
            layerCounter += 1
            trimTask?.cancel()
            if layers.count > 2 {
                layers = Array(layers.suffix(2))
            }
            layers.append(incoming)
        }

        try? await Task.sleep(nanoseconds: 25_000_000)
        guard !Task.isCancelled else { return }

        await MainActor.run {
            withAnimation(.easeInOut(duration: 0.85)) {
                if let idx = layers.firstIndex(where: { $0.id == incomingId }) {
                    layers[idx].opacity = 1.0
                }
            }
            trimTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled else { return }
                if let last = layers.last, last.id == incomingId {
                    layers = [last]
                }
            }
        }
    }
}

private struct TileAspectModifier: ViewModifier {
    let fill: Bool
    func body(content: Content) -> some View {
        if fill {
            content.scaledToFill()
        } else {
            content.scaledToFit()
        }
    }
}

struct VideoTileBoxView: View {
    let item: MediaItem
    let videoURL: URL
    let thumbURL: URL?
    let directDriveToken: String?
    let slideId: UUID
    let isHero: Bool
    let isMuted: Bool
    let isPaused: Bool
    let isOutgoing: Bool
    let needsOrientationProbe: Bool
    let onOrientationDetected: (CGSize) -> Void
    let onVideoTransitionPoint: (UUID) -> Bool
    let onVideoHeartbeat: (UUID) -> Void
    let onVideoFailed: (UUID) -> Void

    @State private var posterImage: UIImage?
    private let resolvedVideoURL: URL
    private let resolvedHTTPHeaders: [String: String]
    private let fallbackVideoURL: URL?

    init(
        item: MediaItem,
        videoURL: URL,
        thumbURL: URL?,
        directDriveToken: String?,
        slideId: UUID,
        isHero: Bool,
        isMuted: Bool,
        isPaused: Bool,
        isOutgoing: Bool,
        needsOrientationProbe: Bool,
        onOrientationDetected: @escaping (CGSize) -> Void,
        onVideoTransitionPoint: @escaping (UUID) -> Bool,
        onVideoHeartbeat: @escaping (UUID) -> Void,
        onVideoFailed: @escaping (UUID) -> Void
    ) {
        self.item = item
        self.videoURL = videoURL
        self.thumbURL = thumbURL
        self.directDriveToken = directDriveToken
        self.slideId = slideId
        self.isHero = isHero
        self.isMuted = isMuted
        self.isPaused = isPaused
        self.isOutgoing = isOutgoing
        self.needsOrientationProbe = needsOrientationProbe
        self.onOrientationDetected = onOrientationDetected
        self.onVideoTransitionPoint = onVideoTransitionPoint
        self.onVideoHeartbeat = onVideoHeartbeat
        self.onVideoFailed = onVideoFailed
        _posterImage = State(initialValue: ImageMemoryCache.shared.get("thumb:\(item.id)"))
        if let cachedURL = VideoDiskCache.shared.cachedFileURL(
            itemId: item.id,
            fileName: item.name,
            expectedSize: item.size
        ) {
            self.resolvedVideoURL = cachedURL
            self.resolvedHTTPHeaders = [:]
            self.fallbackVideoURL = videoURL
        } else if let token = directDriveToken,
                  !token.isEmpty,
                  let directURL = DirectDriveSession.directDriveMediaURL(fileId: item.id) {
            self.resolvedVideoURL = directURL
            self.resolvedHTTPHeaders = ["Authorization": "Bearer \(token)"]
            self.fallbackVideoURL = videoURL
        } else {
            self.resolvedVideoURL = videoURL
            self.resolvedHTTPHeaders = [:]
            self.fallbackVideoURL = nil
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.05, green: 0.08, blue: 0.14)
                if let poster = posterImage {
                    let isPortrait = poster.size.height > poster.size.width * 1.05
                    if isHero && isPortrait {
                        Image(uiImage: poster)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(1.18)
                            .blur(radius: 42)
                            .opacity(0.45)
                            .clipped()
                    }
                    Image(uiImage: poster)
                        .resizable()
                        .modifier(TileAspectModifier(fill: !isHero))
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }

                VideoTileView(
                    url: resolvedVideoURL,
                    httpHeaders: resolvedHTTPHeaders,
                    fallbackURL: fallbackVideoURL,
                    itemId: item.id,
                    fileName: item.name,
                    slideId: slideId,
                    isHero: isHero,
                    isMuted: isMuted,
                    isPaused: isPaused,
                    isOutgoing: isOutgoing,
                    needsOrientationProbe: needsOrientationProbe,
                    onOrientationDetected: onOrientationDetected,
                    onVideoTransitionPoint: onVideoTransitionPoint,
                    onVideoHeartbeat: onVideoHeartbeat,
                    onVideoFailed: onVideoFailed
                )
            }
        }
        .task(id: item.id) {
            if posterImage == nil,
               let loaded = await ImageMemoryCache.shared.prefetch(
                   url: thumbURL,
                   cacheKey: "thumb:\(item.id)",
                   driveThumbnailItemId: item.id,
                   driveThumbnailSize: 480
               ) {
                await MainActor.run {
                    posterImage = loaded
                }
            }
        }
    }
}

final class PlayerContainerView: UIView {
    let playerLayer = AVPlayerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        alpha = 0
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

struct VideoTileView: UIViewRepresentable {
    let url: URL
    let httpHeaders: [String: String]
    let fallbackURL: URL?
    let itemId: String
    let fileName: String
    let slideId: UUID
    let isHero: Bool
    let isMuted: Bool
    let isPaused: Bool
    let isOutgoing: Bool
    let needsOrientationProbe: Bool
    let onOrientationDetected: (CGSize) -> Void
    let onVideoTransitionPoint: (UUID) -> Bool
    let onVideoHeartbeat: (UUID) -> Void
    let onVideoFailed: (UUID) -> Void

    final class Coordinator {
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?
        var failedToEndObserver: NSObjectProtocol?
        var stalledObserver: NSObjectProtocol?
        var timeObserver: Any?
        var readyObservation: NSKeyValueObservation?
        var itemStatusObservation: NSKeyValueObservation?
        var sizeTask: Task<Void, Never>?
        var audioFadeTimer: Timer?
        var requestedURL: URL?
        var activeURL: URL?
        var didFallback = false
        var isPaused = false
        var isOutgoing = false
        var hasFinishedPlaying = false
        var transitionTriggered = false
        var didStartAudioFade = false
        var lastObservedSeconds: Double = -1
        var lastHeartbeatAt: Date = .distantPast

        func beginAudioFadeOut(player: AVPlayer, duration: TimeInterval) {
            guard !didStartAudioFade else { return }
            didStartAudioFade = true
            let startVolume = player.volume
            let startDate = Date()
            audioFadeTimer?.invalidate()
            audioFadeTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak player, weak self] timer in
                let progress = min(1.0, Date().timeIntervalSince(startDate) / max(0.05, duration))
                player?.volume = startVolume * Float(1.0 - progress)
                if progress >= 1.0 {
                    timer.invalidate()
                    self?.audioFadeTimer = nil
                }
            }
        }

        func cleanup() {
            sizeTask?.cancel()
            sizeTask = nil
            readyObservation?.invalidate()
            readyObservation = nil
            itemStatusObservation?.invalidate()
            itemStatusObservation = nil
            audioFadeTimer?.invalidate()
            audioFadeTimer = nil
            if let obs = endObserver {
                NotificationCenter.default.removeObserver(obs)
                endObserver = nil
            }
            if let obs = failedToEndObserver {
                NotificationCenter.default.removeObserver(obs)
                failedToEndObserver = nil
            }
            if let obs = stalledObserver {
                NotificationCenter.default.removeObserver(obs)
                stalledObserver = nil
            }
            if let token = timeObserver {
                player?.removeTimeObserver(token)
                timeObserver = nil
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            activeURL = nil
            transitionTriggered = false
            didStartAudioFade = false
            lastObservedSeconds = -1
            lastHeartbeatAt = .distantPast
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        context.coordinator.requestedURL = url
        context.coordinator.didFallback = false
        setupPlayer(url: url, headers: httpHeaders, in: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        context.coordinator.isPaused = isPaused
        context.coordinator.isOutgoing = isOutgoing
        if context.coordinator.requestedURL != url {
            context.coordinator.cleanup()
            context.coordinator.requestedURL = url
            context.coordinator.didFallback = false
            uiView.alpha = 0
            setupPlayer(url: url, headers: httpHeaders, in: uiView, coordinator: context.coordinator)
        }
        uiView.playerLayer.videoGravity = isHero ? .resizeAspect : .resizeAspectFill
        if let player = context.coordinator.player {
            player.isMuted = isMuted
            if isOutgoing {
                context.coordinator.beginAudioFadeOut(player: player, duration: SlideTiming.fadeSec)
            }
            if isPaused {
                if player.timeControlStatus != .paused {
                    player.pause()
                }
            } else if !isOutgoing && !context.coordinator.hasFinishedPlaying && player.timeControlStatus == .paused {
                player.play()
            }
        }
    }

    static func dismantleUIView(_ uiView: PlayerContainerView, coordinator: Coordinator) {
        coordinator.cleanup()
        coordinator.requestedURL = nil
        uiView.playerLayer.player = nil
    }

    private func handlePlaybackFailure(in view: PlayerContainerView, coordinator coord: Coordinator) {
        guard !coord.isOutgoing, !coord.transitionTriggered else { return }

        if !coord.didFallback, let fb = fallbackURL, fb != coord.activeURL {
            let failedLocalURL = coord.activeURL
            coord.didFallback = true
            if failedLocalURL?.isFileURL == true {
                let id = itemId
                let name = fileName
                Task.detached(priority: .utility) {
                    await VideoDiskCache.shared.removeCachedFile(itemId: id, fileName: name)
                }
            }
            coord.cleanup()
            coord.requestedURL = url
            coord.didFallback = true
            view.alpha = 0
            setupPlayer(url: fb, headers: [:], in: view, coordinator: coord)
            return
        }

        coord.hasFinishedPlaying = true
        coord.transitionTriggered = true
        onVideoFailed(slideId)
    }

    private func setupPlayer(
        url targetURL: URL,
        headers: [String: String],
        in view: PlayerContainerView,
        coordinator coord: Coordinator
    ) {
        let asset: AVURLAsset
        if !targetURL.isFileURL && !headers.isEmpty {
            asset = AVURLAsset(url: targetURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            asset = AVURLAsset(url: targetURL)
        }
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.isMuted = isMuted
        if targetURL.isFileURL {
            player.automaticallyWaitsToMinimizeStalling = false
            playerItem.preferredForwardBufferDuration = 0
        } else {
            player.automaticallyWaitsToMinimizeStalling = true
            playerItem.preferredForwardBufferDuration = 6.0
        }

        view.playerLayer.player = player
        view.playerLayer.videoGravity = isHero ? .resizeAspect : .resizeAspectFill

        coord.isPaused = isPaused
        coord.isOutgoing = isOutgoing
        coord.hasFinishedPlaying = false
        coord.transitionTriggered = false
        coord.didStartAudioFade = false
        coord.activeURL = targetURL
        coord.lastObservedSeconds = -1
        coord.lastHeartbeatAt = .distantPast
        coord.player = player

        coord.readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                UIView.animate(withDuration: 0.35) {
                    view.alpha = 1.0
                }
            }
        }

        coord.itemStatusObservation = playerItem.observe(\.status, options: [.new]) { item, _ in
            if item.status == .failed {
                DispatchQueue.main.async {
                    handlePlaybackFailure(in: view, coordinator: coord)
                }
            }
        }

        coord.failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            handlePlaybackFailure(in: view, coordinator: coord)
        }

        coord.stalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: playerItem,
            queue: .main
        ) { [weak player] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let player, !coord.isPaused, !coord.isOutgoing, !coord.hasFinishedPlaying else { return }
                if player.timeControlStatus != .playing {
                    player.play()
                }
            }
        }

        let currentSlideId = slideId
        let transitionHandler = onVideoTransitionPoint
        let heartbeatHandler = onVideoHeartbeat
        let leadSec = SlideTiming.videoLeadSec

        // Start the next mosaic's crossfade shortly BEFORE the video ends (if the minimum
        // slide duration is already reached) so the transition finishes as the video ends.
        coord.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
            queue: .main
        ) { [weak player] time in
            guard let player, let item = player.currentItem else { return }
            guard !coord.isOutgoing, !coord.transitionTriggered, !coord.isPaused else { return }
            if time.seconds.isFinite && time.seconds > coord.lastObservedSeconds + 0.05 {
                coord.lastObservedSeconds = time.seconds
                let now = Date()
                if now.timeIntervalSince(coord.lastHeartbeatAt) >= 5.0 {
                    coord.lastHeartbeatAt = now
                    heartbeatHandler(currentSlideId)
                }
            }
            let duration = item.duration.seconds
            guard duration.isFinite, duration > 0 else { return }
            if time.seconds >= duration - leadSec {
                if transitionHandler(currentSlideId) {
                    coord.transitionTriggered = true
                }
            }
        }

        coord.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            if coord.isOutgoing || coord.transitionTriggered {
                coord.hasFinishedPlaying = true
                player.pause()
                return
            }
            if transitionHandler(currentSlideId) {
                coord.transitionTriggered = true
                coord.hasFinishedPlaying = true
                player.pause()
                return
            }
            // Minimum slide duration not reached yet: loop the video.
            coord.hasFinishedPlaying = false
            coord.lastObservedSeconds = -1
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                if !coord.isPaused && !coord.isOutgoing {
                    player.play()
                }
            }
        }

        if needsOrientationProbe {
            coord.sizeTask = Task {
                if let tracks = try? await asset.loadTracks(withMediaType: .video),
                   let track = tracks.first,
                   let natural = try? await track.load(.naturalSize),
                   let transform = try? await track.load(.preferredTransform) {
                    let rect = CGRect(origin: .zero, size: natural).applying(transform)
                    let resolved = CGSize(width: abs(rect.width), height: abs(rect.height))
                    await MainActor.run {
                        onOrientationDetected(resolved)
                    }
                }
            }
        }

        if !isPaused {
            player.play()
        }
    }
}
