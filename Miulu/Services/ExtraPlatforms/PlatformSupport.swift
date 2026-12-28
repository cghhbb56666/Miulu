import CryptoKit
import Foundation

/// Shared helpers for the extra platform services (Kugou / Qishui / Bodian / Kuwo).
/// These providers return loosely-typed JSON, so mapping goes through
/// dictionary accessors instead of strict Decodable models.
nonisolated enum PlatformJSON {
    static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    static func array(_ value: Any?) -> [Any]? {
        value as? [Any]
    }

    static func dictionaries(_ value: Any?) -> [[String: Any]] {
        (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let text as String:
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let text as String:
            return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    static func firstString(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = string(dict[key]) { return value }
        }
        return nil
    }

    static func firstInt(_ dict: [String: Any], _ keys: [String]) -> Int? {
        for key in keys {
            if let value = int(dict[key]) { return value }
        }
        return nil
    }

    /// Recursive search for the first value stored under any of `keys`.
    static func deepValue(_ value: Any?, keys: Set<String>) -> Any? {
        if let dict = value as? [String: Any] {
            for key in keys {
                if let found = dict[key], !(found is NSNull) { return found }
            }
            for child in dict.values {
                if let found = deepValue(child, keys: keys) { return found }
            }
        } else if let list = value as? [Any] {
            for child in list {
                if let found = deepValue(child, keys: keys) { return found }
            }
        }
        return nil
    }

    static func deepString(_ value: Any?, keys: Set<String>) -> String? {
        string(deepValue(value, keys: keys))
    }

    /// Longest array of dictionaries found under any of `keys`, searched recursively.
    static func deepDictionaries(_ value: Any?, keys: Set<String>) -> [[String: Any]] {
        var best: [[String: Any]] = []
        func visit(_ node: Any?) {
            if let dict = node as? [String: Any] {
                for (key, child) in dict {
                    if keys.contains(key) {
                        let rows = dictionaries(child)
                        if rows.count > best.count { best = rows }
                    }
                    visit(child)
                }
            } else if let list = node as? [Any] {
                for child in list { visit(child) }
            }
        }
        visit(value)
        return best
    }
}

nonisolated enum PlatformCrypto {
    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func randomHex(bytes: Int) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    static func randomString(length: Int, alphabet: String) -> String {
        let chars = Array(alphabet)
        return String((0..<length).map { _ in chars.randomElement()! })
    }
}

nonisolated enum PlatformHTTP {
    static func makeSession(timeout: TimeInterval = 18) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        return URLSession(configuration: configuration)
    }

    static func jsonObject(
        _ session: URLSession,
        _ request: URLRequest
    ) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw MusicServiceError.requestFailed("HTTP \(http.statusCode)")
        }
        return try parseJSONObject(data)
    }

    static func parseJSONObject(_ data: Data) throws -> [String: Any] {
        var text = String(decoding: data, as: UTF8.self)
        // Kugou tracker wraps JSON in HTML comment markers.
        if let start = text.range(of: "<!--KG_TAG_RES_START-->"),
           let end = text.range(of: "<!--KG_TAG_RES_END-->") {
            text = String(text[start.upperBound..<end.lowerBound])
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let jsonData = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: jsonData),
              let dict = object as? [String: Any] else {
            throw MusicServiceError.invalidResponse
        }
        return dict
    }

    static func url(_ base: String, query: [(String, String)]) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        return components.url
    }

    /// Range probe: a playable audio URL answers 200/206 with non-HTML bytes.
    static func probePlayable(_ session: URLSession, _ url: URL, userAgent: String) async -> Bool {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 6
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206,
              !data.isEmpty else {
            return false
        }
        let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        return !type.contains("text/html") && !type.contains("application/json")
    }
}
