import Foundation
import SwiftUI

@MainActor
final class ServerClient: ObservableObject {
    @AppStorage("server_url") var serverURL: String = "http://homeassistant.local:8090"
    @AppStorage("local_layout_override") var localLayoutOverride: String = ""

    @Published var items: [MediaItem] = []
    @Published var settings = SlideshowSettings()
    @Published var previousSlide: SlideDescriptor?
    @Published var currentSlide: SlideDescriptor?
    @Published var incomingOpacity: Double = 1.0
    @Published var isLoading = false
    @Published var needsPinAuth = false
    @Published var errorMessage: String?
    @Published var isPaused = false
    @Published var localMuteOverride: Bool?

    private var orientationCache: [String: MediaOrientation] = [:]
    private var order: [Int] = []
    private var queueCursor: Int = 0
    private var slideHistory: [SlideDescriptor] = []
    private var historyIdx: Int = -1
    private var slideCounter: Int = 0

    private var preloadedNextSlide: SlideDescriptor?
    private var lastLayout: TileLayoutKind?
    private var lastLeadId: String?

    private var syncTimer: Timer?
    private var advanceTimer: Timer?
    private var safetyTimer: Timer?
    private var transitionTask: Task<Void, Never>?
    private var fadeCleanupTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var backgroundVideoWarmTask: Task<Void, Never>?
    private var minElapsed = false
    private var videoEnded = true

