import SwiftUI
import UIKit

private enum SettingsFocus: Hashable {
    case serverField
    case layout
    case mute
    case pause
    case save
    case next
    case close
}

struct SlideshowView: View {
    @EnvironmentObject private var client: ServerClient
    @Environment(\.scenePhase) private var scenePhase

    @State private var showOverlay = false
    @State private var serverInput = ""
    @State private var pinInput = ""
    @State private var now = Date()
    @State private var showRemoteHint = false
    @State private var hintTask: Task<Void, Never>?
    @FocusState private var focusedSetting: SettingsFocus?

    private let clockTimer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color(red: 0.02, green: 0.03, blue: 0.05)
                .ignoresSafeArea()

            if client.needsPinAuth {
                pinPromptView
            } else if client.currentSlide != nil {
                ZStack {
                    if let prev = client.previousSlide, !prev.tiles.isEmpty {
                        SlideCanvasView(slide: prev, isOutgoing: true)
                            .id(prev.id)
                            .ignoresSafeArea()
                    }
                    if let curr = client.currentSlide, !curr.tiles.isEmpty {
                        SlideCanvasView(slide: curr, isOutgoing: false)
                            .id(curr.id)
                            .opacity(client.incomingOpacity)
                            .ignoresSafeArea()
                    }
                }
                .ignoresSafeArea()
            } else {
                emptyOrErrorView
            }

            if client.settings.show_clock && client.currentSlide != nil && !client.needsPinAuth {
                VStack {
                    Spacer()
                    HStack {
                        Text(formattedClock(now))
                            .font(.system(size: 56, weight: .semibold, design: .rounded))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.85), radius: 14, x: 0, y: 2)
                        Spacer()
                        if showRemoteHint && !showOverlay {
                            Text("Clic central : Réglages • ◀ ▶ : Naviguer • Retour : Quitter")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.88))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(.ultraThinMaterial, in: Capsule())
                                .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, 48)
                    .padding(.bottom, 36)
                }
                .allowsHitTesting(false)
            }

            if client.isPaused && !showOverlay {
                VStack {
                    HStack {
                        Spacer()
                        Label("En pause", systemImage: "pause.circle.fill")
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(32)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            if !showOverlay && !client.needsPinAuth && client.currentSlide != nil {
                RemoteInputCatcher(
                    onOpenSettings: {
                        serverInput = client.serverURL
                        showOverlay = true
                    },
                    onTogglePause: {
                        client.togglePause()
                    },
                    onStep: { step in
                        client.showStep(step)
                    }
                )
                .ignoresSafeArea()
            }

            if showOverlay {
                settingsOverlay
            }
        }
        .onReceive(clockTimer) { tick in
            now = tick
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            serverInput = client.serverURL
            client.start()
            flashRemoteHint()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            hintTask?.cancel()
            client.stop()
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                client.start()
                flashRemoteHint()
            case .inactive, .background:
                UIApplication.shared.isIdleTimerDisabled = false
                client.stop()
            @unknown default:
                break
            }
        }
    }

    private func flashRemoteHint() {
        hintTask?.cancel()
        withAnimation(.easeInOut(duration: 0.35)) {
            showRemoteHint = true
        }
        hintTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.5)) {
                    showRemoteHint = false
                }
            }
        }
    }

    private func formattedClock(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "fr_FR")
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: date)
    }

    private var emptyOrErrorView: some View {
        VStack(spacing: 24) {
            if client.isLoading {
                ProgressView("Connexion au serveur Souvenirs...")
                    .font(.title3)
            } else {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 64))
                    .foregroundColor(.blue)
                Text("Apple TV Souvenirs")
                    .font(.title2.bold())
                Text(client.errorMessage ?? "Aucun média trouvé sur le serveur.")
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 700)
                HStack(spacing: 20) {
                    Button("Réessayer") {
                        client.reconnect()
                    }
                    Button("Configurer le serveur") {
                        serverInput = client.serverURL
                        showOverlay = true
                    }
                }
            }
        }
        .padding(40)
    }

    private var pinPromptView: some View {
        VStack(spacing: 24) {
            Image(systemName: "lock.shield")
                .font(.system(size: 56))
                .foregroundColor(.blue)
            Text("Serveur protégé par PIN")
                .font(.title2.bold())
            if let err = client.errorMessage {
                Text(err)
                    .foregroundColor(.red)
            }
            SecureField("Code PIN", text: $pinInput)
                .frame(maxWidth: 360)
            HStack(spacing: 20) {
                Button("Déverrouiller") {
                    Task {
                        _ = await client.loginWithPin(pinInput)
                    }
                }
                Button("Changer l'adresse serveur") {
                    serverInput = client.serverURL
                    showOverlay = true
                }
            }
        }
        .padding(40)
    }

    private var settingsOverlay: some View {
        ZStack {
            Color.black.opacity(0.76)
                .ignoresSafeArea()

            VStack(spacing: 26) {
                Text("Apple TV Souvenirs — Réglages")
                    .font(.title2.bold())

                VStack(alignment: .leading, spacing: 10) {
                    Text("Adresse du serveur Home Assistant")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    TextField("http://homeassistant.local:8090", text: $serverInput)
                        .frame(width: 720)
                        .focused($focusedSetting, equals: .serverField)
                }

                HStack(spacing: 18) {
                    Button(client.effectiveLayoutMode == "single" ? "Mode : Solo (Passer en Mosaïque)" : "Mode : Mosaïque (Passer en Solo)") {
                        client.toggleLayoutMode()
                    }
                    .focused($focusedSetting, equals: .layout)

                    Button(client.effectiveMuted ? "Son : Muet (Activer)" : "Son : Activé (Couper)") {
                        client.toggleMute()
                    }
                    .focused($focusedSetting, equals: .mute)

                    Button(client.isPaused ? "Reprendre" : "Mettre en pause") {
                        client.togglePause()
                    }
                    .focused($focusedSetting, equals: .pause)
                }

                HStack(spacing: 18) {
                    Button("Enregistrer & Reconnecter") {
                        client.serverURL = serverInput
                        showOverlay = false
                        client.reconnect()
                    }
                    .focused($focusedSetting, equals: .save)

                    Button("Suivant ⏭") {
                        showOverlay = false
                        client.showStep(1)
                    }
                    .focused($focusedSetting, equals: .next)

                    Button("Fermer") {
                        showOverlay = false
                    }
                    .focused($focusedSetting, equals: .close)
                }

                Text("Clic central = Réglages • Gauche/Droite = Précédent/Suivant • Play/Pause = Pause • Menu/Retour = Quitter l'app")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(44)
            .background(Color(red: 0.09, green: 0.12, blue: 0.18), in: RoundedRectangle(cornerRadius: 24))
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                focusedSetting = client.currentSlide == nil ? .save : .close
            }
        }
        .onExitCommand {
            showOverlay = false
        }
    }
}

