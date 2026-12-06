import CryptoKit
import Darwin
import Foundation
import Network

enum LANIPDetector {
    static func detectIPv4() -> String {
        let interfaces = activeIPv4Interfaces()
        if let preferred = interfaces.first(where: { $0.name == "en0" || $0.name == "en1" }) {
            return preferred.ip
        }
        return interfaces.first?.ip ?? "127.0.0.1"
    }

    static func detectAllIPv4() -> Set<String> {
        Set(activeIPv4Interfaces().map { $0.ip })
    }

    private static func activeIPv4Interfaces() -> [(name: String, ip: String)] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return []
        }
        defer { freeifaddrs(ifaddr) }

        var results: [(name: String, ip: String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                        let name = String(cString: interface.ifa_name)
                        results.append((name: name, ip: ip))
                    }
                }
            }
            ptr = interface.ifa_next
        }
        return results
    }
}

private struct MasterAuthConfig: Codable {
    var isConfigured: Bool = false
    var pinSalt: String = ""
    var pinHash: String = ""
    var sessionSecret: String = ""
    var allowGuestUpload: Bool = false
}

private enum MasterAuthResult {
    case success(String)
    case failure(String)
}

private final class MasterAuthManager {
    static let cookieName = "atv_session"
    private static let keychainAccount = "master_auth_v1"
    private static let legacyDefaultsKey = "souvenirs_web_pin_v1"
    private static let sessionTTLSec: TimeInterval = 24 * 3600
    private static let rateLimitWindowSec: TimeInterval = 300
    private static let maxFailuresInWindow = 5

    private let lock = NSLock()
    private var config: MasterAuthConfig
    private var setupCode: String?
    private var failures: [String: [Date]] = [:]

    init() {
        UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
        if let data = KeychainStore.load(account: Self.keychainAccount),
           var decoded = try? JSONDecoder().decode(MasterAuthConfig.self, from: data) {
            if decoded.sessionSecret.isEmpty {
                decoded.sessionSecret = SecurityCrypto.randomHex(32)
            }
            self.config = decoded
        } else {
            self.config = MasterAuthConfig(sessionSecret: SecurityCrypto.randomHex(32))
        }
        if !self.config.isConfigured || self.config.pinHash.isEmpty || self.config.pinSalt.isEmpty {
            self.config.isConfigured = false
            self.setupCode = SecurityCrypto.randomSixDigitCode()
        } else {
            self.setupCode = nil
        }
        persistLocked()
    }

    private func persistLocked() {
        if let data = try? JSONEncoder().encode(config) {
            _ = KeychainStore.save(data, account: Self.keychainAccount)
        }
    }

    var isConfigured: Bool {
        lock.lock()
        defer { lock.unlock() }
        return config.isConfigured && !config.pinHash.isEmpty && !config.pinSalt.isEmpty
    }

    var currentSetupCode: String? {
        lock.lock()
        defer { lock.unlock() }
        return config.isConfigured ? nil : setupCode
    }

    var allowGuestUpload: Bool {
        lock.lock()
        defer { lock.unlock() }
        return config.allowGuestUpload
    }

    func setAllowGuestUpload(_ enabled: Bool) {
        lock.lock()
        config.allowGuestUpload = enabled
        persistLocked()
        lock.unlock()
    }

    func setupMaster(code: String, newPassword: String) -> MasterAuthResult {
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
        let trimmedPass = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.lock()
        defer { lock.unlock() }

        guard !config.isConfigured, let expectedCode = setupCode else {
            return .failure("L'accès Maître est déjà configuré.")
        }
        guard SecurityCrypto.constantTimeEqual(normalizedCode, expectedCode) else {
            return .failure("Code d'activation Apple TV invalide.")
        }
        guard (6...64).contains(trimmedPass.count) else {
            return .failure("Le mot de passe Maître doit contenir entre 6 et 64 caractères.")
        }
        let salt = SecurityCrypto.randomHex(16)
        guard let hash = SecurityCrypto.pbkdf2Hex(password: trimmedPass, saltHex: salt) else {
            return .failure("Erreur cryptographique interne.")
        }

        config.isConfigured = true
        config.pinSalt = salt
        config.pinHash = hash
        config.sessionSecret = SecurityCrypto.randomHex(32)
        setupCode = nil
        persistLocked()

        return .success(createSessionTokenLocked())
    }

    func verifyMasterPassword(_ password: String) -> Bool {
        lock.lock()
        let configured = config.isConfigured
        let salt = config.pinSalt
        let expected = config.pinHash
        lock.unlock()
        guard configured, !salt.isEmpty, !expected.isEmpty else { return false }
        guard let candidate = SecurityCrypto.pbkdf2Hex(password: password, saltHex: salt) else { return false }
        return SecurityCrypto.constantTimeEqual(candidate, expected)
    }

    func changeMasterPassword(current: String, newPassword: String) -> MasterAuthResult {
        let trimmedNew = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (6...64).contains(trimmedNew.count) else {
            return .failure("Le nouveau mot de passe Maître doit contenir entre 6 et 64 caractères.")
        }
        guard verifyMasterPassword(current) else {
            return .failure("Mot de passe Maître actuel incorrect.")
        }
        let salt = SecurityCrypto.randomHex(16)
        guard let hash = SecurityCrypto.pbkdf2Hex(password: trimmedNew, saltHex: salt) else {
            return .failure("Erreur cryptographique interne.")
        }

        lock.lock()
        config.isConfigured = true
        config.pinSalt = salt
        config.pinHash = hash
        config.sessionSecret = SecurityCrypto.randomHex(32)
        persistLocked()
        let token = createSessionTokenLocked()
        lock.unlock()
        return .success(token)
    }

    func revokeAllSessions() -> String {
        lock.lock()
        config.sessionSecret = SecurityCrypto.randomHex(32)
        persistLocked()
        let token = createSessionTokenLocked()
        lock.unlock()
        return token
    }

    func resetMasterAccess() -> String {
        lock.lock()
        config.isConfigured = false
        config.pinSalt = ""
        config.pinHash = ""
        config.sessionSecret = SecurityCrypto.randomHex(32)
        let newCode = SecurityCrypto.randomSixDigitCode()
        setupCode = newCode
        persistLocked()
        lock.unlock()
        return newCode
    }

