import Foundation
import SwiftUI

@MainActor
final class ServerClient: ObservableObject {
    private static let settingsDefaultsKey = "souvenirs_slideshow_settings_v1"

    @Published var items: [MediaItem] = []
    @Published var settings: SlideshowSettings
    @Published var driveStatus = DriveStatusSnapshot()
    @Published var localWebURL: String = "http://127.0.0.1:8090"
    @Published var deckA: SlideDescriptor?
    @Published var deckB: SlideDescriptor?
    @Published var activeDeckIsA: Bool = true
    @Published var topDeckOpacity: Double = 1.0
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var isPaused = false
    @Published private(set) var directDriveToken: String?
    @Published var isMasterConfigured: Bool = false
    @Published var masterSetupCode: String? = nil
    @Published var isWebServerReady: Bool = false
    @Published var webServerErrorDetail: String? = nil

    var shareWebURL: String {
        localWebURL
    }

    var activeDirectDriveToken: String? {
        driveStatus.connected ? directDriveToken : nil
    }

    init() {
        if let raw = UserDefaults.standard.data(forKey: Self.settingsDefaultsKey),
           let decoded = try? JSONDecoder().decode(SlideshowSettings.self, from: raw) {
            self.settings = decoded
        } else {
            self.settings = SlideshowSettings()
        }
    }

