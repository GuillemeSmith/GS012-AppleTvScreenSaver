import AVFoundation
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

    func get(_ key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: UIImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    @discardableResult
    func prefetch(url: URL?, cacheKey: String) async -> UIImage? {
        if let existing = get(cacheKey) {
            return existing
        }
        guard let url else { return nil }
        do {
            let (data, resp) = try await URLSession.shared.data(from: url)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                return nil
            }
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                Self.decodeDownsampled(data: data, maxPixelSize: 2160)
            }.value
            guard let prepared = decoded else { return nil }
            set(prepared, for: cacheKey)
            return prepared
        } catch {
            return nil
        }
    }

    nonisolated private static func decodeDownsampled(data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        return UIImage(data: data)
    }
}

struct PhotoTileView: View {
    let item: MediaItem
    let url: URL?
    let isHero: Bool
    let kenBurnsSeed: Int
    let slideDurationSec: Int
    let isPaused: Bool
    let isOutgoing: Bool
    let onOrientationDetected: (CGSize) -> Void

    @State private var displayedImage: UIImage?
    @State private var previousImage: UIImage?
    @State private var crossfadeOpacity: Double = 1.0
    @State private var animateKB = false
    @State private var clearPrevTask: Task<Void, Never>?

    init(
        item: MediaItem,
        url: URL?,
        isHero: Bool,
        kenBurnsSeed: Int,
        slideDurationSec: Int,
        isPaused: Bool,
        isOutgoing: Bool,
        onOrientationDetected: @escaping (CGSize) -> Void
    ) {
        self.item = item
        self.url = url
        self.isHero = isHero
        self.kenBurnsSeed = kenBurnsSeed
        self.slideDurationSec = slideDurationSec
        self.isPaused = isPaused
        self.isOutgoing = isOutgoing
        self.onOrientationDetected = onOrientationDetected
        _displayedImage = State(initialValue: ImageMemoryCache.shared.get(item.id))
    }

    private var kenBurnsDuration: Double {
        Double(max(6, slideDurationSec)) + 3.0
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.05, green: 0.08, blue: 0.14)

                if let prev = previousImage {
                    renderedImage(prev, size: geo.size, animated: false)
                }