    func isRateLimited(ip: String) -> Bool {
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        let recent = (failures[ip] ?? []).filter { now.timeIntervalSince($0) < Self.rateLimitWindowSec }
        failures[ip] = recent.isEmpty ? nil : recent
        return recent.count >= Self.maxFailuresInWindow
    }

    func recordFailure(ip: String) {
        let now = Date()
        lock.lock()
        var recent = (failures[ip] ?? []).filter { now.timeIntervalSince($0) < Self.rateLimitWindowSec }
        recent.append(now)
        failures[ip] = recent
        lock.unlock()
    }

    func clearFailures(ip: String) {
        lock.lock()
        failures.removeValue(forKey: ip)
        lock.unlock()
    }

    func createSessionToken() -> String {
        lock.lock()
        defer { lock.unlock() }
        return createSessionTokenLocked()
    }

    private func createSessionTokenLocked() -> String {
        let exp = Int(Date().timeIntervalSince1970 + Self.sessionTTLSec)
        let sig = SecurityCrypto.hmacSHA256Hex(message: "\(exp)", secret: config.sessionSecret)
        return "\(exp).\(sig)"
    }

    func isMasterAuthenticated(cookieHeader: String?) -> Bool {
        guard isConfigured else { return false }
        guard let cookieHeader, !cookieHeader.isEmpty else { return false }
        let pairs = cookieHeader.split(separator: ";")
        for pair in pairs {
            let parts = pair.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 2 && parts[0] == Self.cookieName {
                return verifySessionToken(parts[1])
            }
        }
        return false
    }

    private func verifySessionToken(_ token: String) -> Bool {
        let comps = token.split(separator: ".", maxSplits: 1)
        guard comps.count == 2, let exp = Int(comps[0]) else { return false }
        guard Double(exp) >= Date().timeIntervalSince1970 else { return false }
        lock.lock()
        let secret = config.sessionSecret
        lock.unlock()
        let expected = SecurityCrypto.hmacSHA256Hex(message: String(comps[0]), secret: secret)
        return SecurityCrypto.constantTimeEqual(String(comps[1]), expected)
    }
}

private final class DriveStreamProxy: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let connection: NWConnection
    private let fallbackMimeType: String
    private let expectedSize: Int64
    private let etag: String
    private let rangeHeader: String?
    private let onComplete: () -> Void

    private let cond = NSCondition()
    private var pendingSends = 0
    private var isCancelled = false
    private var sentHeaders = false
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?

    init(
        connection: NWConnection,
        item: MediaItem,
        rangeHeader: String?,
        onComplete: @escaping () -> Void
    ) {
        self.connection = connection
        self.fallbackMimeType = item.mime_type
        self.expectedSize = item.size
        self.etag = "\"\(item.id)\""
        self.rangeHeader = rangeHeader
        self.onComplete = onComplete
        super.init()
    }

    func start(token: String, itemId: String) {
        guard let url = DirectDriveSession.directDriveMediaURL(fileId: itemId) else {
            sendSimpleError(404, "Not found")
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let rangeHeader, !rangeHeader.isEmpty {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        self.session = sess

        let task = sess.dataTask(with: req)
        self.dataTask = task
        task.resume()
    }

    func cancel() {
        cond.lock()
        let already = isCancelled
        isCancelled = true
        cond.broadcast()
        cond.unlock()
        if !already {
            dataTask?.cancel()
            session?.invalidateAndCancel()
        }
    }

    private func sendSimpleError(_ code: Int, _ text: String) {
        let body = Data(text.utf8)
        let header = "HTTP/1.1 \(code) \(HTTPStatusHelper.reason(code))\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(body)
        connection.send(content: full, completion: .contentProcessed { [weak self] _ in
            self?.finishProxy()
        })
    }

    private func finishProxy() {
        session?.finishTasksAndInvalidate()
        session = nil
        dataTask = nil
        onComplete()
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

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            sendSimpleError(502, "Bad Gateway")
            return
        }
        if http.statusCode == 404 {
            completionHandler(.cancel)
            sendSimpleError(404, "Not found")
            return
        }

        let rawCT = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
            .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let resolvedCT: String
        if rawCT.isEmpty || rawCT == "application/octet-stream" || rawCT == "binary/octet-stream"
            || (!rawCT.hasPrefix("video/") && !rawCT.hasPrefix("image/")) {
            resolvedCT = fallbackMimeType
        } else {
            resolvedCT = http.value(forHTTPHeaderField: "Content-Type") ?? fallbackMimeType
        }

        var hdr = "HTTP/1.1 \(http.statusCode) \(HTTPStatusHelper.reason(http.statusCode))\r\n"
        hdr += "Content-Type: \(resolvedCT)\r\n"
        hdr += "Accept-Ranges: bytes\r\n"
        hdr += "ETag: \(etag)\r\n"
        hdr += "Cache-Control: private, max-age=86400\r\n"
        if let cr = http.value(forHTTPHeaderField: "Content-Range"), !cr.isEmpty {
            hdr += "Content-Range: \(cr)\r\n"
        }
        if let cl = http.value(forHTTPHeaderField: "Content-Length"), !cl.isEmpty {
            hdr += "Content-Length: \(cl)\r\n"
        } else if http.statusCode == 200 && expectedSize > 0 {
            hdr += "Content-Length: \(expectedSize)\r\n"
        }
        hdr += "Connection: close\r\n\r\n"

        sentHeaders = true
        cond.lock()
        pendingSends += 1
        cond.unlock()
        connection.send(content: Data(hdr.utf8), completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.cond.lock()
            self.pendingSends = max(0, self.pendingSends - 1)
            if err != nil { self.isCancelled = true }
            self.cond.broadcast()
            self.cond.unlock()
            if err != nil {
                dataTask.cancel()
            }
        })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        cond.lock()
        while pendingSends >= 8 && !isCancelled {
            cond.wait()
        }
        let aborted = isCancelled
        if !aborted {
            pendingSends += 1
        }
        cond.unlock()

        if aborted {
            dataTask.cancel()
            return
        }

        connection.send(content: data, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.cond.lock()
            self.pendingSends = max(0, self.pendingSends - 1)
            if err != nil { self.isCancelled = true }
            self.cond.broadcast()
            self.cond.unlock()
            if err != nil {
                dataTask.cancel()
            }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if !sentHeaders {
            sendSimpleError(error == nil ? 404 : 502, error?.localizedDescription ?? "Stream error")
            return
        }
        cond.lock()
        while pendingSends > 0 && !isCancelled {
            cond.wait(until: Date().addingTimeInterval(2.0))
            if pendingSends > 0 && isCancelled { break }
        }
        cond.unlock()
        finishProxy()
    }
}

