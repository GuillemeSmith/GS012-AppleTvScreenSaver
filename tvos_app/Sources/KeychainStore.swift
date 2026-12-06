import CommonCrypto
import CryptoKit
import Foundation
import Security

enum KeychainStore {
    private static let service = "com.guillemesmith.appletvsouvenirs.secure"

    @discardableResult
    static func save(_ data: Data, account: String) -> Bool {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func load(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum SecurityCrypto {
    static func pbkdf2Hex(password: String, saltHex: String, iterations: UInt32 = 100_000) -> String? {
        let passwordData = Data(password.utf8)
        let saltData = dataFromHex(saltHex) ?? Data(saltHex.utf8)
        guard !passwordData.isEmpty, !saltData.isEmpty else { return nil }

        var derived = [UInt8](repeating: 0, count: 32)
        let status: Int32 = passwordData.withUnsafeBytes { pwdBuf in
            saltData.withUnsafeBytes { saltBuf in
                guard let pwdPtr = pwdBuf.bindMemory(to: Int8.self).baseAddress,
                      let saltPtr = saltBuf.bindMemory(to: UInt8.self).baseAddress else {
                    return Int32(kCCParamError)
                }
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwdPtr,
                    passwordData.count,
                    saltPtr,
                    saltData.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == Int32(kCCSuccess) else { return nil }
        return derived.map { String(format: "%02x", $0) }.joined()
    }

    static func hmacSHA256Hex(message: String, secret: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func randomHex(_ byteCount: Int) -> String {
        guard byteCount > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func randomSixDigitCode() -> String {
        var val: UInt32 = 0
        repeat {
            _ = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &val)
        } while val >= UInt32.max - (UInt32.max % 1_000_000)
        return String(format: "%06u", val % 1_000_000)
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    private static func dataFromHex(_ hex: String) -> Data? {
        let chars = Array(hex)
        guard chars.count >= 2, chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            let pair = String(chars[i...i + 1])
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            bytes.append(byte)
            i += 2
        }
        return Data(bytes)
    }
}
