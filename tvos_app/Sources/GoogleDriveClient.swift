import Foundation

enum GoogleDriveError: LocalizedError {
    case invalidConfiguration(String)
    case notConnected
    case authFailed(String)
    case folderNotFound
    case apiError(Int, String)
    case unsupportedFileType

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let msg):
            return msg
        case .notConnected:
            return "Google Drive n'est pas connecté."
        case .authFailed(let msg):
            return msg
        case .folderNotFound:
            return "Dossier Google Drive introuvable ou inaccessible. Vérifiez le lien/ID et que le compte connecté y a bien accès."
        case .apiError(let code, let msg):
            return "Erreur Google Drive (\(code)): \(msg)"
        case .unsupportedFileType:
            return "Format de fichier non supporté (photos et vidéos uniquement)."
        }
    }
}

private struct GoogleDriveConfig: Codable {
    var clientId: String = ""
    var clientSecret: String = ""
    var folderName: String = "AppleTV-Souvenirs"
    var folderId: String = ""
    var accessToken: String = ""
    var refreshToken: String = ""
    var tokenExpiry: Double = 0
    var scopeMode: String = "full"
    var lastRedirectURI: String = ""
}

private struct ThumbCacheEntry {
    let key: String
    let data: Data
    let mimeType: String
}

actor GoogleDriveClient {
    static let shared = GoogleDriveClient()

    private static let keychainAccount = "gdrive_config_v1"
    private static let legacyDefaultsKey = "souvenirs_gdrive_config_v1"
    private static let driveScopeFull = "https://www.googleapis.com/auth/drive"
    private static let cacheTTLSec: TimeInterval = 45.0
    private static let maxThumbEntries = 120
    private static let maxThumbTotalBytes = 16 * 1024 * 1024

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "heif", "hif", "avif"
    ]
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "3gp", "mts", "m2ts", "mpg", "mpeg", "ogv"
    ]
    private static let extToMime: [String: String] = [
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "png": "image/png",
        "webp": "image/webp",
        "gif": "image/gif",
        "bmp": "image/bmp",
        "heic": "image/heic",
        "heif": "image/heif",
        "hif": "image/heif",
        "avif": "image/avif",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "m4v": "video/x-m4v",
        "webm": "video/webm",
        "mkv": "video/x-matroska",
        "avi": "video/x-msvideo",
        "3gp": "video/3gpp",
        "mts": "video/mp2t",
        "m2ts": "video/mp2t",
        "mpg": "video/mpeg",
        "mpeg": "video/mpeg",
        "ogv": "video/ogg",
    ]
    private static let mimeToExt: [String: String] = [
        "video/quicktime": "mov",
        "video/mp4": "mp4",
        "video/x-m4v": "m4v",
        "video/webm": "webm",
        "video/x-matroska": "mkv",
        "video/x-msvideo": "avi",
        "video/3gpp": "3gp",
        "video/mp2t": "mts",
        "video/mpeg": "mpg",
        "video/ogg": "ogv",
        "image/jpeg": "jpg",
        "image/png": "png",
        "image/webp": "webp",
        "image/heic": "heic",
        "image/heif": "heif",
        "image/avif": "avif",
        "image/gif": "gif",
        "image/bmp": "bmp",
    ]

    private var config: GoogleDriveConfig
    private var itemsCache: [MediaItem] = []
    private var itemsCacheAt: Date = .distantPast
    private var thumbnailLinks: [String: String] = [:]
    private var thumbLRU: [ThumbCacheEntry] = []
    private var thumbBytesTotal: Int = 0
    private var inFlightRefreshTask: Task<String, Error>?

    private init() {
        if let raw = KeychainStore.load(account: Self.keychainAccount),
           let decoded = try? JSONDecoder().decode(GoogleDriveConfig.self, from: raw) {
            self.config = decoded
            UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        } else if let legacyRaw = UserDefaults.standard.data(forKey: Self.legacyDefaultsKey),
                  let decoded = try? JSONDecoder().decode(GoogleDriveConfig.self, from: legacyRaw) {
            self.config = decoded
            KeychainStore.save(legacyRaw, account: Self.keychainAccount)
            UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        } else {
            self.config = GoogleDriveConfig()
            UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        }
    }

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            _ = KeychainStore.save(data, account: Self.keychainAccount)
            UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        }
    }

    func isConnected() -> Bool {
        !config.refreshToken.isEmpty && !config.folderId.isEmpty
    }

    func statusSnapshot() -> DriveStatusSnapshot {
        let connected = isConnected()
        let folderId = connected ? config.folderId : ""
        let folderURL = folderId.isEmpty ? "" : "https://drive.google.com/drive/folders/\(folderId)"
        let scopeMode = connected ? (config.scopeMode.isEmpty ? "app_only" : config.scopeMode) : "full"
        return DriveStatusSnapshot(
            connected: connected,
            folderName: config.folderName.isEmpty ? "AppleTV-Souvenirs" : config.folderName,
            folderId: folderId,
            folderURL: folderURL,
            clientId: config.clientId,
            hasClientSecret: !config.clientSecret.isEmpty,
            scopeMode: scopeMode,
            needsReauth: connected && scopeMode != "full"
        )
    }

    func invalidateCache() {
        itemsCacheAt = .distantPast
    }

    func disconnect() {
        config.accessToken = ""
        config.refreshToken = ""
        config.tokenExpiry = 0
        config.folderId = ""
        config.scopeMode = "full"
        persistConfig()
        itemsCache.removeAll()
        itemsCacheAt = .distantPast
        thumbnailLinks.removeAll()
        thumbLRU.removeAll()
        thumbBytesTotal = 0
    }

    // MARK: - OAuth2

    func startAuth(
        clientId: String,
        clientSecret: String,
        folderName: String,
        redirectURI: String
    ) throws -> (authURL: String, redirectURI: String) {
        let trimmedId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalId = trimmedId.isEmpty ? config.clientId : trimmedId
        let finalSecret = trimmedSecret.isEmpty ? config.clientSecret : trimmedSecret
        let trimmedFolder = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalFolder = trimmedFolder.isEmpty ? "AppleTV-Souvenirs" : trimmedFolder

        guard !finalId.isEmpty, !finalSecret.isEmpty else {
            throw GoogleDriveError.invalidConfiguration("Client ID et Client Secret Google requis.")
        }

        config.clientId = finalId
        config.clientSecret = finalSecret
        config.folderName = finalFolder
        config.lastRedirectURI = redirectURI
        persistConfig()

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: finalId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.driveScopeFull),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]
        return (comps.string ?? "", redirectURI)
    }

    func exchangeAuthCode(_ codeOrURL: String, fallbackRedirectURI: String) async throws -> DriveStatusSnapshot {
        var code = codeOrURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedRedirect = config.lastRedirectURI.isEmpty ? fallbackRedirectURI : config.lastRedirectURI

        if code.contains("code="), let parsed = URLComponents(string: code) {
            if let foundCode = parsed.queryItems?.first(where: { $0.name == "code" })?.value {
                code = foundCode
            }
            if let scheme = parsed.scheme, let host = parsed.host, !scheme.isEmpty, !host.isEmpty {
                let portPart = parsed.port.map { ":\($0)" } ?? ""
                resolvedRedirect = "\(scheme)://\(host)\(portPart)\(parsed.path)"
            }
        }

        guard !code.isEmpty else {
            throw GoogleDriveError.authFailed("Code d'autorisation Google manquant.")
        }
        guard !config.clientId.isEmpty, !config.clientSecret.isEmpty else {
            throw GoogleDriveError.invalidConfiguration("Client ID et Client Secret Google manquants.")
        }

        let (status, resp) = try await formPost(
            url: URL(string: "https://oauth2.googleapis.com/token")!,
            params: [
                "code": code,
                "client_id": config.clientId,
                "client_secret": config.clientSecret,
                "redirect_uri": resolvedRedirect,
                "grant_type": "authorization_code",
            ]
        )

        guard status == 200, let accessToken = resp["access_token"] as? String, !accessToken.isEmpty else {
            let msg = (resp["error_description"] as? String)
                ?? (resp["error"] as? String)
                ?? "Échec d'échange du code Google."
            throw GoogleDriveError.authFailed(msg)
        }

        config.accessToken = accessToken
        if let refresh = resp["refresh_token"] as? String, !refresh.isEmpty {
            config.refreshToken = refresh
        }
        let expiresIn = (resp["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        config.tokenExpiry = Date().timeIntervalSince1970 + expiresIn
        let scopeStr = (resp["scope"] as? String) ?? ""
        if !scopeStr.isEmpty {
            let scopes = scopeStr.split(separator: " ").map(String.init)
            config.scopeMode = scopes.contains(Self.driveScopeFull) ? "full" : "app_only"
        } else {
            config.scopeMode = "full"
        }
        persistConfig()

        let (folderId, resolvedName) = try await ensureFolder()
        config.folderId = folderId
        config.folderName = resolvedName
        persistConfig()
        invalidateCache()

        return statusSnapshot()
    }

    func getValidAccessToken() async throws -> String {
        if !config.accessToken.isEmpty && Date().timeIntervalSince1970 < config.tokenExpiry - 60 {
            return config.accessToken
        }
        if let existingTask = inFlightRefreshTask {
            return try await existingTask.value
        }

        let refreshToken = config.refreshToken
        let clientId = config.clientId
        let clientSecret = config.clientSecret
        guard !refreshToken.isEmpty, !clientId.isEmpty, !clientSecret.isEmpty else {
            throw GoogleDriveError.notConnected
        }

        let task = Task<String, Error> {
            let (status, resp) = try await Self.performFormPost(
                url: URL(string: "https://oauth2.googleapis.com/token")!,
                params: [
                    "client_id": clientId,
                    "client_secret": clientSecret,
                    "refresh_token": refreshToken,
                    "grant_type": "refresh_token",
                ]
            )
            guard status == 200, let newToken = resp["access_token"] as? String, !newToken.isEmpty else {
                let msg = (resp["error_description"] as? String)
                    ?? (resp["error"] as? String)
                    ?? "Impossible de rafraîchir le jeton Google."
                throw GoogleDriveError.authFailed(msg)
            }
            return newToken
        }

        inFlightRefreshTask = task
        defer { inFlightRefreshTask = nil }

        let newToken = try await task.value
        config.accessToken = newToken
        config.tokenExpiry = Date().timeIntervalSince1970 + 3500
        persistConfig()
        return newToken
    }

    // MARK: - Folder management

    func setFolder(_ folderSpec: String) async throws -> DriveStatusSnapshot {
        let (folderId, resolvedName) = try await ensureFolder(folderSpec: folderSpec)
        config.folderId = folderId
        config.folderName = resolvedName
        persistConfig()
        invalidateCache()
        thumbnailLinks.removeAll()
        thumbLRU.removeAll()
        thumbBytesTotal = 0
        return statusSnapshot()
    }

    func ensureFolder(folderSpec: String? = nil) async throws -> (id: String, name: String) {
        let rawSpec = (folderSpec ?? config.folderName).trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = rawSpec.isEmpty ? "AppleTV-Souvenirs" : rawSpec
        let token = try await getValidAccessToken()
        let headers = ["Authorization": "Bearer \(token)"]

        if let directId = Self.extractDriveFolderId(spec) {
            let encodedId = directId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? directId
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(encodedId)")!
            comps.queryItems = [
                URLQueryItem(name: "fields", value: "id,name,mimeType,trashed"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
            ]
            let (status, meta) = try await httpJSON(method: "GET", url: comps.url!, headers: headers)
            let trashed = (meta["trashed"] as? Bool) ?? false
            let mime = (meta["mimeType"] as? String) ?? ""
            guard status == 200, !trashed, mime == "application/vnd.google-apps.folder",
                  let resolvedId = meta["id"] as? String else {
                throw GoogleDriveError.folderNotFound
            }
            let resolvedName = (meta["name"] as? String) ?? spec
            return (resolvedId, resolvedName)
        }

        let escaped = spec.replacingOccurrences(of: "'", with: "\\'")
        let query = "name = '\(escaped)' and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
        var searchComps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        searchComps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id,name)"),
            URLQueryItem(name: "pageSize", value: "10"),
            URLQueryItem(name: "orderBy", value: "modifiedTime desc"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
        ]
        let (status, data) = try await httpJSON(method: "GET", url: searchComps.url!, headers: headers)
        let files = (status == 200 ? (data["files"] as? [[String: Any]]) : nil) ?? []
        let candidates = files.compactMap { dict -> (id: String, name: String)? in
            guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
            let name = (dict["name"] as? String) ?? spec
            return (id, name)
        }

        if !candidates.isEmpty {
            if !config.folderId.isEmpty,
               let match = candidates.first(where: { $0.id == config.folderId }),
               await folderHasItems(folderId: match.id, headers: headers) {
                return match
            }
            for candidate in candidates.prefix(5) {
                if await folderHasItems(folderId: candidate.id, headers: headers) {
                    return candidate
                }
            }
            if !config.folderId.isEmpty,
               let match = candidates.first(where: { $0.id == config.folderId }) {
                return match
            }
            return candidates[0]
        }

        let createPayload = try JSONSerialization.data(withJSONObject: [
            "name": spec,
            "mimeType": "application/vnd.google-apps.folder",
        ])
        var postHeaders = headers
        postHeaders["Content-Type"] = "application/json; charset=UTF-8"
        let createURL = URL(string: "https://www.googleapis.com/drive/v3/files?fields=id,name&supportsAllDrives=true")!
        let (createStatus, created) = try await httpJSON(method: "POST", url: createURL, headers: postHeaders, body: createPayload)
        guard (createStatus == 200 || createStatus == 201), let createdId = created["id"] as? String else {
            let msg = (created["error"] as? [String: Any])?["message"] as? String ?? "Impossible de créer le dossier Google Drive"
            throw GoogleDriveError.apiError(createStatus, msg)
        }
        return (createdId, (created["name"] as? String) ?? spec)
    }

    private func folderHasItems(folderId: String, headers: [String: String]) async -> Bool {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: "'\(folderId)' in parents and trashed = false"),
            URLQueryItem(name: "pageSize", value: "1"),
            URLQueryItem(name: "fields", value: "files(id)"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
            URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
        ]
        guard let url = comps.url,
              let (status, data) = try? await httpJSON(method: "GET", url: url, headers: headers),
              status == 200,
              let files = data["files"] as? [[String: Any]] else {
            return false
        }
        return !files.isEmpty
    }

    // MARK: - Media Listing

    func listItems(forceRefresh: Bool = false) async throws -> [MediaItem] {
        if !forceRefresh,
           !itemsCache.isEmpty || itemsCacheAt != .distantPast,
           Date().timeIntervalSince(itemsCacheAt) < Self.cacheTTLSec {
            return itemsCache
        }
        var folderId = config.folderId
        guard !folderId.isEmpty else { return [] }

        let token = try await getValidAccessToken()
        let headers = ["Authorization": "Bearer \(token)"]
        var rawFiles: [[String: Any]] = []
        var pageToken: String? = nil
        var retriedFolder = false

        while true {
            var queryItems = [
                URLQueryItem(name: "q", value: "'\(folderId)' in parents and trashed = false"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
                URLQueryItem(
                    name: "fields",
                    value: "nextPageToken,files(id,name,mimeType,size,modifiedTime,thumbnailLink,shortcutDetails(targetId,targetMimeType),imageMediaMetadata(width,height,rotation),videoMediaMetadata(width,height))"
                ),
            ]
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            comps.queryItems = queryItems

            let (status, data) = try await httpJSON(method: "GET", url: comps.url!, headers: headers)
            if status == 404 && !retriedFolder {
                retriedFolder = true
                let ensured = try await ensureFolder()
                folderId = ensured.id
                config.folderId = ensured.id
                config.folderName = ensured.name
                persistConfig()
                rawFiles.removeAll()
                pageToken = nil
                continue
            }
            guard status == 200 else {
                let errMsg = ((data["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(status)"
                throw GoogleDriveError.apiError(status, errMsg)
            }
            if let batch = data["files"] as? [[String: Any]] {
                rawFiles.append(contentsOf: batch)
            }
            if let next = data["nextPageToken"] as? String, !next.isEmpty {
                pageToken = next
            } else {
                break
            }
        }

        var items: [MediaItem] = []
        var seenNames: [String: Int] = [:]
        var newThumbLinks: [String: String] = [:]

        for file in rawFiles {
            let origName = (file["name"] as? String) ?? ""
            var mimeRaw = (file["mimeType"] as? String) ?? ""
            guard var fileId = file["id"] as? String, !fileId.isEmpty else { continue }

            if mimeRaw == "application/vnd.google-apps.shortcut",
               let sc = file["shortcutDetails"] as? [String: Any],
               let targetId = sc["targetId"] as? String, !targetId.isEmpty {
                fileId = targetId
                mimeRaw = (sc["targetMimeType"] as? String) ?? mimeRaw
            }

            guard let info = Self.guessMediaInfo(filename: origName, fallbackMime: mimeRaw) else {
                continue
            }

            var displayName = origName
            let lowerKey = displayName.lowercased()
            if let count = seenNames[lowerKey] {
                let nextCount = count + 1
                seenNames[lowerKey] = nextCount
                let ns = origName as NSString
                let stem = ns.deletingPathExtension
                let ext = ns.pathExtension
                displayName = ext.isEmpty ? "\(stem) (\(nextCount))" : "\(stem) (\(nextCount)).\(ext)"
            } else {
                seenNames[lowerKey] = 1
            }

            if let thumbLink = file["thumbnailLink"] as? String, !thumbLink.isEmpty {
                newThumbLinks[fileId] = thumbLink
            }

            let dims = Self.extractMediaDimensions(fileObj: file, kind: info.kind)
            let sizeInt64 = Int64((file["size"] as? String) ?? "") ?? (file["size"] as? NSNumber)?.int64Value ?? 0
            let mtime = Self.parseDriveTime(file["modifiedTime"] as? String)

            items.append(
                MediaItem(
                    id: fileId,
                    name: displayName,
                    kind: info.kind,
                    mime_type: info.mimeType,
                    size: sizeInt64,
                    mtime: mtime,
                    width: dims.width,
                    height: dims.height,
                    orientation: dims.orientation
                )
            )
        }

        items.sort { $0.mtime > $1.mtime }
        itemsCache = items
        itemsCacheAt = Date()
        thumbnailLinks = newThumbLinks
        return items
    }

    func itemById(_ itemId: String) async -> MediaItem? {
        guard let list = try? await listItems(forceRefresh: false) else { return nil }
        return list.first(where: { $0.id == itemId })
    }

    // MARK: - Thumbnails

    func fetchThumbnail(itemId: String, size: Int = 480) async -> (Data, String)? {
        let reqSize = max(220, min(2160, size))
        let cacheKey = "\(itemId):\(reqSize)"

        if let idx = thumbLRU.firstIndex(where: { $0.key == cacheKey }) {
            let hit = thumbLRU.remove(at: idx)
            thumbLRU.append(hit)
            return (hit.data, hit.mimeType)
        }

        var link = thumbnailLinks[itemId]
        if link == nil {
            link = await fetchFreshThumbLink(itemId: itemId, waitIfMissing: true)
        }
        guard let initialLink = link else { return nil }

        var result = await downloadThumbBytes(urlString: Self.resizeDriveThumbURL(initialLink, size: reqSize))
        if result == nil {
            if let fresh = await fetchFreshThumbLink(itemId: itemId, waitIfMissing: false) {
                result = await downloadThumbBytes(urlString: Self.resizeDriveThumbURL(fresh, size: reqSize))
            }
        }
        guard let (data, mime) = result, !data.isEmpty else { return nil }

        if data.count <= 4 * 1024 * 1024 {
            if let existingIdx = thumbLRU.firstIndex(where: { $0.key == cacheKey }) {
                let removed = thumbLRU.remove(at: existingIdx)
                thumbBytesTotal -= removed.data.count
            }
            thumbLRU.append(ThumbCacheEntry(key: cacheKey, data: data, mimeType: mime))
            thumbBytesTotal += data.count
            while thumbLRU.count > Self.maxThumbEntries || thumbBytesTotal > Self.maxThumbTotalBytes {
                let evicted = thumbLRU.removeFirst()
                thumbBytesTotal -= evicted.data.count
            }
        }
        return (data, mime)
    }

    private func fetchFreshThumbLink(itemId: String, waitIfMissing: Bool) async -> String? {
        guard let token = try? await getValidAccessToken() else { return nil }
        let encodedId = itemId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? itemId
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(encodedId)")!
        comps.queryItems = [
            URLQueryItem(name: "fields", value: "thumbnailLink"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
        ]
        guard let url = comps.url else { return nil }

        let attempts = waitIfMissing ? 2 : 1
        for attempt in 0..<attempts {
            if let (status, data) = try? await httpJSON(
                method: "GET",
                url: url,
                headers: ["Authorization": "Bearer \(token)"],
                timeout: 15
            ), status == 200, let link = data["thumbnailLink"] as? String, !link.isEmpty {
                thumbnailLinks[itemId] = link
                return link
            }
            if waitIfMissing && attempt == 0 {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
        return nil
    }

    private func downloadThumbBytes(urlString: String) async -> (Data, String)? {
        guard let url = URL(string: urlString) else { return nil }
        let host = url.host?.lowercased() ?? ""
        let needsAuth = ["googleusercontent.com", "googleapis.com", "google.com"].contains {
            host == $0 || host.hasSuffix(".\($0)")
        }
        let token = needsAuth ? (try? await getValidAccessToken()) : nil

        func attempt(withAuth: Bool) async -> (status: Int, data: Data, mime: String)? {
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            if withAuth, let token, !token.isEmpty {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            guard let (data, resp) = try? await DirectDriveSession.shared.session.data(for: req),
                  let http = resp as? HTTPURLResponse else {
                return nil
            }
            let mime = http.value(forHTTPHeaderField: "Content-Type") ?? "image/jpeg"
            return (http.statusCode, data, mime)
        }

        if let first = await attempt(withAuth: needsAuth) {
            if first.status == 200 && !first.data.isEmpty {
                return (first.data, first.mime)
            }
            if needsAuth && [400, 401, 403].contains(first.status) {
                if let second = await attempt(withAuth: false), second.status == 200 && !second.data.isEmpty {
                    return (second.data, second.mime)
                }
            }
        }
        return nil
    }

    // MARK: - Upload & Delete

    func uploadFile(fileName: String, mimeType: String?, fileURL: URL, contentLength: Int64) async throws -> MediaItem {
        var clean = Self.sanitizeFilename(fileName)
        let ext = (clean as NSString).pathExtension.lowercased()
        let isKnownExt = Self.imageExtensions.contains(ext) || Self.videoExtensions.contains(ext)
        if !isKnownExt, let mimeType {
            let baseMime = mimeType.lowercased().split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            var resolvedExt = Self.mimeToExt[baseMime]
            if resolvedExt == nil {
                if baseMime.hasPrefix("video/") { resolvedExt = "mp4" }
                else if baseMime.hasPrefix("image/") { resolvedExt = "jpg" }
            }
            if let resolvedExt {
                let stem = (clean as NSString).deletingPathExtension
                clean = "\(stem).\(resolvedExt)"
            }
        }

        guard let info = Self.guessMediaInfo(filename: clean, fallbackMime: mimeType) else {
            throw GoogleDriveError.unsupportedFileType
        }

        if config.folderId.isEmpty {
            let ensured = try await ensureFolder()
            config.folderId = ensured.id
            config.folderName = ensured.name
            persistConfig()
        }

        let token = try await getValidAccessToken()
        var uploadURLString: String?

        for attempt in 0..<2 {
            let initURL = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&supportsAllDrives=true&fields=id,name,mimeType,size,modifiedTime")!
            var initReq = URLRequest(url: initURL)
            initReq.httpMethod = "POST"
            initReq.timeoutInterval = 30
            initReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            initReq.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            initReq.setValue(info.mimeType, forHTTPHeaderField: "X-Upload-Content-Type")
            initReq.setValue("\(contentLength)", forHTTPHeaderField: "X-Upload-Content-Length")
            initReq.httpBody = try JSONSerialization.data(withJSONObject: [
                "name": clean,
                "parents": [config.folderId],
            ])

            let (initData, initResp) = try await URLSession.shared.data(for: initReq)
            guard let http = initResp as? HTTPURLResponse else {
                throw GoogleDriveError.apiError(500, "Réponse invalide de Google Drive")
            }
            if http.statusCode == 404 && attempt == 0 {
                let ensured = try await ensureFolder()
                config.folderId = ensured.id
                config.folderName = ensured.name
                persistConfig()
                continue
            }
            guard http.statusCode == 200 || http.statusCode == 201 else {
                let msg = String(data: initData, encoding: .utf8) ?? "HTTP \(http.statusCode)"
                throw GoogleDriveError.apiError(http.statusCode, msg)
            }
            uploadURLString = http.value(forHTTPHeaderField: "Location")
            break
        }

        guard let uploadURLStr = uploadURLString, let uploadURL = URL(string: uploadURLStr) else {
            throw GoogleDriveError.apiError(500, "En-tête Location manquant pour l'upload Google Drive.")
        }

        var putReq = URLRequest(url: uploadURL)
        putReq.httpMethod = "PUT"
        putReq.timeoutInterval = 600
        putReq.setValue(info.mimeType, forHTTPHeaderField: "Content-Type")
        putReq.setValue("\(contentLength)", forHTTPHeaderField: "Content-Length")

        let (respData, putResp) = try await URLSession.shared.upload(for: putReq, fromFile: fileURL)
        guard let putHTTP = putResp as? HTTPURLResponse, (200...201).contains(putHTTP.statusCode) else {
            let code = (putResp as? HTTPURLResponse)?.statusCode ?? 500
            let raw = String(data: respData, encoding: .utf8) ?? ""
            throw GoogleDriveError.apiError(code, raw)
        }

        let created = (try? JSONSerialization.jsonObject(with: respData) as? [String: Any]) ?? [:]
        invalidateCache()

        let createdId = (created["id"] as? String) ?? ""
        let createdName = (created["name"] as? String) ?? clean
        let createdSize = Int64((created["size"] as? String) ?? "") ?? (created["size"] as? NSNumber)?.int64Value ?? contentLength
        let createdMtime = Self.parseDriveTime(created["modifiedTime"] as? String)

        return MediaItem(
            id: createdId,
            name: createdName,
            kind: info.kind,
            mime_type: info.mimeType,
            size: createdSize,
            mtime: createdMtime,
            width: nil,
            height: nil,
            orientation: nil
        )
    }

    func deleteItem(itemId: String) async throws -> Bool {
        let items = (try? await listItems(forceRefresh: false)) ?? []
        guard items.contains(where: { $0.id == itemId }) else {
            return false
        }
        let token = try await getValidAccessToken()
        let encodedId = itemId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? itemId
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(encodedId)?supportsAllDrives=true")!
        let body = try JSONSerialization.data(withJSONObject: ["trashed": true])
        let (status, _) = try await httpJSON(
            method: "PATCH",
            url: url,
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json; charset=UTF-8",
            ],
            body: body
        )
        if status == 200 || status == 204 {
            invalidateCache()
            thumbnailLinks.removeValue(forKey: itemId)
            let prefix = "\(itemId):"
            thumbLRU.removeAll { entry in
                if entry.key == itemId || entry.key.hasPrefix(prefix) {
                    thumbBytesTotal -= entry.data.count
                    return true
                }
                return false
            }
            return true
        }
        return false
    }

    // MARK: - HTTP Helpers

    private func formPost(url: URL, params: [String: String]) async throws -> (Int, [String: Any]) {
        try await Self.performFormPost(url: url, params: params)
    }

    private static func performFormPost(url: URL, params: [String: String]) async throws -> (Int, [String: Any]) {
        var comps = URLComponents()
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        let bodyStr = comps.percentEncodedQuery ?? ""
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyStr.data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 500
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (status, obj)
    }

    private func httpJSON(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 30
    ) async throws -> (Int, [String: Any]) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 500
        if data.isEmpty {
            return (status, [:])
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (status, obj)
        }
        return (status, ["error": String(data: data, encoding: .utf8) ?? ""])
    }

    // MARK: - Static Media & Parsing Helpers

    static func extractDriveFolderId(_ spec: String) -> String? {
        let raw = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let match = raw.range(of: #"/folders/([A-Za-z0-9_-]{15,})"#, options: .regularExpression) {
            let sub = String(raw[match])
            return String(sub.dropFirst("/folders/".count))
        }
        if let match = raw.range(of: #"[?&]id=([A-Za-z0-9_-]{15,})"#, options: .regularExpression) {
            let sub = String(raw[match])
            if let eqIdx = sub.firstIndex(of: "=") {
                return String(sub[sub.index(after: eqIdx)...])
            }
        }
        if !raw.contains(" "), !raw.contains("/"),
           raw.range(of: #"^[A-Za-z0-9_-]{25,}$"#, options: .regularExpression) != nil {
            return raw
        }
        return nil
    }

    static func guessMediaInfo(filename: String, fallbackMime: String?) -> (kind: String, mimeType: String)? {
        let ext = (filename as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) {
            let mime = extToMime[ext] ?? fallbackMime ?? "image/jpeg"
            return ("image", mime)
        }
        if videoExtensions.contains(ext) {
            let mime = extToMime[ext] ?? fallbackMime ?? "video/mp4"
            return ("video", mime)
        }
        if let fallbackMime {
            let lower = fallbackMime.lowercased().split(separator: ";").first.map {
                String($0).trimmingCharacters(in: .whitespaces)
            } ?? ""
            if lower.hasPrefix("image/") {
                return ("image", lower)
            }
            if lower.hasPrefix("video/") {
                return ("video", lower)
            }
        }
        return nil
    }

    static func sanitizeFilename(_ filename: String) -> String {
        var raw = (filename.removingPercentEncoding ?? filename).trimmingCharacters(in: .whitespacesAndNewlines)
        raw = raw.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? raw
        raw = raw.replacingOccurrences(of: #"[\x00-\x1f<>:"/\\|?*]+"#, with: "_", options: .regularExpression)
        while raw.hasPrefix(".") || raw.hasPrefix(" ") {
            raw.removeFirst()
        }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            raw = "media_\(Int(Date().timeIntervalSince1970)).jpg"
        }
        let ns = raw as NSString
        var stem = ns.deletingPathExtension.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if stem.isEmpty {
            stem = "media_\(Int(Date().timeIntervalSince1970))"
        }
        var ext = ns.pathExtension.lowercased()
        if ext.isEmpty {
            ext = "bin"
        }
        if stem.count > 120 {
            stem = String(stem.prefix(120))
        }
        return "\(stem).\(ext)"
    }

    static func resizeDriveThumbURL(_ link: String, size: Int) -> String {
        let clamped = max(220, min(2160, size))
        let raw = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, var comps = URLComponents(string: raw) else { return raw }
        let host = (comps.host ?? "").lowercased()
        if host.contains("drive.google.com") && comps.path.contains("/thumbnail") {
            var items = comps.queryItems ?? []
            items.removeAll { $0.name == "sz" }
            items.append(URLQueryItem(name: "sz", value: "w\(clamped)"))
            comps.queryItems = items
            return comps.string ?? raw
        }
        if let range = raw.range(of: #"=[swh]\d+[^/&?]*$"#, options: .regularExpression) {
            return raw.replacingCharacters(in: range, with: "=s\(clamped)")
        }
        if host.contains("googleusercontent.com") && (comps.query ?? "").isEmpty {
            return "\(raw)=s\(clamped)"
        }
        return raw
    }

    private static func extractMediaDimensions(fileObj: [String: Any], kind: String) -> (width: Int?, height: Int?, orientation: String?) {
        let metaKey = kind == "image" ? "imageMediaMetadata" : "videoMediaMetadata"
        guard let meta = fileObj[metaKey] as? [String: Any] else {
            return (nil, nil, "unknown")
        }
        var width = (meta["width"] as? NSNumber)?.intValue ?? 0
        var height = (meta["height"] as? NSNumber)?.intValue ?? 0
        if kind == "image" {
            let rotation = (meta["rotation"] as? NSNumber)?.intValue ?? 0
            if [1, 3, 90, 270].contains(rotation) {
                swap(&width, &height)
            }
        }
        guard width > 0, height > 0 else {
            return (nil, nil, "unknown")
        }
        let orientation: String
        if Double(height) > Double(width) * 1.05 {
            orientation = "portrait"
        } else if Double(width) >= Double(height) * 1.05 {
            orientation = "landscape"
        } else {
            orientation = "square"
        }
        return (width, height, orientation)
    }

    private static func parseDriveTime(_ iso: String?) -> Double {
        guard let iso, !iso.isEmpty else { return Date().timeIntervalSince1970 }
        let fmtFrac = ISO8601DateFormatter()
        fmtFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fmtFrac.date(from: iso) {
            return date.timeIntervalSince1970
        }
        let fmtPlain = ISO8601DateFormatter()
        fmtPlain.formatOptions = [.withInternetDateTime]
        if let date = fmtPlain.date(from: iso) {
            return date.timeIntervalSince1970
        }
        return Date().timeIntervalSince1970
    }
}
