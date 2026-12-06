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
    case layout
    case mute
    case pause
    case duration
    case shuffle
    case clock
    case refreshDrive
    case next
    case language
    case driveConnection
    case close
}

struct SlideshowView: View {
    @EnvironmentObject private var client: ServerClient
    @Environment(\.scenePhase) private var scenePhase

    @State private var showOverlay = false
    @State private var showConnectionPage = false
    @State private var showManualForm = false
    @State private var confirmResetMaster = false
    @State private var manualClientId = ""
    @State private var manualClientSecret = ""
    @State private var manualFolderName = "AppleTV-Souvenirs"
    @State private var manualAuthCode = ""
    @State private var manualAuthURL = ""
    @State private var manualAuthError: String?
    @State private var isManualBusy = false
    @State private var now = Date()
    @State private var showRemoteHint = false
    @State private var hintTask: Task<Void, Never>?
    @State private var settingsAutoCloseTask: Task<Void, Never>?
    @State private var settingsQRImage: UIImage?
    @FocusState private var focusedSetting: SettingsFocus?

    private let clockTimer = Timer.publish(every: 10, on: .main, in: .common).autoconnect()

    private var showingConnectionScreen: Bool {
        !client.driveStatus.connected || showConnectionPage
    }

    var body: some View {
        ZStack {
            Color(red: 0.02, green: 0.03, blue: 0.05)
                .ignoresSafeArea()

            if showingConnectionScreen {
                driveConnectionView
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

            if client.settings.show_clock && client.activeSlide != nil && !showingConnectionScreen {
                VStack {
                    Spacer()
                    HStack {
                        Text(formattedClock(now))
                            .font(.system(size: 56, weight: .semibold, design: .rounded))
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.85), radius: 14, x: 0, y: 2)
                        Spacer()
                        if showRemoteHint && !showOverlay {
                            Text(t(
                                "Center click: Settings • ◀ ▶: Navigate • Menu: Exit",
                                "Clic central : Réglages • ◀ ▶ : Naviguer • Retour : Quitter"
                            ))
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

            if client.isPaused && !showOverlay && !showingConnectionScreen {
                VStack {
                    HStack {
                        Spacer()
                        Label(t("Paused", "En pause"), systemImage: "pause.circle.fill")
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

            if !showOverlay && !showingConnectionScreen && client.activeSlide != nil {
                RemoteInputCatcher(
                    onOpenSettings: {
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

            if showOverlay && !showingConnectionScreen {
                settingsOverlay
            }
        }
        .onReceive(clockTimer) { tick in
            now = tick
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            client.start()
            settingsQRImage = QRCodeRenderer.makeImage(from: client.localWebURL)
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
            case .inactive:
                UIApplication.shared.isIdleTimerDisabled = false
                cancelSettingsAutoCloseTimer()
            case .background:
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
            }
        }
        .onChange(of: client.localWebURL) { newURL in
            settingsQRImage = QRCodeRenderer.makeImage(from: newURL)
        }
        .onChange(of: client.driveStatus.connected) { connected in
            if connected {
                showManualForm = false
                manualAuthURL = ""
                manualAuthCode = ""
                manualAuthError = nil
            }
        }
    }

    private func resetSettingsAutoCloseTimer() {
        settingsAutoCloseTask?.cancel()
        guard showOverlay else { return }
        settingsAutoCloseTask = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if showOverlay {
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

    private func t(_ en: String, _ fr: String) -> String {
        client.isFrench ? fr : en
    }

    private var localizedWebServerStatusText: String {
        if client.isWebServerReady {
            return t("Web server active (port 8090)", "Serveur Web actif (port 8090)")
        }
        if let detail = client.webServerErrorDetail, !detail.isEmpty {
            return t("Web server issue: \(detail)", "Serveur Web : \(detail)")
        }
        return t("Starting web server...", "Démarrage du serveur Web...")
    }

    private func formattedClock(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: client.isFrench ? "fr_FR" : "en_US")
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: date)
    }

    private var emptyOrErrorView: some View {
        HStack(alignment: .center, spacing: 44) {
            VStack(spacing: 22) {
                if client.isLoading {
                    ProgressView(t("Loading from Google Drive...", "Chargement depuis Google Drive..."))
                        .font(.title3)
                } else {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 64))
                        .foregroundColor(.blue)
                    Text("Apple TV Souvenirs")
                        .font(.title2.bold())
                    Text(client.errorMessage ?? t(
                        "No media found in folder \"\(client.driveStatus.folderName)\".",
                        "Aucun média trouvé dans le dossier « \(client.driveStatus.folderName) »."
                    ))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 620)
                    HStack(spacing: 20) {
                        Button(t("Retry", "Réessayer")) {
                            client.reconnect()
                        }
                        Button(t("Google Drive Connection", "Connexion Google Drive")) {
                            showConnectionPage = true
                        }
                    }
                }
            }

            if !client.isLoading, let qr = settingsQRImage ?? QRCodeRenderer.makeImage(from: client.localWebURL) {
                VStack(spacing: 12) {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 210, height: 210)
                        .padding(14)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    Text(t("Add photos / videos", "Ajouter des photos / vidéos"))
                        .font(.headline)
                    Text(client.localWebURL)
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(40)
    }

    private var driveConnectionView: some View {
        ScrollView {
            HStack(alignment: .center, spacing: 44) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 14) {
                        Image(systemName: "icloud.fill")
                            .font(.system(size: 42))
                            .foregroundColor(.blue)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(t("Google Drive Connection", "Connexion Google Drive"))
                                .font(.title2.bold())
                            Text(t(
                                "100% standalone on Apple TV — no Raspberry Pi needed",
                                "100 % autonome sur Apple TV — sans Raspberry Pi"
                            ))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }

                    if client.driveStatus.connected {
                        Label(
                            t(
                                "Connected to folder \"\(client.driveStatus.folderName)\"",
                                "Connecté au dossier « \(client.driveStatus.folderName) »"
                            ),
                            systemImage: "checkmark.circle.fill"
                        )
                        .font(.headline)
                        .foregroundColor(.green)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(t(
                                "1. Scan the QR code with your phone (same Wi-Fi) or open the address on the right.",
                                "1. Scannez le code QR avec votre téléphone (même Wi-Fi) ou ouvrez l'adresse ci-contre."
                            ))
                            Text(t(
                                "2. Follow the quick guide to paste your Google Drive Client ID & Secret.",
                                "2. Suivez le guide rapide pour coller votre Client ID & Secret Google Drive."
                            ))
                            Text(t(
                                "3. Apple TV will automatically sync your photos and videos!",
                                "3. L'Apple TV synchronisera automatiquement vos photos et vidéos !"
                            ))
                        }
                        .font(.callout)
                        .foregroundColor(.secondary)
                    }

                    if let err = manualAuthError ?? client.errorMessage {
                        Text(err)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }

                    HStack(spacing: 16) {
                        if client.driveStatus.connected {
                            Button(t("Back to slideshow", "Retour au diaporama")) {
                                confirmResetMaster = false
                                showConnectionPage = false
                            }
                            Button(t("↻ Refresh Drive", "↻ Actualiser Drive")) {
                                confirmResetMaster = false
                                client.reconnect()
                                showConnectionPage = false
                            }
                            Button(t("Disconnect Google Drive", "Déconnecter Google Drive")) {
                                Task {
                                    confirmResetMaster = false
                                    await client.disconnectDrive()
                                    showConnectionPage = false
                                }
                            }
                        } else {
                            Button(t("↻ Check connection", "↻ Vérifier la connexion")) {
                                client.reconnect()
                            }
                            Button(showManualForm
                                   ? t("Hide TV form", "Masquer la saisie TV")
                                   : t("Enter on Apple TV", "Saisir sur l'Apple TV")) {
                                if showManualForm {
                                    manualClientId = ""
                                    manualClientSecret = ""
                                    manualAuthCode = ""
                                    manualAuthURL = ""
                                    manualAuthError = nil
                                }
                                showManualForm.toggle()
                            }
                        }
                        Button(client.isFrench ? "🌐 Langue : Français" : "🌐 Language: English") {
                            client.toggleLanguage()
                        }
                    }

                    if client.isMasterConfigured {
                        HStack(spacing: 14) {
                            Label(
                                t("Web access protected by Master password", "Accès Web protégé par mot de passe Maître"),
                                systemImage: "lock.shield.fill"
                            )
                                .font(.footnote)
                                .foregroundColor(.green)
                            if confirmResetMaster {
                                Button(t("Confirm reset", "Confirmer la réinitialisation")) {
                                    client.resetMasterAccess()
                                    confirmResetMaster = false
                                }
                                Button(t("Cancel", "Annuler")) {
                                    confirmResetMaster = false
                                }
                            } else {
                                Button(t("🔑 Reset Master Access", "🔑 Réinitialiser l'accès Maître")) {
                                    confirmResetMaster = true
                                }
                            }
                        }
                    }

                    if showManualForm && !client.driveStatus.connected {
                        VStack(alignment: .leading, spacing: 12) {
                            TextField(t("Google Client ID", "Client ID Google"), text: $manualClientId)
                                .frame(width: 680)
                            SecureField(t("Google Client Secret", "Client Secret Google"), text: $manualClientSecret)
                                .frame(width: 680)
                            TextField(t("Google Drive folder name or URL", "Nom ou URL du dossier Google Drive"), text: $manualFolderName)
                                .frame(width: 680)
                            HStack(spacing: 14) {
                                Button(isManualBusy
                                       ? t("Generating...", "Génération...")
                                       : t("1. Generate Google link", "1. Générer le lien Google")) {
                                    Task {
                                        isManualBusy = true
                                        manualAuthError = nil
                                        defer { isManualBusy = false }
                                        do {
                                            manualAuthURL = try await client.startManualDriveAuth(
                                                clientId: manualClientId,
                                                clientSecret: manualClientSecret,
                                                folderName: manualFolderName
                                            )
                                        } catch {
                                            manualAuthError = error.localizedDescription
                                        }
                                    }
                                }
                                .disabled(isManualBusy)
                            }
                            if !manualAuthURL.isEmpty {
                                Text(t(
                                    "Open this link on phone/PC or use the QR web page instead:",
                                    "Ouvrez ce lien sur téléphone/PC ou utilisez plutôt la page Web QR :"
                                ))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text(manualAuthURL)
                                    .font(.caption2.monospaced())
                                    .foregroundColor(.blue)
                                    .lineLimit(3)
                                    .frame(maxWidth: 680, alignment: .leading)
                                TextField(t(
                                    "2. Paste the localhost URL or Google code",
                                    "2. Collez l'URL localhost ou le code Google"
                                ), text: $manualAuthCode)
                                    .frame(width: 680)
                                Button(isManualBusy
                                       ? t("Validating...", "Validation...")
                                       : t("Validate Google code", "Valider le code Google")) {
                                    Task {
                                        isManualBusy = true
                                        manualAuthError = nil
                                        defer { isManualBusy = false }
                                        do {
                                            try await client.completeManualDriveAuth(codeOrURL: manualAuthCode)
                                            manualClientId = ""
                                            manualClientSecret = ""
                                            manualAuthCode = ""
                                            manualAuthURL = ""
                                            showConnectionPage = false
                                        } catch {
                                            manualAuthError = error.localizedDescription
                                        }
                                    }
                                }
                                .disabled(isManualBusy || manualAuthCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding(.top, 8)
                    }
                }
                .frame(maxWidth: 740, alignment: .leading)

                VStack(spacing: 14) {
                    if let qr = settingsQRImage ?? QRCodeRenderer.makeImage(from: client.localWebURL) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 250, height: 250)
                            .padding(16)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 18))
                    }
                    Text(t("Scan with your phone", "Scanner avec votre téléphone"))
                        .font(.headline)
                    Text(t("Connect Drive & upload media", "Connectez Drive & envoyez vos médias"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(client.localWebURL)
                        .font(.callout.monospaced())
                        .foregroundColor(.blue)
                        .multilineTextAlignment(.center)

                    Label(
                        localizedWebServerStatusText,
                        systemImage: client.isWebServerReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.caption2)
                    .foregroundColor(client.isWebServerReady ? .green : .orange)
                    .multilineTextAlignment(.center)

                    if !client.isMasterConfigured, let setupCode = client.masterSetupCode {
                        VStack(spacing: 6) {
                            Text(t(
                                "Master activation code (one-time)",
                                "Code d'activation Maître (usage unique)"
                            ))
                                .font(.caption.bold())
                                .foregroundColor(.yellow)
                            Text(formattedSetupCode(setupCode))
                                .font(.system(size: 30, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(Color.blue.opacity(0.28), in: RoundedRectangle(cornerRadius: 12))
                            Text(t(
                                "Enter this code on your phone to set your Master password.",
                                "Saisissez ce code sur votre téléphone pour définir votre mot de passe Maître."
                            ))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 270)
                        }
                        .padding(.top, 6)
                    }
                }
            }
            .padding(44)
            .background(Color(red: 0.09, green: 0.12, blue: 0.18), in: RoundedRectangle(cornerRadius: 28))
            .overlay(
                RoundedRectangle(cornerRadius: 28)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
            .padding(40)
        }
        .onDisappear {
            confirmResetMaster = false
            manualClientId = ""
            manualClientSecret = ""
            manualAuthCode = ""
            manualAuthURL = ""
            manualAuthError = nil
        }
        .onExitCommand {
            if client.driveStatus.connected {
                confirmResetMaster = false
                showConnectionPage = false
            }
        }
    }

    private func formattedSetupCode(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }

    private var settingsOverlay: some View {
        ZStack {
            Color.black.opacity(0.76)
                .ignoresSafeArea()

            HStack(alignment: .center, spacing: 36) {
                VStack(spacing: 20) {
                    VStack(spacing: 4) {
                        Text(t("Apple TV Souvenirs — Settings", "Apple TV Souvenirs — Réglages"))
                            .font(.title2.bold())
                        Text("☁️ Google Drive : \(client.driveStatus.folderName)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    HStack(spacing: 14) {
                        Button(client.effectiveLayoutMode == "single"
                               ? t("Mode: Solo", "Mode : Solo")
                               : t("Mode: Mosaic", "Mode : Mosaïque")) {
                            client.toggleLayoutMode()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .layout)

                        Button(client.effectiveMuted
                               ? t("Sound: Muted", "Son : Muet")
                               : t("Sound: On", "Son : Activé")) {
                            client.toggleMute()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .mute)

                        Button(client.isPaused
                               ? t("Resume", "Reprendre")
                               : t("Pause", "Pause")) {
                            client.togglePause()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .pause)

                        Button(t(
                            "Duration: \(client.effectivePhotoDurationSec)s",
                            "Durée : \(client.effectivePhotoDurationSec)s"
                        )) {
                            client.cyclePhotoDuration()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .duration)
                    }

                    HStack(spacing: 14) {
                        Button(client.settings.shuffle
                               ? t("Shuffle: On", "Aléatoire : Oui")
                               : t("Shuffle: Off", "Aléatoire : Non")) {
                            client.toggleShuffle()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .shuffle)

                        Button(client.settings.show_clock
                               ? t("Clock: On", "Horloge : Oui")
                               : t("Clock: Off", "Horloge : Non")) {
                            client.toggleShowClock()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .clock)

                        Button(t("↻ Refresh Drive", "↻ Actualiser Drive")) {
                            client.refreshLibraryNow()
                            showOverlay = false
                        }
                        .focused($focusedSetting, equals: .refreshDrive)

                        Button(t("Next ⏭", "Suivant ⏭")) {
                            showOverlay = false
                            client.showStep(1)
                        }
                        .focused($focusedSetting, equals: .next)
                    }

                    HStack(spacing: 16) {
                        Button(client.isFrench ? "🌐 Langue : Français" : "🌐 Language: English") {
                            client.toggleLanguage()
                            resetSettingsAutoCloseTimer()
                        }
                        .focused($focusedSetting, equals: .language)

                        Button(t("☁️ Google Drive Connection", "☁️ Connexion Google Drive")) {
                            showOverlay = false
                            showConnectionPage = true
                        }
                        .focused($focusedSetting, equals: .driveConnection)

                        Button(t("Close", "Fermer")) {
                            showOverlay = false
                        }
                        .focused($focusedSetting, equals: .close)
                    }

                    Text(t(
                        "Center click = Settings • Left/Right = Previous/Next • Play/Pause = Pause • Menu = Exit",
                        "Clic central = Réglages • Gauche/Droite = Précédent/Suivant • Play/Pause = Pause • Menu/Retour = Quitter"
                    ))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 12) {
                    if let qr = settingsQRImage ?? QRCodeRenderer.makeImage(from: client.localWebURL) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 210, height: 210)
                            .padding(14)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                    }
                    Text(t("Add media / Settings", "Ajouter des médias / Réglages"))
                        .font(.headline)
                    Text(t("Scan on the same Wi-Fi", "Scannez sur le même Wi-Fi"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(client.localWebURL)
                        .font(.caption2.monospaced())
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 250)
                    if !client.isMasterConfigured, let setupCode = client.masterSetupCode {
                        Text(t(
                            "Master code: \(formattedSetupCode(setupCode))",
                            "Code Maître : \(formattedSetupCode(setupCode))"
                        ))
                            .font(.caption.bold().monospaced())
                            .foregroundColor(.yellow)
                    } else {
                        Text(t("🔒 Master access required", "🔒 Accès Maître requis"))
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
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
            settingsQRImage = QRCodeRenderer.makeImage(from: client.localWebURL)
            resetSettingsAutoCloseTimer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                focusedSetting = .close
            }
        }
        .onDisappear {
            cancelSettingsAutoCloseTimer()
        }
        .onChange(of: focusedSetting) { _ in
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
        let loopbackURL = client.loopbackMediaURL(for: item)
        if item.isVideo, let videoURL = loopbackURL {
            VideoTileBoxView(
                item: item,
                videoURL: videoURL,
                thumbURL: nil,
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
                url: nil,
                fallbackThumbURL: nil,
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
