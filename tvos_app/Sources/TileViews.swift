import AVFoundation
import SwiftUI
import UIKit

final class ImageMemoryCache {
    static let shared = ImageMemoryCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 40
        return c
    }()

    func get(_ id: String) -> UIImage? {
        cache.object(forKey: id as NSString)
    }

    func set(_ image: UIImage, for id: String) {
        cache.setObject(image, forKey: id as NSString)
    }
}

struct PhotoTileView: View {
    let item: MediaItem
    let url: URL?
    let isHero: Bool
    let kenBurnsSeed: Int
    let isPaused: Bool
    let onOrientationDetected: (CGSize) -> Void

    @State private var uiImage: UIImage?
    @State private var animateKB = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(red: 0.05, green: 0.08, blue: 0.14)
                if let image = uiImage {
                    let isPortrait = image.size.height > image.size.width * 1.05
                    if isHero && isPortrait {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(1.18)
                            .blur(radius: 42)
                            .opacity(0.45)
                            .clipped()
                    }

                    Image(uiImage: image)
                        .resizable()
                        .modifier(TileAspectModifier(fill: !isHero))
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(animateKB ? 1.08 : 1.0)
                        .offset(
                            x: animateKB ? (kenBurnsSeed % 2 == 0 ? -10 : 10) : 0,
                            y: animateKB ? -8 : 0
                        )
                        .clipped()
                } else {
                    ProgressView()
                        .tint(.white.opacity(0.5))
                }
            }
        }
        .task(id: item.id) {
            await loadImage()
        }
        .onChange(of: isPaused) { paused in
            if !paused && uiImage != nil && !animateKB {
                withAnimation(.easeInOut(duration: 14)) {
                    animateKB = true
                }
            }
        }
    }

    private func loadImage() async {
        if let cached = ImageMemoryCache.shared.get(item.id) {
            uiImage = cached
            onOrientationDetected(cached.size)
            triggerKenBurns()
            return
        }
        guard let url else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            if let decoded = UIImage(data: data) {
                ImageMemoryCache.shared.set(decoded, for: item.id)
                await MainActor.run {
                    uiImage = decoded
                    onOrientationDetected(decoded.size)
                    triggerKenBurns()
                }
            }
        } catch {
            // Ignore transient load error
        }
    }

    private func triggerKenBurns() {
        animateKB = false
        guard !isPaused else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            withAnimation(.easeInOut(duration: 14)) {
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

final class PlayerContainerView: UIView {
    let playerLayer = AVPlayerLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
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
    let onOrientationDetected: (CGSize) -> Void
    let shouldLoopShortVideo: (UUID) -> Bool
    let onVideoEnded: (UUID) -> Void

    final class Coordinator {
        var player: AVPlayer?
        var endObserver: NSObjectProtocol?
        var sizeTask: Task<Void, Never>?
        var currentURL: URL?
        var isPaused = false

        func cleanup() {
            sizeTask?.cancel()
            sizeTask = nil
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
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        setupPlayer(in: view, context: context)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        context.coordinator.isPaused = isPaused
        if context.coordinator.currentURL != url {
            context.coordinator.cleanup()
            setupPlayer(in: uiView, context: context)
        }
        uiView.playerLayer.videoGravity = isHero ? .resizeAspect : .resizeAspectFill
        if let player = context.coordinator.player {
            player.isMuted = isMuted
            if isPaused {
                player.pause()
            } else if player.timeControlStatus != .playing {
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
        player.isMuted = isMuted

        view.playerLayer.player = player
        view.playerLayer.videoGravity = isHero ? .resizeAspect : .resizeAspectFill

        context.coordinator.isPaused = isPaused
        context.coordinator.currentURL = url
        context.coordinator.player = player

        let coord = context.coordinator
        context.coordinator.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            if shouldLoopShortVideo(slideId) {
                player.seek(to: .zero)
                if !coord.isPaused {
                    player.play()
                }
            } else {
                onVideoEnded(slideId)
            }
        }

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

        if !isPaused {
            player.play()
        }
    }
}
