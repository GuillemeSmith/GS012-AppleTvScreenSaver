import CryptoKit
import Foundation

actor VideoDiskCache {
    static let shared = VideoDiskCache()

    private let cacheDir: URL
    private let maxCacheBytes: Int64 = 1_500 * 1024 * 1024
    private let allowedVideoExtensions: Set<String> = ["mov", "mp4", "m4v", "webm", "mkv", "avi"]
    private var inFlight: [String: Task<URL?, Never>] = [:]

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

    func prefetch(item: MediaItem, remoteURL: URL) async -> URL? {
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

        let task = Task<URL?, Never>(priority: .utility) {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                var req = URLRequest(url: remoteURL)
                req.timeoutInterval = 120
                let (tempURL, resp) = try await URLSession.shared.download(for: req)
                defer { try? fm.removeItem(at: tempURL) }

                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                    return nil
                }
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
            enforceQuota()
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