    var normalizedBaseURL: String {
        var trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            trimmed = "http://homeassistant.local:8090"
        }
        if !trimmed.hasPrefix("http://") && !trimmed.hasPrefix("https://") {
            trimmed = "http://\(trimmed)"
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    var effectiveLayoutMode: String {
        localLayoutOverride.isEmpty ? settings.layout_mode : localLayoutOverride
    }

    var effectiveMuted: Bool {
        localMuteOverride ?? settings.mute_videos
    }

    func mediaURL(for item: MediaItem) -> URL? {
        let encodedId = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
        let encodedName = item.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.name
        return URL(string: "\(normalizedBaseURL)/media/\(encodedId)/\(encodedName)")
    }

    func thumbURL(for item: MediaItem) -> URL? {
        let encodedId = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
        return URL(string: "\(normalizedBaseURL)/api/thumb/\(encodedId)")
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
        stop()
        Task {
            await syncFromServer(forceInitialAdvance: true)
        }
        syncTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.syncFromServer(forceInitialAdvance: false)
            }
        }
    }

    func stop() {
        syncTimer?.invalidate()
        syncTimer = nil
        transitionTask?.cancel()
        transitionTask = nil
        fadeCleanupTask?.cancel()
        fadeCleanupTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        backgroundVideoWarmTask?.cancel()
        backgroundVideoWarmTask = nil
        clearSlideTimers()
    }

    func reconnect() {
        transitionTask?.cancel()
        fadeCleanupTask?.cancel()
        preloadTask?.cancel()
        backgroundVideoWarmTask?.cancel()
        backgroundVideoWarmTask = nil
        slideHistory.removeAll()
        historyIdx = -1
        preloadedNextSlide = nil
        previousSlide = nil
        currentSlide = nil
        incomingOpacity = 1.0
        clearSlideTimers()
        Task {
            await syncFromServer(forceInitialAdvance: true)
        }
    }

    func togglePause() {
        isPaused.toggle()
        if isPaused {
            clearSlideTimers()
        } else if let current = currentSlide {
            armTimers(for: current)
        }
    }

    func toggleLayoutMode() {
        localLayoutOverride = effectiveLayoutMode == "single" ? "mosaic" : "single"
        preloadedNextSlide = nil
        preloadTask?.cancel()
        slideHistory = Array(slideHistory.prefix(max(0, historyIdx + 1)))
        showStep(1)
    }

    func toggleMute() {
        localMuteOverride = !effectiveMuted
    }

    func loginWithPin(_ pin: String) async -> Bool {
        guard let url = URL(string: "\(normalizedBaseURL)/api/auth/login") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["pin": pin])
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                needsPinAuth = false
                errorMessage = nil
                await syncFromServer(forceInitialAdvance: true)
                return true
            }
            errorMessage = "Code PIN incorrect."
        } catch {
            errorMessage = error.localizedDescription
        }
        return false
    }

    func syncFromServer(forceInitialAdvance: Bool) async {
        if items.isEmpty { isLoading = true }
        defer { isLoading = false }

        guard let statusURL = URL(string: "\(normalizedBaseURL)/api/status"),
              let mediaURL = URL(string: "\(normalizedBaseURL)/api/media") else {
            errorMessage = "Adresse serveur invalide : \(serverURL)"
            return
        }

        do {
            var stReq = URLRequest(url: statusURL)
            stReq.timeoutInterval = 8
            var mediaReq = URLRequest(url: mediaURL)
            mediaReq.timeoutInterval = 12

            async let stPair = URLSession.shared.data(for: stReq)
            async let mediaPair = URLSession.shared.data(for: mediaReq)
            let (stData, stResp) = try await stPair
            let (mData, mResp) = try await mediaPair

            if let httpSt = stResp as? HTTPURLResponse, httpSt.statusCode == 200 {
                if let decoded = try? JSONDecoder().decode(StatusResponse.self, from: stData),
                   let ss = decoded.slideshow {
                    settings = ss
                }
            }

            if let httpM = mResp as? HTTPURLResponse {
                if httpM.statusCode == 401 {
                    needsPinAuth = true
                    errorMessage = "Code PIN requis par le serveur."
                    return
                }
                if httpM.statusCode != 200 {
                    errorMessage = "Erreur serveur HTTP \(httpM.statusCode)"
                    return
                }
            }

            let mediaPayload = try JSONDecoder().decode(MediaListResponse.self, from: mData)
            needsPinAuth = false
            errorMessage = nil

            let newItems = mediaPayload.items
            for item in newItems {
                let o = item.resolvedOrientation
                if o != .unknown && orientationCache[item.id] == nil {
                    orientationCache[item.id] = o
                }
            }

            let changed = newItems.count != items.count || zip(newItems, items).contains { $0.id != $1.id }
            if changed {
                let hadSlide = currentSlide != nil
                items = newItems
                buildOrder()
                slideHistory.removeAll()
                historyIdx = -1
                preloadedNextSlide = nil
                if forceInitialAdvance || !hadSlide {
                    showStep(1)
                }
            } else if forceInitialAdvance && currentSlide == nil && !items.isEmpty {
                showStep(1)
            }
            if !items.isEmpty {
                startBackgroundVideoWarmup()
            }
        } catch {
            errorMessage = "Impossible de joindre \(normalizedBaseURL) (\(error.localizedDescription))"
        }
    }

    func showStep(_ step: Int) {
        guard !items.isEmpty else {
            previousSlide = nil
            currentSlide = nil
            return
        }
        if step < 0 {
            if historyIdx > 0 {
                historyIdx -= 1
                scheduleSlideActivation(slideHistory[historyIdx], animated: currentSlide != nil)
            }
            return
        }
        if historyIdx + 1 < slideHistory.count {
            historyIdx += 1
            scheduleSlideActivation(slideHistory[historyIdx], animated: currentSlide != nil)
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
        scheduleSlideActivation(nextSlide, animated: currentSlide != nil)
    }

    func notifyVideoEnded(slideId: UUID) {
        guard currentSlide?.id == slideId else { return }
        videoEnded = true
        maybeAdvanceIfReady()
    }

    func shouldLoopShortVideo(slideId: UUID) -> Bool {
        guard currentSlide?.id == slideId else { return false }
        return !minElapsed
    }

    private func scheduleSlideActivation(_ slide: SlideDescriptor, animated: Bool) {
        transitionTask?.cancel()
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

        if animated, let prev = currentSlide {
            previousSlide = prev
            incomingOpacity = 0.0
            currentSlide = slide
            withAnimation(.easeInOut(duration: 1.45)) {
                incomingOpacity = 1.0
            }
            fadeCleanupTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_550_000_000)
                guard let self, !Task.isCancelled else { return }
                self.previousSlide = nil
            }
        } else {
            previousSlide = nil
            currentSlide = slide
            incomingOpacity = 1.0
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
        await withTaskGroup(of: (String, CGSize?).self) { group in
            for item in slide.tiles {
                if item.isVideo {
                    let thumb = thumbURL(for: item)
                    group.addTask {
                        _ = await ImageMemoryCache.shared.prefetch(url: thumb, cacheKey: "thumb:\(item.id)")
                        return (item.id, nil)
                    }
                    let isPlayingNow = currentSlide?.tiles.contains(where: { $0.id == item.id }) == true
                    if !isPlayingNow,
                       item.size > 0,
                       item.size <= 120 * 1024 * 1024,
                       VideoDiskCache.shared.cachedFileURL(itemId: item.id, fileName: item.name, expectedSize: item.size) == nil,
                       let videoURL = mediaURL(for: item) {
                        Task.detached(priority: .utility) {
                            _ = await VideoDiskCache.shared.prefetch(item: item, remoteURL: videoURL)
                        }
                    }
                } else {
                    let url = mediaURL(for: item)
                    group.addTask {
                        let img = await ImageMemoryCache.shared.prefetch(url: url, cacheKey: item.id)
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
        let videos = Array(items.filter { $0.isVideo }.prefix(20))
        guard !videos.isEmpty else { return }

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
                while self.currentSlide?.tiles.contains(where: { $0.id == video.id }) == true {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                }
                guard let remoteURL = self.mediaURL(for: video) else { continue }
                _ = await VideoDiskCache.shared.prefetch(item: video, remoteURL: remoteURL)
            }
        }
    }

    private func clearSlideTimers() {
        advanceTimer?.invalidate()
        advanceTimer = nil
        safetyTimer?.invalidate()
        safetyTimer = nil
    }

    private func armTimers(for slide: SlideDescriptor) {
        clearSlideTimers()
        minElapsed = false
        videoEnded = !slide.hasVideo

        let dur = Double(max(3, settings.photo_duration_sec))
        advanceTimer = Timer.scheduledTimer(withTimeInterval: dur, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentSlide?.id == slide.id else { return }
                self.minElapsed = true
                self.maybeAdvanceIfReady()
            }
        }

        if slide.hasVideo {
            safetyTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.currentSlide?.id == slide.id else { return }
                    self.minElapsed = true
                    self.videoEnded = true
                    self.maybeAdvanceIfReady()
                }
            }
        }
    }

    private func maybeAdvanceIfReady() {
        guard !isPaused, minElapsed, videoEnded else { return }
        showStep(1)
    }

    private func buildOrder() {
        order = Array(items.indices)
        if settings.shuffle {
            order.shuffle()
        }
        queueCursor = 0
    }

    private func peekCandidates(count: Int) -> [MediaItem] {
        guard !items.isEmpty else { return [] }
        if order.isEmpty { buildOrder() }
        var picked: [MediaItem] = []
        var seen = Set<String>()
        var steps = 0
        while picked.count < count && steps < items.count * 2 {
            if queueCursor >= order.count { buildOrder() }
            let idx = order[queueCursor]
            queueCursor += 1
            steps += 1
            let candidate = items[idx]
            if !seen.contains(candidate.id) {
                seen.insert(candidate.id)
                picked.append(candidate)
            }
        }
        return picked
    }

    private func recordComposed(_ slide: SlideDescriptor) -> SlideDescriptor {
        lastLayout = slide.layout
        lastLeadId = slide.tiles.first?.id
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

        var pool = peekCandidates(count: min(items.count, 10))
        if items.count >= 2, let first = pool.first, first.id == lastLeadId, pool.count > 1 {
            let alt = pool.remove(at: 1)
            pool.insert(alt, at: 0)
        }
        guard let lead = pool.first else {
            return recordComposed(SlideDescriptor(id: UUID(), layout: .heroSingle, tiles: [], variantSeed: slideCounter))
        }

        let leadOrient = orientation(for: lead)
        let portraitCount = pool.filter { orientation(for: $0) == .portrait }.count
        let landscapeCount = pool.filter { orientation(for: $0) != .portrait }.count
        var videoUsed = false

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

        // Small library variety: never repeat the same layout twice in a row when alternatives exist
        if items.count == 2 {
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

        if (leadOrient == .landscape && slideCounter % 5 == 0) || (items.count <= 6 && lastLayout != .heroSingle && slideCounter % 4 == 0) {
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

        if pool.count >= 4 && lastLayout != .grid2x2 && slideCounter % 2 == 0 {
            let quad = (0..<4).compactMap { _ in pickTile(prefer: .landscape) }
            if quad.count == 4 {
                return recordComposed(SlideDescriptor(id: UUID(), layout: .grid2x2, tiles: quad, variantSeed: slideCounter))
            }
        }

        if pool.count >= 3 {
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

        if pool.count >= 2 && lastLayout != .duoPortrait {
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