                if let image = displayedImage {
                    renderedImage(image, size: geo.size, animated: true)
                        .opacity(crossfadeOpacity)
                }
            }
        }
        .onAppear {
            if let existing = displayedImage {
                onOrientationDetected(existing.size)
                triggerKenBurns()
            }
        }
        .task(id: item.id) {
            await loadOrCrossfadeToCurrentItem()
        }
        .onDisappear {
            clearPrevTask?.cancel()
            clearPrevTask = nil
        }
        .onChange(of: isPaused) { paused in
            if !paused && displayedImage != nil && !animateKB {
                withAnimation(.linear(duration: kenBurnsDuration)) {
                    animateKB = true
                }
            }
        }
    }

    @ViewBuilder
    private func renderedImage(_ image: UIImage, size: CGSize, animated: Bool) -> some View {
        let isPortrait = image.size.height > image.size.width * 1.05
        ZStack {
            if isHero && isPortrait {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(1.18)
                    .blur(radius: 42)
                    .opacity(0.45)
                    .clipped()
            }

            Image(uiImage: image)
                .resizable()
                .modifier(TileAspectModifier(fill: !isHero))
                .frame(width: size.width, height: size.height)
                .scaleEffect(animated && animateKB ? 1.08 : 1.0)
                .offset(
                    x: animated && animateKB ? (kenBurnsSeed % 2 == 0 ? -10 : 10) : 0,
                    y: animated && animateKB ? -8 : 0
                )
                .clipped()
        }
    }

    private func loadOrCrossfadeToCurrentItem() async {
        let targetId = item.id
        let newImage: UIImage?
        if let cached = ImageMemoryCache.shared.get(targetId) {
            newImage = cached
        } else {
            newImage = await ImageMemoryCache.shared.prefetch(url: url, cacheKey: targetId)
        }
        guard !Task.isCancelled, let loaded = newImage else { return }

        await MainActor.run {
            onOrientationDetected(loaded.size)
        }
        if let old = displayedImage, old !== loaded {
            await MainActor.run {
                clearPrevTask?.cancel()
                previousImage = old
                crossfadeOpacity = 0.0
                animateKB = false
                displayedImage = loaded
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.75)) {
                    crossfadeOpacity = 1.0
                }
                triggerKenBurns()
                clearPrevTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 820_000_000)
                    guard !Task.isCancelled else { return }
                    previousImage = nil
                }
            }
        } else {
            await MainActor.run {
                displayedImage = loaded
                crossfadeOpacity = 1.0
                triggerKenBurns()
            }
        }
    }

    private func triggerKenBurns() {
        guard !isPaused, !isOutgoing, !animateKB else { return }
        DispatchQueue.main.async {
            withAnimation(.linear(duration: kenBurnsDuration)) {
                animateKB = true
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
    let slideId: UUID
    let isHero: Bool
    let isMuted: Bool
    let isPaused: Bool
    let isOutgoing: Bool
    let needsOrientationProbe: Bool
    let onOrientationDetected: (CGSize) -> Void
    let onVideoEnded: (UUID) -> Void

    @State private var posterImage: UIImage?
    @State private var resolvedVideoURL: URL

    init(
        item: MediaItem,
        videoURL: URL,
        thumbURL: URL?,
        slideId: UUID,
        isHero: Bool,
        isMuted: Bool,
        isPaused: Bool,
        isOutgoing: Bool,
        needsOrientationProbe: Bool,
        onOrientationDetected: @escaping (CGSize) -> Void,
        onVideoEnded: @escaping (UUID) -> Void
    ) {
        self.item = item
        self.videoURL = videoURL
        self.thumbURL = thumbURL
        self.slideId = slideId
        self.isHero = isHero
        self.isMuted = isMuted
        self.isPaused = isPaused
        self.isOutgoing = isOutgoing
        self.needsOrientationProbe = needsOrientationProbe
        self.onOrientationDetected = onOrientationDetected
        self.onVideoEnded = onVideoEnded
        _posterImage = State(initialValue: ImageMemoryCache.shared.get("thumb:\(item.id)"))
        let cachedURL = VideoDiskCache.shared.cachedFileURL(
            itemId: item.id,
            fileName: item.name,
            expectedSize: item.size
        )
        _resolvedVideoURL = State(initialValue: cachedURL ?? videoURL)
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
                    slideId: slideId,
                    isHero: isHero,
                    isMuted: isOutgoing ? true : isMuted,
                    isPaused: isPaused,
                    isOutgoing: isOutgoing,
                    needsOrientationProbe: needsOrientationProbe,
                    onOrientationDetected: onOrientationDetected,
                    onVideoEnded: onVideoEnded
                )
            }
        }
        .task(id: item.id) {
            if posterImage == nil,
               let loaded = await ImageMemoryCache.shared.prefetch(url: thumbURL, cacheKey: "thumb:\(item.id)") {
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
    let slideId: UUID
    let isHero: Bool
    let isMuted: Bool
    let isPaused: Bool
    let isOutgoing: Bool
    let needsOrientationProbe: Bool
    let onOrientationDetected: (CGSize) -> Void
    let onVideoEnded: (UUID) -> Void

    final class Coordinator {
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?
        var readyObservation: NSKeyValueObservation?
        var sizeTask: Task<Void, Never>?
        var currentURL: URL?
        var isPaused = false
        var isOutgoing = false
        var hasFinishedPlaying = false

        func cleanup() {
            sizeTask?.cancel()
            sizeTask = nil
            readyObservation?.invalidate()
            readyObservation = nil
            if let obs = endObserver {
                NotificationCenter.default.removeObserver(obs)
                endObserver = nil
            }
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            currentURL = nil
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        setupPlayer(in: view, context: context)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        context.coordinator.isPaused = isPaused
        context.coordinator.isOutgoing = isOutgoing
        if context.coordinator.currentURL != url {
            context.coordinator.cleanup()
            uiView.alpha = 0
            setupPlayer(in: uiView, context: context)
        }
        uiView.playerLayer.videoGravity = isHero ? .resizeAspect : .resizeAspectFill
        if let player = context.coordinator.player {
            player.isMuted = isOutgoing ? true : isMuted
            if isPaused {
                player.pause()
            } else if !isOutgoing && !context.coordinator.hasFinishedPlaying && player.timeControlStatus != .playing {
                player.play()
            }
        }
    }

    static func dismantleUIView(_ uiView: PlayerContainerView, coordinator: Coordinator) {
        coordinator.cleanup()
        uiView.playerLayer.player = nil
    }

    private func setupPlayer(in view: PlayerContainerView, context: Context) {
        let asset = AVURLAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.isMuted = isOutgoing ? true : isMuted
        if url.isFileURL {
            player.automaticallyWaitsToMinimizeStalling = false
            playerItem.preferredForwardBufferDuration = 0
        } else {
            player.automaticallyWaitsToMinimizeStalling = true
            playerItem.preferredForwardBufferDuration = 4.0
        }

        view.playerLayer.player = player
        view.playerLayer.videoGravity = isHero ? .resizeAspect : .resizeAspectFill

        context.coordinator.isPaused = isPaused
        context.coordinator.isOutgoing = isOutgoing
        context.coordinator.hasFinishedPlaying = false
        context.coordinator.currentURL = url
        context.coordinator.player = player

        context.coordinator.readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                UIView.animate(withDuration: 0.35) {
                    view.alpha = 1.0
                }
            }
        }

        let coord = context.coordinator
        context.coordinator.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            coord.hasFinishedPlaying = true
            guard !coord.isOutgoing else {
                player.pause()
                return
            }
            onVideoEnded(slideId)
        }

        if needsOrientationProbe {
            context.coordinator.sizeTask = Task {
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
