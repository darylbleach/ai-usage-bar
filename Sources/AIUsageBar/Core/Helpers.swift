import Foundation
import LocalAuthentication
import Security

/// Tolerant helpers for poking at JSON we don't fully control.
enum JSONValue {
    static func double(_ any: Any?) -> Double? {
        switch any {
        case let n as NSNumber: return n.doubleValue
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let s as String: return Double(s)
        default: return nil
        }
    }

    /// Accepts ISO-8601 strings (with or without fractional seconds) or epoch seconds/milliseconds.
    static func date(_ any: Any?) -> Date? {
        if let s = any as? String {
            if let d = isoFractional.date(from: s) ?? iso.date(from: s) { return d }
            // Some APIs send microseconds, which ISO8601DateFormatter rejects.
            let trimmed = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
            if let d = iso.date(from: trimmed) { return d }
            if let n = Double(s) { return epoch(n) }
            return nil
        }
        if let n = double(any) { return epoch(n) }
        return nil
    }

    /// Depth-first search for the first value stored under `key`.
    static func find(key: String, in any: Any) -> Any? {
        if let dict = any as? [String: Any] {
            if let v = dict[key] { return v }
            for v in dict.values {
                if let found = find(key: key, in: v) { return found }
            }
        } else if let array = any as? [Any] {
            for v in array {
                if let found = find(key: key, in: v) { return found }
            }
        }
        return nil
    }

    private static func epoch(_ n: Double) -> Date {
        Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n)
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

enum Keychain {
    /// Reads a generic password item. Reading another app's item (e.g. Claude Code's)
    /// makes macOS ask once — choose "Always Allow".
    static func genericPassword(service: String, account: String? = nil) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// Reads an item without asking for Touch ID or a password to unlock it.
    /// macOS can still show its "wants to use your confidential information" dialog
    /// for an item created by a different app or an earlier ad-hoc signed build.
    static func genericPasswordWithoutPrompt(service: String, account: String) -> Data? {
        let context = LAContext()
        context.interactionNotAllowed = true
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// Creates or replaces this app's own item.
    static func setGenericPassword(_ data: Data, service: String, account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    static func deleteGenericPassword(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum Shell {
    /// Runs a tool and returns its stdout and exit status. Stderr is discarded.
    static func run(_ path: String, _ args: [String]) -> (output: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return ("", -1) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: data, as: UTF8.self), process.terminationStatus)
    }
}

enum HTTP {
    static func check(_ response: URLResponse, _ data: Data, loginHint: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AdapterError.badResponse("No HTTP response")
        }
        switch http.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw AdapterError.needsLogin(loginHint)
        default:
            let body = String(data: data.prefix(160), encoding: .utf8) ?? ""
            throw AdapterError.badResponse("HTTP \(http.statusCode) \(body)")
        }
    }
}

enum JWT {
    /// Decodes a JWT's payload without verifying it (display purposes only).
    static func payload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