private enum HTTPStatusHelper {
    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 411: return "Length Required"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 502: return "Bad Gateway"
        default: return "Internal Server Error"
        }
    }
}

final class LocalWebServer {
    static let shared = LocalWebServer()

    let port: UInt16 = 8090
    private let queue = DispatchQueue(label: "com.guillemesmith.appletvsouvenirs.webserver", qos: .userInitiated)
    private var listener: NWListener?
    private var shouldBeRunning = false
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private let masterAuth = MasterAuthManager()
    private let loopbackToken = SecurityCrypto.randomHex(32)
    private var activeProxies: [ObjectIdentifier: DriveStreamProxy] = [:]
    private let proxyLock = NSLock()

    @MainActor var settingsProvider: (@MainActor () -> SlideshowSettings)?
    @MainActor var onSettingsUpdated: (@MainActor (SlideshowSettings) -> Void)?
    @MainActor var onLibraryChanged: (@MainActor () -> Void)?
    @MainActor var onDriveConnectionChanged: (@MainActor (DriveStatusSnapshot) -> Void)?
    @MainActor var onSecurityStateChanged: (@MainActor () -> Void)?
    @MainActor var onServerStateChanged: (@MainActor (_ isReady: Bool, _ errorDetail: String?) -> Void)?

    var isMasterConfigured: Bool {
        masterAuth.isConfigured
    }

    var masterSetupCode: String? {
        masterAuth.currentSetupCode
    }

    @discardableResult
    func resetMasterAccess() -> String {
        let code = masterAuth.resetMasterAccess()
        Task { @MainActor in
            self.onSecurityStateChanged?()
        }
        return code
    }

    var lanURL: String {
        "http://\(LANIPDetector.detectIPv4()):\(port)"
    }

    var loopbackBaseURL: String {
        "http://127.0.0.1:\(port)"
    }

    func loopbackMediaURL(for item: MediaItem) -> URL? {
        let encodedId = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
        let encodedName = item.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.name
        return URL(string: "\(loopbackBaseURL)/media/\(encodedId)/\(encodedName)?lt=\(loopbackToken)")
    }

    private func notifyServerState(ready: Bool, errorDetail: String? = nil) {
        Task { @MainActor in
            self.onServerStateChanged?(ready, errorDetail)
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldBeRunning = true
            guard self.listener == nil else { return }
            self.startListenerOnQueue()
        }
    }