private struct SlideCanvasView: View {
    @EnvironmentObject private var client: ServerClient
    let slide: SlideDescriptor
    let isOutgoing: Bool

    private let spacing: CGFloat = 12
    private let corner: CGFloat = 18

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            switch slide.layout {
            case .heroSingle:
                if let first = slide.tiles.first {
                    tileView(item: first, index: 0, isHero: true)
                        .frame(width: w, height: h)
                }

            case .trioPortrait:
                HStack(spacing: spacing) {
                    ForEach(Array(slide.tiles.prefix(3).enumerated()), id: \.element.id) { idx, item in
                        tileView(item: item, index: idx, isHero: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    }
                }
                .padding(spacing)

            case .duoPortrait:
                HStack(spacing: spacing) {
                    ForEach(Array(slide.tiles.prefix(2).enumerated()), id: \.element.id) { idx, item in
                        tileView(item: item, index: idx, isHero: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    }
                }
                .padding(spacing)

            case .bentoLeft:
                if slide.tiles.count >= 3 {
                    let leftW = (w - spacing * 3) * 0.42
                    let rightW = (w - spacing * 3) * 0.58
                    HStack(spacing: spacing) {
                        tileView(item: slide.tiles[0], index: 0, isHero: false)
                            .frame(width: leftW, height: h - spacing * 2)
                            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))

                        VStack(spacing: spacing) {
                            tileView(item: slide.tiles[1], index: 1, isHero: false)
                                .frame(width: rightW)
                                .frame(maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                            tileView(item: slide.tiles[2], index: 2, isHero: false)
                                .frame(width: rightW)
                                .frame(maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        }
                    }
                    .padding(spacing)
                }

            case .bentoRight:
                if slide.tiles.count >= 3 {
                    let leftW = (w - spacing * 3) * 0.58
                    let rightW = (w - spacing * 3) * 0.42
                    HStack(spacing: spacing) {
                        VStack(spacing: spacing) {
                            tileView(item: slide.tiles[0], index: 0, isHero: false)
                                .frame(width: leftW)
                                .frame(maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                            tileView(item: slide.tiles[1], index: 1, isHero: false)
                                .frame(width: leftW)
                                .frame(maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        }

                        tileView(item: slide.tiles[2], index: 2, isHero: false)
                            .frame(width: rightW, height: h - spacing * 2)
                            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    }
                    .padding(spacing)
                }

            case .grid2x2:
                if slide.tiles.count >= 4 {
                    VStack(spacing: spacing) {
                        HStack(spacing: spacing) {
                            tileView(item: slide.tiles[0], index: 0, isHero: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                            tileView(item: slide.tiles[1], index: 1, isHero: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        }
                        HStack(spacing: spacing) {
                            tileView(item: slide.tiles[2], index: 2, isHero: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                            tileView(item: slide.tiles[3], index: 3, isHero: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        }
                    }
                    .padding(spacing)
                }
            }
        }
    }

    @ViewBuilder
    private func tileView(item: MediaItem, index: Int, isHero: Bool) -> some View {
        let url = client.mediaURL(for: item)
        if item.isVideo, let videoURL = url {
            VideoTileBoxView(
                item: item,
                videoURL: videoURL,
                thumbURL: client.thumbURL(for: item),
                slideId: slide.id,
                isHero: isHero,
                isMuted: client.effectiveMuted,
                isPaused: client.isPaused,
                isOutgoing: isOutgoing,
                needsOrientationProbe: client.orientation(for: item) == .unknown,
                onOrientationDetected: { size in
                    client.updateOrientation(for: item.id, size: size)
                },
                shouldLoopShortVideo: { sid in
                    client.shouldLoopShortVideo(slideId: sid)
                },
                onVideoEnded: { sid in
                    client.notifyVideoEnded(slideId: sid)
                }
            )
        } else {
            PhotoTileView(
                item: item,
                url: url,
                isHero: isHero,
                kenBurnsSeed: slide.variantSeed + index,
                slideDurationSec: client.settings.photo_duration_sec,
                isPaused: client.isPaused,
                isOutgoing: isOutgoing,
                onOrientationDetected: { size in
                    client.updateOrientation(for: item.id, size: size)
                }
            )
        }
    }
}
