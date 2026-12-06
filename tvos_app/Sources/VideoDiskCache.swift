import CryptoKit
import Foundation

final class DirectDriveSession: NSObject, URLSessionTaskDelegate {
    static let shared = DirectDriveSession()

    lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    static func directDriveMediaURL(fileId: String) -> URL? {
        guard !fileId.isEmpty else { return nil }
        let encodedId = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        return URL(string: "https://www.googleapis.com/drive/v3/files/\(encodedId)?alt=media&supportsAllDrives=true")
    }

    static func directDriveMediaRequest(fileId: String, token: String, timeout: TimeInterval = 60) -> URLRequest? {
        guard !token.isEmpty, let url = directDriveMediaURL(fileId: fileId) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return req
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var mutable = request
        if let host = request.url?.host?.lowercased(), !host.hasSuffix("googleapis.com") {
            mutable.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(mutable)
    }
}

actor VideoDiskCache {
    static let shared = VideoDiskCache()
    static let maxCachedFileBytes: Int64 = 250 * 1024 * 1024

    private let cacheDir: URL
    private let maxCacheBytes: Int64 = 1_500 * 1024 * 1024
    private let allowedVideoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "webm", "mkv", "avi", "3gp", "mts", "m2ts", "mpg", "mpeg", "ogv"
    ]
    private var inFlight: [String: Task<URL?, Never>] = [:]
    private var failedUntil: [String: Date] = [:]

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.cacheDir = base.appendingPathComponent("SouvenirsVideos", isDirectory: true)
    }

    nonisolated private func targetFileURL(itemId: String, fileName: String) -> URL {
        let digest = SHA256.hash(data: Data(itemId.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let rawExt = (fileName as NSString).pathExtension.lowercased()
        let ext = allowedVideoExtensions.contains(rawExt) ? rawExt : "mp4"
        return cacheDir.appendingPathComponent("\(hex).\(ext)", isDirectory: false)
    }

    func prune(keepingIds: Set<String>) {
        let validStems = Set(keepingIds.map { id -> String in
            let digest = SHA256.hash(data: Data(id.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        })
        let inFlightStems = Set(inFlight.keys.map { id -> String in
            let digest = SHA256.hash(data: Data(id.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        })
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for fileURL in urls {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if !validStems.contains(stem) && !inFlightStems.contains(stem) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    nonisolated func cachedFileURL(itemId: String, fileName: String, expectedSize: Int64) -> URL? {
        let url = targetFileURL(itemId: itemId, fileName: fileName)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            return nil
        }
        if expectedSize > 0 && fileSize != expectedSize {
            return nil
        }
        return url
    }

    func removeCachedFile(itemId: String, fileName: String) {
        let url = targetFileURL(itemId: itemId, fileName: fileName)
        try? FileManager.default.removeItem(at: url)
    }

    func prefetch(
        item: MediaItem,
        remoteURL: URL? = nil,
        directDriveToken: String? = nil,
        allowServerFallback: Bool = false
    ) async -> URL? {
        guard item.size > 0, item.size <= Self.maxCachedFileBytes else {
            return nil
        }
        if let until = failedUntil[item.id], until > Date() {
            return nil
        }
        if let existingURL = cachedFileURL(itemId: item.id, fileName: item.name, expectedSize: item.size) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: existingURL.path)
            return existingURL
        }
        if let active = inFlight[item.id] {
            return await active.value
        }

        let destURL = targetFileURL(itemId: item.id, fileName: item.name)
        let dirURL = cacheDir
        let expectedSize = item.size
        let canUseServerFallback = (allowServerFallback || directDriveToken == nil) && remoteURL != nil

        let task = Task<URL?, Never>(priority: .utility) {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)

                var downloadedTempURL: URL?
                if let token = directDriveToken,
                   let directReq = DirectDriveSession.directDriveMediaRequest(fileId: item.id, token: token, timeout: 120),
                   let (tmp, resp) = try? await DirectDriveSession.shared.session.download(for: directReq),
                   let http = resp as? HTTPURLResponse {
                    if http.statusCode == 200 {
                        downloadedTempURL = tmp
                    } else {
                        try? fm.removeItem(at: tmp)
                    }
                }

                if downloadedTempURL == nil, canUseServerFallback, let fallbackURL = remoteURL {
                    var req = URLRequest(url: fallbackURL)
                    req.timeoutInterval = 120
                    let (tmp, resp) = try await URLSession.shared.download(for: req)
                    if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                        downloadedTempURL = tmp
                    } else {
                        try? fm.removeItem(at: tmp)
                    }
                }

                guard let tempURL = downloadedTempURL else { return nil }
                defer { try? fm.removeItem(at: tempURL) }

                guard let attrs = try? fm.attributesOfItem(atPath: tempURL.path),
                      let downloadedSize = (attrs[.size] as? NSNumber)?.int64Value,
                      downloadedSize > 0 else {
                    return nil
                }
                if expectedSize > 0 && downloadedSize != expectedSize {
                    return nil
                }
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.moveItem(at: tempURL, to: destURL)
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: destURL.path)
                return destURL
            } catch {
                return nil
            }
        }

        inFlight[item.id] = task
        let result = await task.value
        inFlight[item.id] = nil
        if result != nil {
            failedUntil.removeValue(forKey: item.id)
            enforceQuota()
        } else {
            failedUntil[item.id] = Date().addingTimeInterval(900)
        }
        return result
    }

    private func enforceQuota() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct Entry {
            let url: URL
            let size: Int64
            let modDate: Date
        }

        var entries: [Entry] = []
        var totalBytes: Int64 = 0
        for fileURL in urls {
            guard let vals = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let size = vals.fileSize else { continue }
            let modDate = vals.contentModificationDate ?? .distantPast
            let byteSize = Int64(size)
            totalBytes += byteSize
            entries.append(Entry(url: fileURL, size: byteSize, modDate: modDate))
        }

        guard totalBytes > maxCacheBytes else { return }
        entries.sort { $0.modDate < $1.modDate }
        let cutoff = Date().addingTimeInterval(-180)
        for entry in entries {
            guard totalBytes > maxCacheBytes else { break }
            if entry.modDate > cutoff { continue }
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
            }
        }
    }
}
