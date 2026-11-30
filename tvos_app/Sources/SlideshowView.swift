import CoreImage
import SwiftUI
import UIKit

private enum QRCodeRenderer {
    private static let context = CIContext()

    static func makeImage(from string: String) -> UIImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

private enum SettingsFocus: Hashable {
    case serverField
    case layout
    case mute
    case pause
    case refreshDrive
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
    @State private var settingsAutoCloseTask: Task<Void, Never>?
    @State private var isEditingServerField = false
    @State private var settingsQRImage: UIImage?
    @FocusState private var focusedSetting: SettingsFocus?

    private let clockTimer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color(red: 0.02, green: 0.03, blue: 0.05)
                .ignoresSafeArea()

            if client.needsPinAuth {
                pinPromptView
            } else if client.activeSlide != nil {
                ZStack {
                    if let slideA = client.deckA, !slideA.tiles.isEmpty {
                        SlideCanvasView(slide: slideA, isOutgoing: !client.activeDeckIsA)
                            .id(slideA.id)
                            .zIndex(client.activeDeckIsA ? 2 : 1)
                            .opacity(client.activeDeckIsA ? client.topDeckOpacity : 1.0)
                            .ignoresSafeArea()
                    }
                    if let slideB = client.deckB, !slideB.tiles.isEmpty {
                        SlideCanvasView(slide: slideB, isOutgoing: client.activeDeckIsA)
                            .id(slideB.id)
                            .zIndex(client.activeDeckIsA ? 1 : 2)
                            .opacity(client.activeDeckIsA ? 1.0 : client.topDeckOpacity)
                            .ignoresSafeArea()
                    }
                }
                .ignoresSafeArea()
            } else {
                emptyOrErrorView
            }

            if client.settings.show_clock && client.activeSlide != nil && !client.needsPinAuth {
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

            if !showOverlay && !client.needsPinAuth && client.activeSlide != nil {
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
            cancelSettingsAutoCloseTimer()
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
                cancelSettingsAutoCloseTimer()
                client.stop()
            @unknown default:
                break
            }
        }
        .onChange(of: showOverlay) { open in
            if !open {
                cancelSettingsAutoCloseTimer()
                isEditingServerField = false
            }
        }
    }

    private func resetSettingsAutoCloseTimer() {
        settingsAutoCloseTask?.cancel()
        guard showOverlay, !isEditingServerField else { return }
        settingsAutoCloseTask = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if showOverlay && !isEditingServerField {
                    showOverlay = false
                }
            }
        }
    }

    private func cancelSettingsAutoCloseTimer() {
        settingsAutoCloseTask?.cancel()
        settingsAutoCloseTask = nil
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

            HStack(alignment: .center, spacing: 36) {
                VStack(spacing: 22) {
                    Text("Apple TV Souvenirs — Réglages")
                        .font(.title2.bold())

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Adresse du serveur Home Assistant")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        TextField("http://homeassistant.local:8090", text: $serverInput)
                            .frame(width: 680)
                            .focused($focusedSetting, equals: .serverField)
                    }

                    HStack(spacing: 16) {
                        Button(client.effectiveLayoutMode == "single" ? "Mode : Solo" : "Mode : Mosaïque") {
                            client.toggleLayoutMode()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .layout)

                        Button(client.effectiveMuted ? "Son : Muet" : "Son : Activé") {
                            client.toggleMute()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .mute)

                        Button(client.isPaused ? "Reprendre" : "Pause") {
                            client.togglePause()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .pause)

                        Button("↻ Actualiser Drive") {
                            client.refreshLibraryNow()
                            showOverlay = false
                        }
                        .focused($focusedSetting, equals: .refreshDrive)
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
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    if let qr = settingsQRImage {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 210, height: 210)
                            .padding(14)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    }
                    Text("Ajouter des médias")
                        .font(.headline)
                    Text("Scannez sur le même Wi-Fi")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(client.shareWebURL)
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 250)
                }
            }
            .padding(40)
            .background(Color(red: 0.09, green: 0.12, blue: 0.18), in: RoundedRectangle(cornerRadius: 24))
            .overlay(
                RoundedRectangle(cornerRadius: 24)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
        }
        .onAppear {
            settingsQRImage = QRCodeRenderer.makeImage(from: client.shareWebURL)
            resetSettingsAutoCloseTimer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                focusedSetting = client.activeSlide == nil ? .save : .close
            }
        }
        .onDisappear {
            cancelSettingsAutoCloseTimer()
        }
        .onChange(of: focusedSetting) { _ in
            resetSettingsAutoCloseTimer()
        }
        .onChange(of: serverInput) { _ in
            resetSettingsAutoCloseTimer()
        }
        .onChange(of: client.shareWebURL) { newURL in
            settingsQRImage = QRCodeRenderer.makeImage(from: newURL)
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { _ in
            isEditingServerField = true
            cancelSettingsAutoCloseTimer()
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { _ in
            isEditingServerField = false
            resetSettingsAutoCloseTimer()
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

            Group {
                switch slide.layout {
                case .heroSingle:
                    if let first = slide.tiles.first {
                        tileView(item: first, index: 0, isHero: true)
                            .frame(width: w, height: h)
                    }

                case .trioPortrait:
                    HStack(spacing: spacing) {
                        ForEach(0..<min(3, slide.tiles.count), id: \.self) { idx in
                            tileView(item: slide.tiles[idx], index: idx, isHero: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                        }
                    }
                    .padding(spacing)

                case .duoPortrait:
                    HStack(spacing: spacing) {
                        ForEach(0..<min(2, slide.tiles.count), id: \.self) { idx in
                            tileView(item: slide.tiles[idx], index: idx, isHero: false)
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
            .frame(width: w, height: h)
            .background(Color(red: 0.02, green: 0.03, blue: 0.05))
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
                directDriveToken: client.activeDirectDriveToken,
                slideId: slide.id,
                isHero: isHero,
                isMuted: client.effectiveMuted,
                isPaused: client.isPaused,
                isOutgoing: isOutgoing,
                needsOrientationProbe: client.orientation(for: item) == .unknown,
                onOrientationDetected: { size in
                    client.updateOrientation(for: item.id, size: size)
                },
                onVideoTransitionPoint: { sid in
                    client.videoReachedTransitionPoint(slideId: sid)
                },
                onVideoHeartbeat: { sid in
                    client.notifyVideoHeartbeat(slideId: sid)
                },
                onVideoFailed: { sid in
                    client.notifyVideoFailed(slideId: sid)
                }
            )
            .id("video-\(item.id)")
        } else {
            PhotoTileView(
                item: item,
                url: url,
                fallbackThumbURL: client.thumbURL(for: item, size: 2048),
                directDriveToken: client.activeDirectDriveToken,
                isHero: isHero,
                kenBurnsSeed: slide.variantSeed + index,
                slideDurationSec: client.effectivePhotoDurationSec,
                isPaused: client.isPaused,
                isOutgoing: isOutgoing,
                onOrientationDetected: { size in
                    client.updateOrientation(for: item.id, size: size)
                }
            )
            .id("photo-slot-\(index)")
        }
    }
}
