import Foundation

/// Persisted CheatSlips lookup outcome stored in `.cheats-fetch.json` (never stores tokens or credentials).
package enum CheatSlipsStatus: String, Codable, Equatable, Sendable {
    case none = ""
    case fetched = "fetched"
    case availableNeedsToken = "available_needs_token"
    case tokenInvalid = "token_invalid"
    case rateLimited = "rate_limited"
    case notFound = "not_found"
    case networkError = "network_error"

    package init(rawStatus: String?) {
        let trimmed = (rawStatus ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "found" {
            self = .fetched
        } else {
            self = CheatSlipsStatus(rawValue: trimmed) ?? .none
        }
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = CheatSlipsStatus(rawStatus: raw)
    }
}

/// Structured result returned by `CheatSlipsClient.fetchCheats(...)`.
package enum CheatSlipsLookupResult: Equatable, Sendable {
    case found(entries: [CheatFetcher.ParsedSectionEntry], pageURL: URL)
    case availableNeedsToken(count: Int, pageURL: URL)
    case tokenInvalid(pageURL: URL?)
    case rateLimited(pageURL: URL?)
    case notFound
    case networkError(String)
}

/// Errors raised when exchanging email and password for a CheatSlips v1 API token.
/// Descriptions intentionally omit credentials and tokens.
package enum CheatSlipsLoginError: Error, LocalizedError, Equatable, Sendable {
    case emptyCredentials
    case invalidCredentials(String)
    case serverError(Int, String)
    case invalidResponse
    case networkError(String)

    package var errorDescription: String? {
        switch self {
        case .emptyCredentials:
            return "Email and password are required"
        case .invalidCredentials(let message):
            return message.isEmpty ? "Invalid email or password" : message
        case .serverError(let code, let message):
            return message.isEmpty ? "HTTP \(code)" : message
        case .invalidResponse:
            return "Server returned an unexpected response"
        case .networkError(let message):
            return message.isEmpty ? "Network error" : message
        }
    }
}

/// CheatSlips v1 REST API client (`https://www.cheatslips.com/api/v1/`).
package enum CheatSlipsClient {
    package static let apiBase = "https://www.cheatslips.com/api/v1"
    package static let allowedWebHost = "www.cheatslips.com"
    package static let fallbackWebURL = URL(string: "https://www.cheatslips.com/")!
    package static let registerWebURL = URL(string: "https://www.cheatslips.com/register")!
    package static let sourceName = "CheatSlips"

    /// Validates that a URL points strictly to `https://www.cheatslips.com/...` without userinfo,
    /// non-443 ports, backslashes, control characters, or `..` path traversal segments.
    package static func isAllowedWebURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              !raw.contains("\\"),
              raw.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            return false
        }
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == allowedWebHost,
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443 else {
            return false
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == allowedWebHost,
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443 else {
            return false
        }
        let rawPathSegments = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        let decodedPathSegments = components.path.split(separator: "/", omittingEmptySubsequences: false)
        if rawPathSegments.contains("..") || decodedPathSegments.contains("..") {
            return false
        }
        return true
    }

    /// Validates a CheatSlips game slug (`[A-Za-z0-9._-]+`, rejecting `.` and `..`) and returns the game page URL.
    package static func pageURL(forSlug rawSlug: String?) -> URL {
        guard let slug = sanitizedSlug(rawSlug),
              let url = URL(string: "https://www.cheatslips.com/game/\(slug)"),
              isAllowedWebURL(url) else {
            return fallbackWebURL
        }
        return url
    }

    package static func sanitizedSlug(_ rawSlug: String?) -> String? {
        guard let rawSlug else { return nil }
        let trimmed = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return nil }
        let valid = trimmed.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)      // 0-9
                || (v >= 0x41 && v <= 0x5A)      // A-Z
                || (v >= 0x61 && v <= 0x7A)      // a-z
                || v == 0x2E || v == 0x5F || v == 0x2D // . _ -
        }
        return valid ? trimmed : nil
    }

    /// One-time email + password login against `POST /api/v1/token`.
    /// Callers must never persist email or password, and must store the returned token only in `CheatSlipsTokenStore`.
    package static func loginForToken(
        email: String,
        password: String,
        transport: CheatFetchTransport = URLSessionCheatFetchTransport(),
        timeout: TimeInterval = CheatFetcher.requestTimeout
    ) async throws -> String {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty, !password.isEmpty else {
            throw CheatSlipsLoginError.emptyCredentials
        }
        guard let url = URL(string: "\(apiBase)/token") else {
            throw CheatSlipsLoginError.invalidResponse
        }
        let bodyData = try JSONSerialization.data(withJSONObject: [
            "email": trimmedEmail,
            "password": password,
        ])
        let response: (statusCode: Int, data: Data)
        do {
            response = try await transport.send(
                url: url,
                method: "POST",
                headers: [
                    "Content-Type": "application/json",
                    "Accept": "application/json",
                ],
                body: bodyData,
                timeout: timeout,
                maxBytes: 256 * 1024
            )
        } catch {
            throw CheatSlipsLoginError.networkError(error.localizedDescription)
        }

        if (200..<300).contains(response.statusCode) {
            guard let json = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any],
                  let token = (json["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else {
                throw CheatSlipsLoginError.invalidResponse
            }
            return token
        }

        let serverMessage = extractServerMessage(from: response.data)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw CheatSlipsLoginError.invalidCredentials(serverMessage)
        }
        throw CheatSlipsLoginError.serverError(response.statusCode, serverMessage)
    }

    /// Queries `GET /api/v1/cheats/<TID_UPPER>/<BID_UPPER>`.
    /// When `token` is non-empty, passes `X-API-TOKEN` and parses real Atmosphere cheat text,
    /// when `token` is nil or empty, probes anonymously and reports available cheat count and game page URL.
    package static func fetchCheats(
        titleID: String,
        buildID: String,
        token: String?,
        transport: CheatFetchTransport = URLSessionCheatFetchTransport(),
        timeout: TimeInterval = CheatFetcher.requestTimeout,
        maxBytes: Int = CheatFetcher.maxResponseBytes
    ) async -> CheatSlipsLookupResult {
        guard let tid16 = CheatFetcher.normalizedHex16(titleID),
              let bid16 = CheatFetcher.normalizedHex16(buildID, allow32: true),
              let url = URL(string: "\(apiBase)/cheats/\(tid16)/\(bid16)") else {
            return .notFound
        }

        let cleanedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasToken = !(cleanedToken?.isEmpty ?? true)
        var headers: [String: String] = ["Accept": "application/json"]
        if let cleanedToken, hasToken {
            headers["X-API-TOKEN"] = cleanedToken
        }

        let response: (statusCode: Int, data: Data)
        do {
            response = try await transport.send(
                url: url,
                method: "GET",
                headers: headers,
                body: nil,
                timeout: timeout,
                maxBytes: maxBytes
            )
        } catch {
            return .networkError(error.localizedDescription)
        }

        let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any]
        let parsedSlugURL: URL? = {
            guard let rawSlug = root?["slug"] as? String, !rawSlug.isEmpty else { return nil }
            return pageURL(forSlug: rawSlug)
        }()

        switch response.statusCode {
        case 401, 403:
            if hasToken {
                return .tokenInvalid(pageURL: parsedSlugURL)
            }
            return .networkError("HTTP \(response.statusCode)")
        case 429:
            return .rateLimited(pageURL: parsedSlugURL ?? fallbackWebURL)
        case 404:
            return .notFound
        case 200..<300:
            break
        default:
            return .networkError("HTTP \(response.statusCode)")
        }

        guard let root, let cheatsList = root["cheats"] as? [[String: Any]], !cheatsList.isEmpty else {
            return .notFound
        }

        let gamePageURL = pageURL(forSlug: root["slug"] as? String)
        let availableCount = countAvailableCheats(in: cheatsList)

        if hasToken {
            var entries: [CheatFetcher.ParsedSectionEntry] = []
            var sawPlaceholderOnly = false
            for item in cheatsList {
                guard let content = item["content"] as? String else { continue }
                let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedContent.isEmpty else { continue }
                if trimmedContent.lowercased().hasPrefix("please register") {
                    sawPlaceholderOnly = true
                    continue
                }
                entries.append(contentsOf: CheatFetcher.parseAtmosphereText(trimmedContent))
            }
            if !entries.isEmpty {
                return .found(entries: entries, pageURL: gamePageURL)
            }
            if sawPlaceholderOnly {
                return .availableNeedsToken(count: availableCount, pageURL: gamePageURL)
            }
            return .notFound
        }

        return .availableNeedsToken(count: availableCount, pageURL: gamePageURL)
    }

    private static func countAvailableCheats(in cheatsList: [[String: Any]]) -> Int {
        var titlesTotal = 0
        for item in cheatsList {
            if let titles = item["titles"] as? [String] {
                titlesTotal += titles.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
            }
        }
        return titlesTotal > 0 ? titlesTotal : cheatsList.count
    }

    private static func extractServerMessage(from data: Data) -> String {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ""
        }
        for key in ["message", "error", "detail"] {
            if let msg = (json[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return msg
            }
        }
        return ""
    }
}