    private func startListenerOnQueue() {
        guard shouldBeRunning, listener == nil else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            notifyServerState(ready: false, errorDetail: "Invalid port \(port)")
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        do {
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleNewConnection(conn)
            }
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self else { return }
                switch state {
                case .setup:
                    self.notifyServerState(ready: false, errorDetail: nil)
                case .ready:
                    self.notifyServerState(ready: true, errorDetail: nil)
                case .waiting(let err):
                    self.notifyServerState(ready: false, errorDetail: err.localizedDescription)
                case .failed(let err):
                    self.notifyServerState(ready: false, errorDetail: err.localizedDescription)
                    if let newListener, self.listener === newListener {
                        self.listener = nil
                    }
                    newListener?.cancel()
                    if self.shouldBeRunning {
                        self.queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            guard let self, self.shouldBeRunning, self.listener == nil else { return }
                            self.startListenerOnQueue()
                        }
                    }
                case .cancelled:
                    if let newListener, self.listener === newListener {
                        self.listener = nil
                    }
                    if self.shouldBeRunning {
                        self.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                            guard let self, self.shouldBeRunning, self.listener == nil else { return }
                            self.startListenerOnQueue()
                        }
                    } else {
                        self.notifyServerState(ready: false, errorDetail: nil)
                    }
                @unknown default:
                    break
                }
            }
            self.listener = newListener
            newListener.start(queue: queue)
        } catch {
            listener = nil
            notifyServerState(ready: false, errorDetail: error.localizedDescription)
            if shouldBeRunning {
                queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, self.shouldBeRunning, self.listener == nil else { return }
                    self.startListenerOnQueue()
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldBeRunning = false
            let conns = Array(self.activeConnections.values)
            self.activeConnections.removeAll()
            for conn in conns {
                conn.cancel()
            }
            self.proxyLock.lock()
            let proxies = Array(self.activeProxies.values)
            self.activeProxies.removeAll()
            self.proxyLock.unlock()
            for proxy in proxies {
                proxy.cancel()
            }
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func handleNewConnection(_ conn: NWConnection) {
        let connKey = ObjectIdentifier(conn)
        let clientIP = Self.extractIPString(from: conn.endpoint)
        guard Self.isLocalNetworkEndpoint(conn.endpoint) else {
            conn.start(queue: queue)
            let body = Data(#"{"error":"Accès refusé : réseau local uniquement."}"#.utf8)
            sendRawResponse(conn: conn, status: 403, contentType: "application/json; charset=utf-8", body: body)
            return
        }

        activeConnections[connKey] = conn
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.activeConnections.removeValue(forKey: connKey)
                self?.cancelProxies(for: conn)
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveHeaders(conn: conn, clientIP: clientIP, buffer: Data())
    }

    private func cancelProxies(for conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        proxyLock.lock()
        let proxy = activeProxies.removeValue(forKey: key)
        proxyLock.unlock()
        proxy?.cancel()
    }

    private func receiveHeaders(conn: NWConnection, clientIP: String, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data {
                acc.append(data)
            }

            let separator = Data("\r\n\r\n".utf8)
            if let range = acc.range(of: separator) {
                let headerData = acc.subdata(in: 0..<range.lowerBound)
                let leftover = acc.subdata(in: range.upperBound..<acc.count)
                self.parseAndHandleRequest(conn: conn, clientIP: clientIP, headerData: headerData, leftover: leftover)
                return
            }

            if acc.count > 65536 {
                self.sendError(conn: conn, status: 400, message: "Headers too large")
                return
            }
            if isComplete {
                conn.cancel()
                return
            }
            self.receiveHeaders(conn: conn, clientIP: clientIP, buffer: acc)
        }
    }

    private func parseAndHandleRequest(conn: NWConnection, clientIP: String, headerData: Data, leftover: Data) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendError(conn: conn, status: 400, message: "Invalid HTTP headers")
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendError(conn: conn, status: 400, message: "Empty request")
            return
        }
        let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard reqParts.count >= 2 else {
            sendError(conn: conn, status: 400, message: "Malformed request line")
            return
        }

        let method = String(reqParts[0]).uppercased()
        let rawTarget = String(reqParts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        let contentLength = Int64(headers["content-length"] ?? "0") ?? 0
        let urlComps = URLComponents(string: "http://localhost\(rawTarget)")
        let path = urlComps?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in urlComps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        guard validateHostHeader(headers) else {
            sendError(conn: conn, status: 403, message: "Forbidden host")
            return
        }

        if method == "PUT" && path == "/api/upload" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: false) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            let isMaster = masterAuth.isMasterAuthenticated(cookieHeader: headers["cookie"])
            guard isMaster || masterAuth.allowGuestUpload else {
                sendJSON(conn: conn, status: 401, payload: ["error": "Accès Maître requis.", "auth_required": true])
                return
            }
            let maxUploadBytes: Int64 = 10 * 1024 * 1024 * 1024
            if contentLength <= 0 {
                sendJSON(conn: conn, status: 411, payload: ["error": "En-tête Content-Length requis."])
                return
            }
            if contentLength > maxUploadBytes {
                sendJSON(conn: conn, status: 400, payload: ["error": "Fichier trop volumineux."])
                return
            }
            streamUploadBodyToTempFile(
                conn: conn,
                clientIP: clientIP,
                headers: headers,
                query: query,
                contentLength: contentLength,
                leftover: leftover,
                isMaster: isMaster
            )
            return
        }

        let maxBodyBytes: Int64 = 1024 * 1024
        if contentLength < 0 || contentLength > maxBodyBytes {
            sendJSON(conn: conn, status: 400, payload: ["error": "Corps de requête invalide ou trop volumineux."])
            return
        }

        if contentLength == 0 || Int64(leftover.count) >= contentLength {
            let body = contentLength > 0 ? leftover.prefix(Int(contentLength)) : Data()
            routeRequest(
                conn: conn,
                clientIP: clientIP,
                method: method,
                path: path,
                query: query,
                headers: headers,
                body: Data(body)
            )
            return
        }

        readMemoryBody(
            conn: conn,
            clientIP: clientIP,
            method: method,
            path: path,
            query: query,
            headers: headers,
            targetLength: Int(contentLength),
            buffer: leftover
        )
    }

    private func readMemoryBody(
        conn: NWConnection,
        clientIP: String,
        method: String,
        path: String,
        query: [String: String],
        headers: [String: String],
        targetLength: Int,
        buffer: Data
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }
            if acc.count >= targetLength {
                let body = acc.prefix(targetLength)
                self.routeRequest(
                    conn: conn,
                    clientIP: clientIP,
                    method: method,
                    path: path,
                    query: query,
                    headers: headers,
                    body: Data(body)
                )
                return
            }
            if isComplete {
                self.sendJSON(conn: conn, status: 400, payload: ["error": "Connexion interrompue."])
                return
            }
            self.readMemoryBody(
                conn: conn,
                clientIP: clientIP,
                method: method,
                path: path,
                query: query,
                headers: headers,
                targetLength: targetLength,
                buffer: acc
            )
        }
    }

    private func streamUploadBodyToTempFile(
        conn: NWConnection,
        clientIP: String,
        headers: [String: String],
        query: [String: String],
        contentLength: Int64,
        leftover: Data,
        isMaster: Bool
    ) {
        guard isMaster || masterAuth.allowGuestUpload else {
            sendJSON(conn: conn, status: 401, payload: ["error": "Accès Maître requis.", "auth_required": true])
            return
        }

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let uploadDir = caches.appendingPathComponent("SouvenirsUploads", isDirectory: true)
        try? FileManager.default.createDirectory(at: uploadDir, withIntermediateDirectories: true)
        let tempURL = uploadDir.appendingPathComponent("\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)

        guard let handle = try? FileHandle(forWritingTo: tempURL) else {
            sendJSON(conn: conn, status: 500, payload: ["error": "Impossible de préparer le fichier temporaire."])
            return
        }

        var written: Int64 = 0
        if !leftover.isEmpty {
            let chunk = leftover.prefix(Int(min(Int64(leftover.count), contentLength)))
            do {
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                sendJSON(conn: conn, status: 500, payload: ["error": error.localizedDescription])
                return
            }
        }

        if written >= contentLength {
            try? handle.close()
            finalizeUpload(conn: conn, tempURL: tempURL, headers: headers, query: query, contentLength: contentLength, isMaster: isMaster)
            return
        }

        receiveUploadChunks(
            conn: conn,
            handle: handle,
            tempURL: tempURL,
            headers: headers,
            query: query,
            contentLength: contentLength,
            written: written,
            isMaster: isMaster
        )
    }

    private func receiveUploadChunks(
        conn: NWConnection,
        handle: FileHandle,
        tempURL: URL,
        headers: [String: String],
        query: [String: String],
        contentLength: Int64,
        written: Int64,
        isMaster: Bool
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
            guard let self else {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                return
            }
            if error != nil {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                conn.cancel()
                return
            }
            var totalWritten = written
            if let data, !data.isEmpty {
                let remaining = contentLength - totalWritten
                let slice = data.prefix(Int(min(Int64(data.count), remaining)))
                do {
                    try handle.write(contentsOf: slice)
                    totalWritten += Int64(slice.count)
                } catch {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: tempURL)
                    self.sendJSON(conn: conn, status: 500, payload: ["error": error.localizedDescription])
                    return
                }
            }
            if totalWritten >= contentLength {
                try? handle.close()
                self.finalizeUpload(conn: conn, tempURL: tempURL, headers: headers, query: query, contentLength: contentLength, isMaster: isMaster)
                return
            }
            if isComplete {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                self.sendJSON(conn: conn, status: 400, payload: ["error": "Transfert interrompu."])
                return
            }
            self.receiveUploadChunks(
                conn: conn,
                handle: handle,
                tempURL: tempURL,
                headers: headers,
                query: query,
                contentLength: contentLength,
                written: totalWritten,
                isMaster: isMaster
            )
        }
    }

    private func finalizeUpload(
        conn: NWConnection,
        tempURL: URL,
        headers: [String: String],
        query: [String: String],
        contentLength: Int64,
        isMaster: Bool
    ) {
        let filename = query["name"].flatMap { $0.isEmpty ? nil : $0 } ?? "media_\(Int(Date().timeIntervalSince1970)).jpg"
        let mimeType = headers["content-type"]
        Task {
            defer { try? FileManager.default.removeItem(at: tempURL) }
            do {
                let connected = await GoogleDriveClient.shared.isConnected()
                guard connected else {
                    self.sendJSON(conn: conn, status: 400, payload: ["error": "Google Drive non connecté."])
                    return
                }
                let item = try await GoogleDriveClient.shared.uploadFile(
                    fileName: filename,
                    mimeType: mimeType,
                    fileURL: tempURL,
                    contentLength: contentLength
                )
                if isMaster {
                    let itemDict: [String: Any] = [
                        "id": item.id,
                        "name": item.name,
                        "kind": item.kind,
                        "mime_type": item.mime_type,
                        "size": item.size,
                        "mtime": item.mtime,
                    ]
                    self.sendJSON(conn: conn, status: 201, payload: ["ok": true, "item": itemDict])
                } else {
                    self.sendJSON(conn: conn, status: 201, payload: ["ok": true])
                }
                await MainActor.run {
                    self.onLibraryChanged?()
                }
            } catch {
                self.sendJSON(conn: conn, status: 400, payload: ["error": error.localizedDescription])
            }
        }
    }

    // MARK: - Routing

    private func routeRequest(
        conn: NWConnection,
        clientIP: String,
        method: String,
        path: String,
        query: [String: String],
        headers: [String: String],
        body: Data
    ) {
        let isHead = (method == "HEAD")

        if (method == "GET" || isHead) && path == "/" {
            sendRawResponse(
                conn: conn,
                status: 200,
                contentType: "text/html; charset=utf-8",
                body: Data(WebUIResources.indexHTML.utf8),
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "Content-Security-Policy": "default-src 'self'; img-src 'self' data: blob:; media-src 'self' blob:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; frame-ancestors 'none'",
                ],
                headOnly: isHead
            )
            return
        }

        if (method == "GET" || isHead) && path == "/api/status" {
            Task {
                let st = await self.buildStatusPayload(headers: headers)
                self.sendJSON(conn: conn, status: 200, payload: st)
            }
            return
        }

        if (method == "GET" || isHead) && path == "/api/media" {
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let forceRefresh = (query["refresh"] == "1" || query["refresh"] == "true")
            Task {
                let connected = await GoogleDriveClient.shared.isConnected()
                if !connected {
                    self.sendJSON(conn: conn, status: 200, payload: [
                        "items": [[String: Any]](),
                        "total_count": 0,
                        "total_size": 0,
                        "gdrive_connected": false,
                    ])
                    return
                }
                do {
                    let items = try await GoogleDriveClient.shared.listItems(forceRefresh: forceRefresh)
                    let encodedItems = items.map { item -> [String: Any] in
                        var dict: [String: Any] = [
                            "id": item.id,
                            "name": item.name,
                            "kind": item.kind,
                            "mime_type": item.mime_type,
                            "size": item.size,
                            "mtime": item.mtime,
                        ]
                        if let w = item.width { dict["width"] = w }
                        if let h = item.height { dict["height"] = h }
                        if let o = item.orientation { dict["orientation"] = o }
                        return dict
                    }
                    let totalSize = items.reduce(Int64(0)) { $0 + $1.size }
                    self.sendJSON(conn: conn, status: 200, payload: [
                        "items": encodedItems,
                        "total_count": items.count,
                        "total_size": totalSize,
                        "gdrive_connected": true,
                    ])
                } catch {
                    self.sendJSON(conn: conn, status: 502, payload: ["error": error.localizedDescription])
                }
            }
            return
        }

        if (method == "GET" || isHead) && path.hasPrefix("/api/thumb/") {
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let rest = String(path.dropFirst("/api/thumb/".count))
            let rawId = rest.split(separator: "/").first.map(String.init) ?? ""
            let itemId = rawId.removingPercentEncoding ?? rawId
            let reqSize = max(220, min(2160, Int(query["size"] ?? "480") ?? 480))
            Task {
                if let (data, mime) = await GoogleDriveClient.shared.fetchThumbnail(itemId: itemId, size: reqSize) {
                    self.sendRawResponse(
                        conn: conn,
                        status: 200,
                        contentType: mime,
                        body: data,
                        extraHeaders: ["Cache-Control": "private, no-store"],
                        headOnly: isHead
                    )
                } else {
                    self.sendError(conn: conn, status: 404, message: "No thumbnail", headOnly: isHead)
                }
            }
            return
        }

        if (method == "GET" || isHead) && path.hasPrefix("/media/") {
            let isMaster = masterAuth.isMasterAuthenticated(cookieHeader: headers["cookie"])
            let isValidLoopback = Self.isLoopbackEndpoint(conn.endpoint)
                && SecurityCrypto.constantTimeEqual(query["lt"] ?? "", loopbackToken)
            guard isMaster || isValidLoopback else {
                sendJSON(conn: conn, status: 401, payload: ["error": "Accès Maître requis.", "auth_required": true])
                return
            }

            let rest = String(path.dropFirst("/media/".count))
            let rawId = rest.split(separator: "/").first.map(String.init) ?? ""
            let itemId = rawId.removingPercentEncoding ?? rawId
            let rangeHdr = headers["range"]
            Task {
                guard let item = await GoogleDriveClient.shared.itemById(itemId),
                      let token = try? await GoogleDriveClient.shared.getValidAccessToken() else {
                    self.sendError(conn: conn, status: 404, message: "Not found", headOnly: isHead)
                    return
                }
                if isHead {
                    self.sendRawResponse(
                        conn: conn,
                        status: 200,
                        contentType: item.mime_type,
                        body: Data(),
                        extraHeaders: [
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(item.size)",
                            "ETag": "\"\(item.id)\"",
                            "Cache-Control": "private, no-store",
                        ],
                        headOnly: true
                    )
                    return
                }
                let key = ObjectIdentifier(conn)
                let proxy = DriveStreamProxy(connection: conn, item: item, rangeHeader: rangeHdr) { [weak self] in
                    self?.proxyLock.lock()
                    self?.activeProxies.removeValue(forKey: key)
                    self?.proxyLock.unlock()
                    conn.cancel()
                }
                self.proxyLock.lock()
                self.activeProxies[key] = proxy
                self.proxyLock.unlock()
                proxy.start(token: token, itemId: itemId)
            }
            return
        }

        if method == "GET" && path == "/api/settings" {
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            Task {
                let snap = await GoogleDriveClient.shared.statusSnapshot()
                let ss = await self.currentSlideshowSettings()
                self.sendJSON(conn: conn, status: 200, payload: [
                    "allow_guest_upload": self.masterAuth.allowGuestUpload,
                    "slideshow": [
                        "photo_duration_sec": ss.photo_duration_sec,
                        "shuffle": ss.shuffle,
                        "mute_videos": ss.mute_videos,
                        "show_clock": ss.show_clock,
                        "show_qr_on_tv": ss.show_qr_on_tv,
                        "layout_mode": ss.layout_mode,
                        "language": ss.language,
                    ],
                    "gdrive": [
                        "client_id": snap.clientId,
                        "has_client_secret": snap.hasClientSecret,
                        "folder_name": snap.folderName,
                        "folder_id": snap.folderId,
                        "folder_url": snap.folderURL,
                        "connected": snap.connected,
                        "scope_mode": snap.scopeMode,
                    ],
                ])
            }
            return
        }

        if method == "GET" && path == "/api/gdrive/callback" {
            let err = query["error"]
            let code = query["code"]
            let html = WebUIResources.oauthCallbackHTML(code: code, error: err)
            sendRawResponse(
                conn: conn,
                status: (err?.isEmpty == false) ? 400 : 200,
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8),
                extraHeaders: [
                    "Cache-Control": "no-store",
                    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'",
                ]
            )
            return
        }

        if method == "POST" && path == "/api/auth/setup-master" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: true) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            if masterAuth.isRateLimited(ip: clientIP) {
                sendJSON(conn: conn, status: 429, payload: ["error": "Trop de tentatives. Réessayez dans 5 minutes."])
                return
            }
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let setupCode = (obj["setup_code"] as? String) ?? ""
            let newPin = (obj["new_pin"] as? String) ?? ""
            let result = masterAuth.setupMaster(code: setupCode, newPassword: newPin)
            switch result {
            case .success(let token):
                masterAuth.clearFailures(ip: clientIP)
                let cookie = "\(MasterAuthManager.cookieName)=\(token); HttpOnly; SameSite=Strict; Path=/; Max-Age=86400"
                Task { @MainActor in
                    self.onSecurityStateChanged?()
                }
                sendJSON(
                    conn: conn,
                    status: 200,
                    payload: ["ok": true, "authenticated": true, "master_configured": true],
                    extraHeaders: ["Set-Cookie": cookie]
                )
            case .failure(let msg):
                masterAuth.recordFailure(ip: clientIP)
                Task {
                    try? await Task.sleep(nanoseconds: 750_000_000)
                    self.sendJSON(conn: conn, status: 401, payload: ["error": msg])
                }
            }
            return
        }

        if method == "POST" && path == "/api/auth/login" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: true) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            if masterAuth.isRateLimited(ip: clientIP) {
                sendJSON(conn: conn, status: 429, payload: ["error": "Trop de tentatives. Réessayez dans 5 minutes."])
                return
            }
            guard masterAuth.isConfigured else {
                sendJSON(conn: conn, status: 400, payload: ["error": "Configurez d'abord le mot de passe Maître avec le code affiché sur l'Apple TV."])
                return
            }
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let pin = (obj["pin"] as? String) ?? ""
            guard masterAuth.verifyMasterPassword(pin) else {
                masterAuth.recordFailure(ip: clientIP)
                Task {
                    try? await Task.sleep(nanoseconds: 750_000_000)
                    self.sendJSON(conn: conn, status: 401, payload: ["error": "Mot de passe Maître incorrect."])
                }
                return
            }
            masterAuth.clearFailures(ip: clientIP)
            let token = masterAuth.createSessionToken()
            let cookie = "\(MasterAuthManager.cookieName)=\(token); HttpOnly; SameSite=Strict; Path=/; Max-Age=86400"
            sendJSON(conn: conn, status: 200, payload: ["authenticated": true], extraHeaders: ["Set-Cookie": cookie])
            return
        }

        if method == "POST" && path == "/api/auth/logout" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: false) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            let cookie = "\(MasterAuthManager.cookieName)=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0"
            sendJSON(conn: conn, status: 200, payload: ["authenticated": false], extraHeaders: ["Set-Cookie": cookie])
            return
        }

        if method == "POST" && path == "/api/auth/revoke-sessions" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: false) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let token = masterAuth.revokeAllSessions()
            let cookie = "\(MasterAuthManager.cookieName)=\(token); HttpOnly; SameSite=Strict; Path=/; Max-Age=86400"
            sendJSON(conn: conn, status: 200, payload: ["ok": true], extraHeaders: ["Set-Cookie": cookie])
            return
        }

        if method == "POST" && path == "/api/auth/set-pin" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: true) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let current = (obj["current_pin"] as? String) ?? ""
            let newPin = (obj["new_pin"] as? String) ?? ""
            switch masterAuth.changeMasterPassword(current: current, newPassword: newPin) {
            case .success(let token):
                let cookie = "\(MasterAuthManager.cookieName)=\(token); HttpOnly; SameSite=Strict; Path=/; Max-Age=86400"
                sendJSON(conn: conn, status: 200, payload: ["ok": true], extraHeaders: ["Set-Cookie": cookie])
            case .failure(let msg):
                sendJSON(conn: conn, status: 400, payload: ["error": msg])
            }
            return
        }

        if method == "POST" && path == "/api/settings" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: true) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            if let guestUpload = obj["allow_guest_upload"] as? Bool {
                masterAuth.setAllowGuestUpload(guestUpload)
            }
            Task {
                var current = await self.currentSlideshowSettings()
                if let incoming = obj["slideshow"] as? [String: Any] {
                    if let dur = incoming["photo_duration_sec"] as? NSNumber {
                        current.photo_duration_sec = max(2, min(120, dur.intValue))
                    }
                    if let shuf = incoming["shuffle"] as? Bool { current.shuffle = shuf }
                    if let mute = incoming["mute_videos"] as? Bool { current.mute_videos = mute }
                    if let clk = incoming["show_clock"] as? Bool { current.show_clock = clk }
                    if let qr = incoming["show_qr_on_tv"] as? Bool { current.show_qr_on_tv = qr }
                    if let layout = incoming["layout_mode"] as? String, layout == "mosaic" || layout == "single" {
                        current.layout_mode = layout
                    }
                    if let lang = incoming["language"] as? String, lang == "en" || lang == "fr" {
                        current.language = lang
                    }
                    await MainActor.run {
                        self.onSettingsUpdated?(current)
                    }
                }

                if let folderSpec = (obj["gdrive_folder"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !folderSpec.isEmpty {
                    let snap = await GoogleDriveClient.shared.statusSnapshot()
                    if snap.connected && folderSpec != snap.folderName && folderSpec != snap.folderId {
                        do {
                            let updatedSnap = try await GoogleDriveClient.shared.setFolder(folderSpec)
                            await MainActor.run {
                                self.onDriveConnectionChanged?(updatedSnap)
                            }
                        } catch {
                            self.sendJSON(conn: conn, status: 400, payload: ["error": error.localizedDescription])
                            return
                        }
                    }
                }

                let st = await self.buildStatusPayload(headers: headers)
                self.sendJSON(conn: conn, status: 200, payload: ["ok": true, "status": st])
            }
            return
        }

        if method == "POST" && (path == "/api/gdrive/auth-start" || path == "/api/gdrive/device-start") {
            guard validateSameOriginForMutation(headers: headers, requireJSON: true) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let clientId = (obj["client_id"] as? String) ?? ""
            let clientSecret = (obj["client_secret"] as? String) ?? ""
            let folderName = (obj["folder_name"] as? String) ?? "AppleTV-Souvenirs"
            let redirectURI = "http://localhost:\(port)/api/gdrive/callback"
            Task {
                do {
                    let result = try await GoogleDriveClient.shared.startAuth(
                        clientId: clientId,
                        clientSecret: clientSecret,
                        folderName: folderName,
                        redirectURI: redirectURI
                    )
                    self.sendJSON(conn: conn, status: 200, payload: [
                        "mode": "auth_code",
                        "auth_url": result.authURL,
                        "redirect_uri": result.redirectURI,
                    ])
                } catch {
                    self.sendJSON(conn: conn, status: 400, payload: ["error": error.localizedDescription])
                }
            }
            return
        }

        if method == "POST" && path == "/api/gdrive/exchange-code" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: true) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let code = (obj["code"] as? String) ?? ""
            let redirectURI = (obj["redirect_uri"] as? String) ?? "http://localhost:\(port)/api/gdrive/callback"
            Task {
                do {
                    let snap = try await GoogleDriveClient.shared.exchangeAuthCode(code, fallbackRedirectURI: redirectURI)
                    await MainActor.run {
                        self.onDriveConnectionChanged?(snap)
                    }
                    self.sendJSON(conn: conn, status: 200, payload: [
                        "status": "connected",
                        "folder_name": snap.folderName,
                        "folder_id": snap.folderId,
                        "folder_url": snap.folderURL,
                        "scope_mode": snap.scopeMode,
                    ])
                } catch {
                    self.sendJSON(conn: conn, status: 400, payload: ["error": error.localizedDescription])
                }
            }
            return
        }

        if method == "POST" && path == "/api/gdrive/disconnect" {
            guard validateSameOriginForMutation(headers: headers, requireJSON: false) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            Task {
                await GoogleDriveClient.shared.disconnect()
                let snap = await GoogleDriveClient.shared.statusSnapshot()
                await MainActor.run {
                    self.onDriveConnectionChanged?(snap)
                }
                self.sendJSON(conn: conn, status: 200, payload: ["ok": true])
            }
            return
        }

        if method == "DELETE" && path.hasPrefix("/api/media/") {
            guard validateSameOriginForMutation(headers: headers, requireJSON: false) else {
                sendJSON(conn: conn, status: 403, payload: ["error": "Origine de requête refusée."])
                return
            }
            guard requireMasterAuth(conn: conn, headers: headers) else { return }
            let rawId = String(path.dropFirst("/api/media/".count)).split(separator: "/").first.map(String.init) ?? ""
            let itemId = rawId.removingPercentEncoding ?? rawId
            Task {
                do {
                    let deleted = try await GoogleDriveClient.shared.deleteItem(itemId: itemId)
                    if deleted {
                        await MainActor.run {
                            self.onLibraryChanged?()
                        }
                        self.sendJSON(conn: conn, status: 200, payload: ["ok": true])
                    } else {
                        self.sendJSON(conn: conn, status: 404, payload: ["error": "Fichier introuvable."])
                    }
                } catch {
                    self.sendJSON(conn: conn, status: 500, payload: ["error": error.localizedDescription])
                }
            }
            return
        }

        sendJSON(conn: conn, status: 404, payload: ["error": "Route inconnue."])
    }

    // MARK: - Helpers

    private func requireMasterAuth(conn: NWConnection, headers: [String: String]) -> Bool {
        if masterAuth.isMasterAuthenticated(cookieHeader: headers["cookie"]) {
            return true
        }
        sendJSON(conn: conn, status: 401, payload: [
            "error": masterAuth.isConfigured ? "Accès Maître requis." : "Configuration Maître requise.",
            "auth_required": true,
            "master_configured": masterAuth.isConfigured,
        ])
        return false
    }

    private func isAllowedAuthorityHost(_ hostValue: String) -> Bool {
        let lower = hostValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }

        var allowedHosts: Set<String> = ["localhost", "127.0.0.1", "[::1]", "::1"]
        for ip in LANIPDetector.detectAllIPv4() {
            allowedHosts.insert(ip.lowercased())
        }

        if allowedHosts.contains(lower) { return true }
        for base in allowedHosts where lower == "\(base):\(port)" {
            return true
        }
        if lower.hasSuffix(".local") || lower.hasSuffix(".local:\(port)") {
            return true
        }
        return false
    }

    private func validateHostHeader(_ headers: [String: String]) -> Bool {
        guard let hostHdr = headers["host"], !hostHdr.isEmpty else { return false }
        return isAllowedAuthorityHost(hostHdr)
    }

    private func validateSameOriginForMutation(headers: [String: String], requireJSON: Bool) -> Bool {
        if let secFetch = headers["sec-fetch-site"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !secFetch.isEmpty,
           secFetch != "same-origin" && secFetch != "none" {
            return false
        }
        if let origin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !origin.isEmpty {
            guard let comps = URLComponents(string: origin),
                  comps.scheme?.lowercased() == "http",
                  let originHost = comps.host?.lowercased() else {
                return false
            }
            let effectivePort = comps.port ?? 80
            guard effectivePort == Int(port), isAllowedAuthorityHost(originHost) else {
                return false
            }
        }
        if requireJSON {
            let ct = (headers["content-type"] ?? "").lowercased()
            guard ct.contains("application/json") else {
                return false
            }
        }
        return true
    }

    private func currentSlideshowSettings() async -> SlideshowSettings {
        await MainActor.run {
            self.settingsProvider?() ?? SlideshowSettings()
        }
    }

    private func buildStatusPayload(headers: [String: String]) async -> [String: Any] {
        let snap = await GoogleDriveClient.shared.statusSnapshot()
        let isMaster = masterAuth.isMasterAuthenticated(cookieHeader: headers["cookie"])
        let configured = masterAuth.isConfigured
        let guestUpload = masterAuth.allowGuestUpload
        let ss = await currentSlideshowSettings()

        guard isMaster else {
            return [
                "master_configured": configured,
                "authenticated": false,
                "allow_guest_upload": guestUpload,
                "gdrive_connected": snap.connected,
                "language": ss.language,
            ]
        }

        let ip = LANIPDetector.detectIPv4()
        let lan = "http://\(ip):\(port)"
        return [
            "master_configured": configured,
            "authenticated": true,
            "allow_guest_upload": guestUpload,
            "language": ss.language,
            "lan_ip": ip,
            "port": Int(port),
            "lan_url": lan,
            "gdrive_connected": snap.connected,
            "gdrive_folder_name": snap.folderName,
            "gdrive_folder_id": snap.folderId,
            "gdrive_folder_url": snap.folderURL,
            "gdrive_scope_mode": snap.scopeMode,
            "gdrive_needs_reauth": snap.needsReauth,
            "gdrive_client_id": snap.clientId,
            "gdrive_has_client_secret": snap.hasClientSecret,
            "slideshow": [
                "photo_duration_sec": ss.photo_duration_sec,
                "shuffle": ss.shuffle,
                "mute_videos": ss.mute_videos,
                "show_clock": ss.show_clock,
                "show_qr_on_tv": ss.show_qr_on_tv,
                "layout_mode": ss.layout_mode,
                "language": ss.language,
            ],
        ]
    }

    private func sendJSON(
        conn: NWConnection,
        status: Int,
        payload: [String: Any],
        extraHeaders: [String: String] = [:]
    ) {
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
        var hdrs = ["Cache-Control": "no-store"]
        for (k, v) in extraHeaders { hdrs[k] = v }
        sendRawResponse(conn: conn, status: status, contentType: "application/json; charset=utf-8", body: data, extraHeaders: hdrs)
    }

    private func sendError(conn: NWConnection, status: Int, message: String, headOnly: Bool = false) {
        sendRawResponse(conn: conn, status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: headOnly)
    }

    private func sendRawResponse(
        conn: NWConnection,
        status: Int,
        contentType: String,
        body: Data,
        extraHeaders: [String: String] = [:],
        headOnly: Bool = false
    ) {
        var header = "HTTP/1.1 \(status) \(HTTPStatusHelper.reason(status))\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "X-Content-Type-Options: nosniff\r\n"
        header += "X-Frame-Options: DENY\r\n"
        header += "Referrer-Policy: no-referrer\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "Connection: close\r\n\r\n"

        var out = Data(header.utf8)
        if !headOnly && !body.isEmpty {
            out.append(body)
        }
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func isLoopbackEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let v4):
            let bytes = [UInt8](v4.rawValue)
            return bytes.count == 4 && bytes[0] == 127
        case .ipv6(let v6):
            let bytes = [UInt8](v6.rawValue)
            guard bytes.count == 16 else { return false }
            if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                return bytes[12] == 127
            }
            return false
        case .name(let name, _):
            let lower = name.lowercased()
            return lower == "localhost" || lower == "127.0.0.1"
        @unknown default:
            return false
        }
    }

    private static func extractIPString(from endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "" }
        switch host {
        case .ipv4(let v4):
            let bytes = [UInt8](v4.rawValue)
            guard bytes.count == 4 else { return "" }
            return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
        case .ipv6(let v6):
            return "\(v6)"
        case .name(let str, _):
            return str
        @unknown default:
            return ""
        }
    }

    private static func isLocalNetworkEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let v4):
            return isLocalIPv4([UInt8](v4.rawValue))
        case .ipv6(let v6):
            let bytes = [UInt8](v6.rawValue)
            guard bytes.count == 16 else { return false }
            // ::1 loopback
            if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            // fc00::/7 ULA
            if (bytes[0] & 0xFE) == 0xFC { return true }
            // fe80::/10 link-local
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
            // ::ffff:0:0/96 IPv4-mapped
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                return isLocalIPv4(Array(bytes[12..<16]))
            }
            return false
        case .name(let name, _):
            let lower = name.lowercased()
            return lower == "localhost" || lower == "127.0.0.1"
        @unknown default:
            return false
        }
    }

    private static func isLocalIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        if b[0] == 127 { return true }                       // 127.0.0.0/8 loopback
        if b[0] == 10 { return true }                        // 10.0.0.0/8 RFC1918
        if b[0] == 172 && (16...31).contains(b[1]) { return true } // 172.16.0.0/12
        if b[0] == 192 && b[1] == 168 { return true }        // 192.168.0.0/16
        if b[0] == 169 && b[1] == 254 { return true }        // 169.254.0.0/16 link-local
        return false
    }
}