    private func persistSettings() {
        if let raw = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(raw, forKey: Self.settingsDefaultsKey)
        }
    }

    var activeSlide: SlideDescriptor? {
        activeDeckIsA ? deckA : deckB
    }

    private func setActiveSlide(_ slide: SlideDescriptor) {
        if activeDeckIsA {
            deckA = slide
        } else {
            deckB = slide
        }
    }

    private var orientationCache: [String: MediaOrientation] = [:]
    private var remainingQueue: [MediaItem] = []
    private var photoOrder: [Int] = []
    private var photoQueueCursor: Int = 0
    private var slideHistory: [SlideDescriptor] = []
    private var historyIdx: Int = -1
    private var slideCounter: Int = 0

    private var preloadedNextSlide: SlideDescriptor?
    private var lastLayout: TileLayoutKind?
    private var lastLeadId: String?
    private var lastSlideHadVideo: Bool = false

    private var syncTimer: Timer?
    private var photoTickTimer: Timer?
    private var safetyTimer: Timer?
    private var transitionTask: Task<Void, Never>?
    private var fadeCleanupTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var photoRotateTask: Task<Void, Never>?
    private var backgroundVideoWarmTask: Task<Void, Never>?
    private var minElapsed = false
    private var videoEnded = true
    private var slideArmedAt = Date()

    var effectiveLayoutMode: String {
        settings.layout_mode
    }

    var effectiveMuted: Bool {
        settings.mute_videos
    }

    var effectivePhotoDurationSec: Int {
        max(2, settings.photo_duration_sec)
    }

    var isFrench: Bool {
        settings.isFrench
    }

    func loopbackMediaURL(for item: MediaItem) -> URL? {
        LocalWebServer.shared.loopbackMediaURL(for: item)
    }

    func refreshSecurityState() {
        isMasterConfigured = LocalWebServer.shared.isMasterConfigured
        masterSetupCode = LocalWebServer.shared.masterSetupCode
    }

    func resetMasterAccess() {
        _ = LocalWebServer.shared.resetMasterAccess()
        refreshSecurityState()
    }

    func updateOrientation(for itemId: String, size: CGSize) {
        let detected = MediaOrientation.classify(width: size.width, height: size.height)
        if detected != .unknown {
            orientationCache[itemId] = detected
        }
    }

    func orientation(for item: MediaItem) -> MediaOrientation {
        if let cached = orientationCache[item.id], cached != .unknown {
            return cached
        }
        return item.resolvedOrientation
    }

    func start() {
        stopSlideshowWork()
        let webServer = LocalWebServer.shared
        webServer.settingsProvider = { [weak self] in
            self?.settings ?? SlideshowSettings()
        }
        webServer.onSettingsUpdated = { [weak self] updated in
            self?.applyWebSettings(updated)
        }
        webServer.onLibraryChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.syncFromDrive(forceInitialAdvance: false, forceRefresh: true)
            }
        }
        webServer.onDriveConnectionChanged = { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.driveStatus = snap
                await self.syncFromDrive(forceInitialAdvance: true, forceRefresh: true)
            }
        }
        webServer.onSecurityStateChanged = { [weak self] in
            self?.refreshSecurityState()
        }
        webServer.onServerStateChanged = { [weak self] isReady, errorDetail in
            self?.isWebServerReady = isReady
            self?.webServerErrorDetail = errorDetail
        }
        webServer.start()
        localWebURL = webServer.lanURL
        refreshSecurityState()

        Task {
            await syncFromDrive(forceInitialAdvance: true)
        }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.localWebURL = LocalWebServer.shared.lanURL
                await self?.syncFromDrive(forceInitialAdvance: false)
            }
        }
    }

    func stop() {
        LocalWebServer.shared.stop()
        stopSlideshowWork()
    }

    private func stopSlideshowWork() {
        syncTimer?.invalidate()
        syncTimer = nil
        transitionTask?.cancel()
        transitionTask = nil
        fadeCleanupTask?.cancel()
        fadeCleanupTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        photoRotateTask?.cancel()
        photoRotateTask = nil
        backgroundVideoWarmTask?.cancel()
        backgroundVideoWarmTask = nil
        clearSlideTimers()
    }

    func reconnect() {
        transitionTask?.cancel()
        fadeCleanupTask?.cancel()
        preloadTask?.cancel()
        photoRotateTask?.cancel()
        backgroundVideoWarmTask?.cancel()
        backgroundVideoWarmTask = nil
        slideHistory.removeAll()
        historyIdx = -1
        preloadedNextSlide = nil
        deckA = nil
        deckB = nil
        activeDeckIsA = true
        topDeckOpacity = 1.0
        clearSlideTimers()
        localWebURL = LocalWebServer.shared.lanURL
        Task {
            await syncFromDrive(forceInitialAdvance: true, forceRefresh: true)
        }
    }

    func refreshLibraryNow() {
        Task {
            await syncFromDrive(forceInitialAdvance: false, forceRefresh: true)
        }
    }

    func togglePause() {
        isPaused.toggle()
        if isPaused {
            photoRotateTask?.cancel()
            clearSlideTimers()
        } else if let current = activeSlide {
            armTimers(for: current)
        }
    }

    func toggleLayoutMode() {
        settings.layout_mode = effectiveLayoutMode == "single" ? "mosaic" : "single"
        persistSettings()
        preloadedNextSlide = nil
        preloadTask?.cancel()
        slideHistory = Array(slideHistory.prefix(max(0, historyIdx + 1)))
        showStep(1)
    }

    func toggleMute() {
        settings.mute_videos.toggle()
        persistSettings()
    }

    func cyclePhotoDuration() {
        let presets = [5, 8, 12, 15, 20, 30]
        let current = effectivePhotoDurationSec
        let next = presets.first(where: { $0 > current }) ?? presets[0]
        settings.photo_duration_sec = next
        persistSettings()
        if !isPaused, let slide = activeSlide {
            schedulePhotoTickTimer(for: slide)
        }
    }

    func toggleShuffle() {
        settings.shuffle.toggle()
        persistSettings()
        buildOrder()
    }

    func toggleShowClock() {
        settings.show_clock.toggle()
        persistSettings()
    }

    func toggleLanguage() {
        settings.language = isFrench ? "en" : "fr"
        persistSettings()
    }

    func disconnectDrive() async {
        await GoogleDriveClient.shared.disconnect()
        driveStatus = await GoogleDriveClient.shared.statusSnapshot()
        directDriveToken = nil
        items = []
        slideHistory.removeAll()
        historyIdx = -1
        preloadedNextSlide = nil
        deckA = nil
        deckB = nil
        clearSlideTimers()
    }

    func startManualDriveAuth(clientId: String, clientSecret: String, folderName: String) async throws -> String {
        let redirectURI = "http://localhost:\(LocalWebServer.shared.port)/api/gdrive/callback"
        let res = try await GoogleDriveClient.shared.startAuth(
            clientId: clientId,
            clientSecret: clientSecret,
            folderName: folderName,
            redirectURI: redirectURI
        )
        return res.authURL
    }

    func completeManualDriveAuth(codeOrURL: String) async throws {
        let redirectURI = "http://localhost:\(LocalWebServer.shared.port)/api/gdrive/callback"
        let snap = try await GoogleDriveClient.shared.exchangeAuthCode(codeOrURL, fallbackRedirectURI: redirectURI)
        driveStatus = snap
        await syncFromDrive(forceInitialAdvance: true, forceRefresh: true)
    }

    private func applyWebSettings(_ updated: SlideshowSettings) {
        let prevDur = settings.photo_duration_sec
        let prevLayout = settings.layout_mode
        let prevShuffle = settings.shuffle
        settings = updated
        persistSettings()

        if prevShuffle != updated.shuffle {
            buildOrder()
        }
        if prevLayout != updated.layout_mode && activeSlide != nil {
            preloadedNextSlide = nil
            preloadTask?.cancel()
            slideHistory = Array(slideHistory.prefix(max(0, historyIdx + 1)))
            showStep(1)
        } else if prevDur != updated.photo_duration_sec, !isPaused, let current = activeSlide {
            schedulePhotoTickTimer(for: current)
        }
    }

    func syncFromDrive(forceInitialAdvance: Bool, forceRefresh: Bool = false) async {
        if items.isEmpty { isLoading = true }
        defer { isLoading = false }

        localWebURL = LocalWebServer.shared.lanURL
        let snap = await GoogleDriveClient.shared.statusSnapshot()
        driveStatus = snap

        guard snap.connected else {
            directDriveToken = nil
            errorMessage = nil
            if !items.isEmpty || activeSlide != nil {
                items = []
                slideHistory.removeAll()
                historyIdx = -1
                preloadedNextSlide = nil
                deckA = nil
                deckB = nil
                clearSlideTimers()
            }
            return
        }

        do {
            directDriveToken = try await GoogleDriveClient.shared.getValidAccessToken()
            let newItems = try await GoogleDriveClient.shared.listItems(forceRefresh: forceRefresh)
            errorMessage = nil

            for item in newItems {
                let o = item.resolvedOrientation
                if o != .unknown && orientationCache[item.id] == nil {
                    orientationCache[item.id] = o
                }
            }

            let changed = newItems.count != items.count || zip(newItems, items).contains {
                $0.id != $1.id || $0.size != $1.size || $0.mtime != $1.mtime || $0.name != $1.name
            }
            if changed {
                let previousIds = Set(items.map { $0.id })
                let validIds = Set(newItems.map { $0.id })
                let newlyAdded = previousIds.isEmpty ? [] : newItems.filter { !previousIds.contains($0.id) }
                let current = activeSlide

                Task.detached(priority: .utility) {
                    await VideoDiskCache.shared.prune(keepingIds: validIds)
                    ImageMemoryCache.shared.prune(keepingIds: validIds)
                }

                items = newItems
                buildOrder()
                if !newlyAdded.isEmpty {
                    let newIdSet = Set(newlyAdded.map { $0.id })
                    remainingQueue.removeAll { newIdSet.contains($0.id) }
                    remainingQueue.insert(contentsOf: newlyAdded, at: 0)
                }
                preloadedNextSlide = nil
                preloadTask?.cancel()

                if newItems.isEmpty {
                    slideHistory.removeAll()
                    historyIdx = -1
                    deckA = nil
                    deckB = nil
                    clearSlideTimers()
                } else if forceInitialAdvance || current == nil || (current?.tiles.contains(where: { !validIds.contains($0.id) }) == true) {
                    slideHistory.removeAll()
                    historyIdx = -1
                    showStep(1)
                } else if let current {
                    slideHistory = [current]
                    historyIdx = 0
                    if !newlyAdded.isEmpty {
                        let nextSlide = composeNextSlide()
                        preloadedNextSlide = nextSlide
                        preloadTask = Task { [weak self] in
                            guard let self else { return }
                            await self.preloadSlideAssets(nextSlide)
                        }
                    }
                }
            } else if forceInitialAdvance && activeSlide == nil && !items.isEmpty {
                showStep(1)
            }
            if !items.isEmpty && (changed || backgroundVideoWarmTask == nil) {
                startBackgroundVideoWarmup()
            }
        } catch {
            errorMessage = isFrench
                ? "Erreur Google Drive : \(error.localizedDescription)"
                : "Google Drive error: \(error.localizedDescription)"
        }
    }

    func showStep(_ step: Int) {
        guard !items.isEmpty else {
            deckA = nil
            deckB = nil
            return
        }
        if step < 0 {
            if historyIdx > 0 {
                historyIdx -= 1
                scheduleSlideActivation(slideHistory[historyIdx], animated: activeSlide != nil)
            }
            return
        }
        if historyIdx + 1 < slideHistory.count {
            historyIdx += 1
            scheduleSlideActivation(slideHistory[historyIdx], animated: activeSlide != nil)
            return
        }

        let nextSlide: SlideDescriptor
        if let buffered = preloadedNextSlide {
            nextSlide = buffered
            preloadedNextSlide = nil
        } else {
            nextSlide = composeNextSlide()
        }
        slideHistory.append(nextSlide)
        if slideHistory.count > 30 {
            slideHistory.removeFirst()
        }
        historyIdx = slideHistory.count - 1
        scheduleSlideActivation(nextSlide, animated: activeSlide != nil)
    }

    func notifyVideoEnded(slideId: UUID) {
        guard activeSlide?.id == slideId else { return }
        videoEnded = true
        if !isPaused && minElapsed {
            showStep(1)
        }
    }

    /// Called when video playback fails completely (both primary source and fallback).
    func notifyVideoFailed(slideId: UUID) {
        guard activeSlide?.id == slideId else { return }
        videoEnded = true
        if !isPaused && (minElapsed || (activeSlide?.tiles.count ?? 0) <= 1) {
            showStep(1)
        }
    }

    /// Called periodically while a video is actively making playback progress so long videos
    /// are never cut off mid-playback while stalled videos still advance.
    func notifyVideoHeartbeat(slideId: UUID) {
        guard activeSlide?.id == slideId, !isPaused, !videoEnded else { return }
        scheduleVideoWatchdog(for: slideId, timeout: 25)
    }

    /// Called by the video tile shortly before the video ends (and again at its very end).
    /// Returns `true` when the next slide transition has been started (the video must NOT loop),
    /// or `false` when the minimum slide duration is not reached yet (the video must loop).
    func videoReachedTransitionPoint(slideId: UUID) -> Bool {
        guard activeSlide?.id == slideId else { return true }
        if isPaused { return false }
        let remaining = slideArmedAt.addingTimeInterval(Double(effectivePhotoDurationSec)).timeIntervalSinceNow
        guard remaining <= SlideTiming.videoLeadSec else { return false }
        minElapsed = true
        videoEnded = true
        showStep(1)
        return true
    }

    private func scheduleSlideActivation(_ slide: SlideDescriptor, animated: Bool) {
        transitionTask?.cancel()
        photoRotateTask?.cancel()
        transitionTask = Task { [weak self] in
            guard let self else { return }
            await self.activateSlide(slide, animated: animated)
        }
    }

    private func activateSlide(_ slide: SlideDescriptor, animated: Bool) async {
        fadeCleanupTask?.cancel()
        fadeCleanupTask = nil
        clearSlideTimers()

        if animated {
            await preloadSlideWithShortBudget(slide, maxMilliseconds: 350)
        }
        guard !Task.isCancelled else { return }

        if animated && activeSlide != nil {
            if activeDeckIsA {
                deckB = slide
            } else {
                deckA = slide
            }
            topDeckOpacity = 0.0
            activeDeckIsA.toggle()

            try? await Task.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled else { return }

            withAnimation(.easeInOut(duration: SlideTiming.fadeSec)) {
                self.topDeckOpacity = 1.0
            }

            fadeCleanupTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((SlideTiming.fadeSec + 0.1) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if self.activeDeckIsA {
                    self.deckB = nil
                } else {
                    self.deckA = nil
                }
            }
        } else {
            deckA = slide
            deckB = nil
            activeDeckIsA = true
            topDeckOpacity = 1.0
        }

        if !isPaused {
            armTimers(for: slide)
        }

        if historyIdx == slideHistory.count - 1 {
            let nextSlide = composeNextSlide()
            preloadedNextSlide = nextSlide
            preloadTask?.cancel()
            preloadTask = Task { [weak self] in
                guard let self else { return }
                await self.preloadSlideAssets(nextSlide)
            }
        }
    }

    private func preloadSlideWithShortBudget(_ slide: SlideDescriptor, maxMilliseconds: UInt64) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                await self?.preloadSlideAssets(slide)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: maxMilliseconds * 1_000_000)
            }
            await group.next()
            group.cancelAll()
        }
    }

    private func preloadSlideAssets(_ slide: SlideDescriptor) async {
        let token = activeDirectDriveToken
        await withTaskGroup(of: (String, CGSize?).self) { group in
            for item in slide.tiles {
                if item.isVideo {
                    group.addTask {
                        _ = await ImageMemoryCache.shared.prefetch(
                            url: nil,
                            cacheKey: "thumb:\(item.id)",
                            driveThumbnailItemId: item.id,
                            driveThumbnailSize: 480
                        )
                        return (item.id, nil)
                    }
                    let isPlayingNow = activeSlide?.tiles.contains(where: { $0.id == item.id }) == true
                    if !isPlayingNow,
                       item.size > 0,
                       item.size <= min(150 * 1024 * 1024, VideoDiskCache.maxCachedFileBytes),
                       VideoDiskCache.shared.cachedFileURL(itemId: item.id, fileName: item.name, expectedSize: item.size) == nil {
                        Task.detached(priority: .utility) {
                            _ = await VideoDiskCache.shared.prefetch(
                                item: item,
                                remoteURL: nil,
                                directDriveToken: token,
                                allowServerFallback: false
                            )
                        }
                    }
                } else {
                    group.addTask {
                        let img = await ImageMemoryCache.shared.prefetch(
                            url: nil,
                            cacheKey: item.id,
                            directDriveFileId: token != nil ? item.id : nil,
                            directDriveToken: token,
                            driveThumbnailItemId: item.id,
                            driveThumbnailSize: 2048
                        )
                        return (item.id, img?.size)
                    }
                }
            }
            for await (itemId, size) in group {
                if let size {
                    updateOrientation(for: itemId, size: size)
                }
            }
        }
    }

    private func startBackgroundVideoWarmup() {
        backgroundVideoWarmTask?.cancel()
        let videos = Array(
            items
                .filter { $0.isVideo && $0.size > 0 && $0.size <= VideoDiskCache.maxCachedFileBytes }
                .prefix(20)
        )
        guard !videos.isEmpty else {
            backgroundVideoWarmTask = nil
            return
        }

        backgroundVideoWarmTask = Task(priority: .utility) { [weak self] in
            for video in videos {
                guard let self, !Task.isCancelled else { return }
                if VideoDiskCache.shared.cachedFileURL(
                    itemId: video.id,
                    fileName: video.name,
                    expectedSize: video.size
                ) != nil {
                    continue
                }
                while self.activeSlide?.tiles.contains(where: { $0.id == video.id }) == true {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                }
                let token = self.activeDirectDriveToken
                _ = await VideoDiskCache.shared.prefetch(
                    item: video,
                    remoteURL: nil,
                    directDriveToken: token,
                    allowServerFallback: false
                )
            }
        }
    }

    private func clearSlideTimers() {
        photoTickTimer?.invalidate()
        photoTickTimer = nil
        safetyTimer?.invalidate()
        safetyTimer = nil
    }

    private func scheduleVideoWatchdog(for slideId: UUID, timeout: TimeInterval) {
        safetyTimer?.invalidate()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeSlide?.id == slideId else { return }
                self.minElapsed = true
                self.videoEnded = true
                if !self.isPaused {
                    self.showStep(1)
                }
            }
        }
    }

    private func armTimers(for slide: SlideDescriptor) {
        clearSlideTimers()
        minElapsed = false
        videoEnded = !slide.hasVideo
        slideArmedAt = Date()
        schedulePhotoTickTimer(for: slide)

        if slide.hasVideo {
            scheduleVideoWatchdog(for: slide.id, timeout: 35)
        }
    }

    private func schedulePhotoTickTimer(for slide: SlideDescriptor) {
        photoTickTimer?.invalidate()
        let dur = Double(effectivePhotoDurationSec)
        let targetId = slide.id
        photoTickTimer = Timer.scheduledTimer(withTimeInterval: dur, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handlePhotoTick(expectedSlideId: targetId)
            }
        }
    }

    private func handlePhotoTick(expectedSlideId: UUID) async {
        guard !isPaused, let curr = activeSlide, curr.id == expectedSlideId else { return }
        minElapsed = true

        if !curr.hasVideo || videoEnded {
            showStep(1)
            return
        }

        // Video is still playing: rotate surrounding photo slots smoothly without interrupting the video
        photoRotateTask?.cancel()
        photoRotateTask = Task { [weak self] in
            await self?.rotatePhotosInActiveSlide(expectedSlideId: expectedSlideId)
        }
    }

    private func rotatePhotosInActiveSlide(expectedSlideId: UUID) async {
        guard let curr = activeSlide, curr.id == expectedSlideId, !videoEnded, !isPaused else { return }
        let photoIndices = curr.tiles.indices.filter { !curr.tiles[$0].isVideo }
        guard !photoIndices.isEmpty else { return }

        let allPhotos = items.filter { !$0.isVideo }
        guard allPhotos.count > 1 else { return }

        var onScreenIds = Set(curr.tiles.map { $0.id })
        var avoidIds = onScreenIds
        var replacements: [(Int, MediaItem)] = []

        for slotIdx in photoIndices {
            let currentItem = curr.tiles[slotIdx]
            let desiredOrient = orientation(for: currentItem)
            onScreenIds.remove(currentItem.id)
            if let nextPhoto = nextReplacementPhoto(
                prefer: desiredOrient,
                strictlyExcluding: onScreenIds,
                preferExcluding: avoidIds,
                totalPhotos: allPhotos.count,
                photoSlotCount: photoIndices.count
            ) {
                onScreenIds.insert(nextPhoto.id)
                avoidIds.insert(nextPhoto.id)
                replacements.append((slotIdx, nextPhoto))
            } else {
                onScreenIds.insert(currentItem.id)
            }
        }
        guard !replacements.isEmpty else { return }

        let token = activeDirectDriveToken
        await withTaskGroup(of: (String, CGSize?).self) { group in
            for (_, replacement) in replacements {
                group.addTask {
                    let img = await ImageMemoryCache.shared.prefetch(
                        url: nil,
                        cacheKey: replacement.id,
                        directDriveFileId: token != nil ? replacement.id : nil,
                        directDriveToken: token,
                        driveThumbnailItemId: replacement.id,
                        driveThumbnailSize: 2048
                    )
                    return (replacement.id, img?.size)
                }
            }
            for await (itemId, size) in group {
                if let size {
                    updateOrientation(for: itemId, size: size)
                }
            }
        }

        guard !Task.isCancelled,
              var updated = activeSlide,
              updated.id == expectedSlideId,
              !videoEnded,
              !isPaused else {
            return
        }

        for (slotIdx, replacement) in replacements {
            if slotIdx < updated.tiles.count && !updated.tiles[slotIdx].isVideo {
                updated.tiles[slotIdx] = replacement
            }
        }
        setActiveSlide(updated)
    }

    private func nextReplacementPhoto(
        prefer desired: MediaOrientation,
        strictlyExcluding onScreenIds: Set<String>,
        preferExcluding avoidIds: Set<String>,
        totalPhotos: Int,
        photoSlotCount: Int
    ) -> MediaItem? {
        if photoOrder.isEmpty { buildPhotoOrder() }
        var freshFallback: MediaItem?
        var anyNonDuplicate: MediaItem?
        let maxScan = max(1, photoOrder.count * 2)
        for _ in 0..<maxScan {
            if photoQueueCursor >= photoOrder.count { buildPhotoOrder() }
            guard !photoOrder.isEmpty else { return nil }
            let idx = photoOrder[photoQueueCursor]
            photoQueueCursor += 1
            guard idx < items.count else { continue }
            let candidate = items[idx]
            if candidate.isVideo { continue }
            if totalPhotos >= photoSlotCount && onScreenIds.contains(candidate.id) {
                continue
            }
            if !avoidIds.contains(candidate.id) {
                if desired == .unknown || orientation(for: candidate) == desired {
                    return candidate
                }
                if freshFallback == nil {
                    freshFallback = candidate
                }
            } else if anyNonDuplicate == nil {
                anyNonDuplicate = candidate
            }
        }
        return freshFallback ?? anyNonDuplicate
    }

    private func buildOrder() {
        remainingQueue = settings.shuffle ? items.shuffled() : items
        buildPhotoOrder()
    }

    private func buildPhotoOrder() {
        photoOrder = items.indices.filter { !items[$0].isVideo }
        if settings.shuffle {
            photoOrder.shuffle()
        }
        photoQueueCursor = 0
    }

    private func peekCandidates(count: Int) -> [MediaItem] {
        guard !items.isEmpty else { return [] }
        let targetCount = min(items.count, count)
        if remainingQueue.count < targetCount {
            let batch = settings.shuffle ? items.shuffled() : items
            remainingQueue.append(contentsOf: batch)
        }
        var picked: [MediaItem] = []
        var seen = Set<String>()
        for candidate in remainingQueue {
            if !seen.contains(candidate.id) {
                seen.insert(candidate.id)
                picked.append(candidate)
                if picked.count >= targetCount { break }
            }
        }
        return picked
    }

    private func recordComposed(_ slide: SlideDescriptor) -> SlideDescriptor {
        lastLayout = slide.layout
        lastLeadId = slide.tiles.first?.id
        lastSlideHadVideo = slide.hasVideo
        for used in slide.tiles {
            if let idx = remainingQueue.firstIndex(where: { $0.id == used.id }) {
                remainingQueue.remove(at: idx)
            }
        }
        return slide
    }

    private func composeNextSlide() -> SlideDescriptor {
        slideCounter += 1
        if effectiveLayoutMode == "single" || items.count == 1 {
            var pool = peekCandidates(count: min(items.count, 4))
            if items.count >= 2, let first = pool.first, first.id == lastLeadId, pool.count > 1 {
                let alt = pool.remove(at: 1)
                pool.insert(alt, at: 0)
            }
            let single = pool.first.map { [$0] } ?? []
            return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: single, variantSeed: slideCounter))
        }

        let totalPhotos = items.filter { !$0.isVideo }.count
        let totalVideos = items.count - totalPhotos

        var pool = peekCandidates(count: min(items.count, 10))
        if items.count >= 2, let first = pool.first, first.id == lastLeadId, pool.count > 1 {
            let alt = pool.remove(at: 1)
            pool.insert(alt, at: 0)
        }
        guard let lead = pool.first else {
            return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: [], variantSeed: slideCounter))
        }

        let allowVideo: Bool
        if totalPhotos == 0 {
            allowVideo = true
        } else if totalPhotos >= 2 && lastSlideHadVideo {
            allowVideo = false
        } else if totalVideos > 0 {
            let videoNearFront = pool.prefix(min(3, pool.count)).contains(where: { $0.isVideo })
            allowVideo = videoNearFront || (totalPhotos <= 3 && slideCounter % 2 == 0)
        } else {
            allowVideo = false
        }

        if !allowVideo && pool.filter({ !$0.isVideo }).count < min(4, totalPhotos) {
            pool = peekCandidates(count: items.count)
            if items.count >= 2, let first = pool.first, first.id == lastLeadId, pool.count > 1 {
                let alt = pool.remove(at: 1)
                pool.insert(alt, at: 0)
            }
        }

        let effectivePool = allowVideo ? pool : pool.filter { !$0.isVideo }
        let leadOrient = orientation(for: effectivePool.first ?? lead)
        let portraitCount = effectivePool.filter { orientation(for: $0) == .portrait }.count
        let landscapeCount = effectivePool.filter { orientation(for: $0) != .portrait }.count
        var videoUsed = !allowVideo

        func take(where predicate: (MediaItem) -> Bool) -> MediaItem? {
            guard let idx = pool.firstIndex(where: predicate) else { return nil }
            return pool.remove(at: idx)
        }

        func pickTile(prefer: MediaOrientation?) -> MediaItem? {
            let allow: (MediaItem) -> Bool = { !(videoUsed && $0.isVideo) }
            var picked: MediaItem?
            if prefer == .portrait {
                picked = take(where: { allow($0) && self.orientation(for: $0) == .portrait })
            } else if prefer == .landscape {
                picked = take(where: { allow($0) && self.orientation(for: $0) != .portrait })
            }
            if picked == nil {
                picked = take(where: allow)
            }
            if let p = picked, p.isVideo {
                videoUsed = true
            }
            return picked
        }

        if items.count == 2 || effectivePool.count == 2 {
            if lastLayout == .duoPortrait {
                if let solo = pickTile(prefer: nil) {
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: [solo], variantSeed: slideCounter))
                }
            }
            let duo = [pickTile(prefer: nil), pickTile(prefer: nil)].compactMap { $0 }
            if duo.count == 2 {
                return recordComposed(SlideDescriptor(id: UUID(), layout: .duoPortrait, tiles: duo, variantSeed: slideCounter))
            }
            return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: duo, variantSeed: slideCounter))
        }

        if (leadOrient == .landscape && slideCounter % 5 == 0) || (effectivePool.count <= 6 && lastLayout != .heroSingle && slideCounter % 4 == 0) {
            if let solo = pickTile(prefer: nil) {
                return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: [solo], variantSeed: slideCounter))
            }
        }

        if leadOrient == .portrait || portraitCount >= 3 {
            if portraitCount >= 3 && lastLayout != .trioPortrait && (slideCounter % 3 != 0 || landscapeCount < 2) {
                let trio = (0..<3).compactMap { _ in pickTile(prefer: .portrait) }
                if trio.count == 3 {
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .trioPortrait, tiles: trio, variantSeed: slideCounter))
                }
                if trio.count == 2 {
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .duoPortrait, tiles: trio, variantSeed: slideCounter))
                }
                return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: trio, variantSeed: slideCounter))
            }
            if portraitCount >= 1 && landscapeCount >= 2 {
                let p = pickTile(prefer: .portrait)
                let l1 = pickTile(prefer: .landscape)
                let l2 = pickTile(prefer: .landscape)
                if let p, let l1, let l2 {
                    if lastLayout == .bentoLeft || (lastLayout != .bentoRight && slideCounter % 2 != 0) {
                        return recordComposed(SlideDescriptor(id: UUID(), layout: .bentoRight, tiles: [l1, l2, p], variantSeed: slideCounter))
                    }
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .bentoLeft, tiles: [p, l1, l2], variantSeed: slideCounter))
                }
                let avail = [p, l1, l2].compactMap { $0 }
                if avail.count == 2 {
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .duoPortrait, tiles: avail, variantSeed: slideCounter))
                }
                return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: avail, variantSeed: slideCounter))
            }
            if portraitCount >= 2 && lastLayout != .duoPortrait {
                let duo = [pickTile(prefer: .portrait), pickTile(prefer: .portrait)].compactMap { $0 }
                if duo.count == 2 {
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .duoPortrait, tiles: duo, variantSeed: slideCounter))
                }
                return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: duo, variantSeed: slideCounter))
            }
        }

        if effectivePool.count >= 4 && lastLayout != .grid2x2 && slideCounter % 2 == 0 {
            let quad = (0..<4).compactMap { _ in pickTile(prefer: .landscape) }
            if quad.count == 4 {
                return recordComposed(SlideDescriptor(id: UUID(), layout: .grid2x2, tiles: quad, variantSeed: slideCounter))
            }
        }

        if effectivePool.count >= 3 {
            let t1 = pickTile(prefer: .portrait)
            let t2 = pickTile(prefer: .landscape)
            let t3 = pickTile(prefer: .landscape)
            if let t1, let t2, let t3 {
                if lastLayout == .bentoLeft || (lastLayout != .bentoRight && slideCounter % 2 != 0) {
                    return recordComposed(SlideDescriptor(id: UUID(), layout: .bentoRight, tiles: [t2, t3, t1], variantSeed: slideCounter))
                }
                return recordComposed(SlideDescriptor(id: UUID(), layout: .bentoLeft, tiles: [t1, t2, t3], variantSeed: slideCounter))
            }
            let avail = [t1, t2, t3].compactMap { $0 }
            if avail.count >= 2 {
                return recordComposed(SlideDescriptor(id: UUID(), layout: .duoPortrait, tiles: Array(avail.prefix(2)), variantSeed: slideCounter))
            }
            return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: avail, variantSeed: slideCounter))
        }

        if effectivePool.count >= 2 && lastLayout != .duoPortrait {
            let avail = [pickTile(prefer: nil), pickTile(prefer: nil)].compactMap { $0 }
            if avail.count == 2 {
                return recordComposed(SlideDescriptor(id: UUID(), layout: .duoPortrait, tiles: avail, variantSeed: slideCounter))
            }
            return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: avail, variantSeed: slideCounter))
        }

        let solo = [pickTile(prefer: nil)].compactMap { $0 }
        return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: solo, variantSeed: slideCounter))
    }
}
