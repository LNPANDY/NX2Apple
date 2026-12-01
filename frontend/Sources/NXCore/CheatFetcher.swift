import CryptoKit
import Foundation

/// Outcome status values recorded in `.cheats-fetch.json`, aligned with `scripts/cheat_fetch.py` and iOS `IOSCheatFetcher`.
/// Accepts both `"found"` (current canonical) and `"fetched"` (legacy Mac) when decoding.
package enum CheatFetchStatus: String, Codable, Equatable, Sendable {
    case fetched = "found"
    case preservedUser = "preserved_user"
    case notFound = "not_found"
    case offline

    package init?(rawValue: String) {
        switch rawValue {
        case "found", "fetched":
            self = .fetched
        case "preserved_user":
            self = .preservedUser
        case "not_found":
            self = .notFound
        case "offline":
            self = .offline
        default:
            return nil
        }
    }
}

/// Receipt persisted as `.cheats-fetch.json` in `<DM_ROOT>/cheats/` alongside `<BID>.txt`.
/// Never persists API tokens or credentials.
package struct CheatFetchReceipt: Codable, Equatable, Sendable {
    package var schemaVersion: Int
    package var titleID: String
    package var buildID: String
    package var status: String
    package var sources: [String]
    package var entryCount: Int
    package var fetchedAt: String
    package var fileName: String
    package var fileSHA256: String
    package var origin: String
    package var detail: String
    package var otherAvailableBuildCount: Int
    package var cheatSlipsCount: Int
    package var cheatSlipsURL: String
    package var cheatSlipsStatus: String

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case titleID
        case buildID
        case status
        case sources
        case entryCount
        case fetchedAt
        case fileName
        case fileSHA256
        case origin
        case detail
        case otherAvailableBuildCount
        case cheatSlipsCount
        case cheatSlipsURL
        case cheatSlipsStatus
    }

    private enum SnakeCodingKeys: String, CodingKey {
        case otherAvailableBuildCount = "other_available_build_count"
        case cheatSlipsCount = "cheatslips_count"
        case cheatSlipsURL = "cheatslips_url"
        case cheatSlipsStatus = "cheatslips_status"
    }

    package init(
        schemaVersion: Int = 1,
        titleID: String,
        buildID: String,
        status: String,
        sources: [String] = [],
        entryCount: Int = 0,
        fetchedAt: String,
        fileName: String = "",
        fileSHA256: String = "",
        origin: String = "",
        detail: String = "",
        otherAvailableBuildCount: Int = 0,
        cheatSlipsCount: Int = 0,
        cheatSlipsURL: String = "",
        cheatSlipsStatus: String = ""
    ) {
        self.schemaVersion = schemaVersion
        self.titleID = titleID
        self.buildID = buildID
        self.status = status
        self.sources = sources
        self.entryCount = entryCount
        self.fetchedAt = fetchedAt
        self.fileName = fileName
        self.fileSHA256 = fileSHA256
        self.origin = origin
        self.detail = detail
        self.otherAvailableBuildCount = otherAvailableBuildCount
        self.cheatSlipsCount = cheatSlipsCount
        self.cheatSlipsURL = cheatSlipsURL
        self.cheatSlipsStatus = cheatSlipsStatus
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeCodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        titleID = try c.decodeIfPresent(String.self, forKey: .titleID) ?? ""
        buildID = try c.decodeIfPresent(String.self, forKey: .buildID) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        sources = try c.decodeIfPresent([String].self, forKey: .sources) ?? []
        entryCount = try c.decodeIfPresent(Int.self, forKey: .entryCount) ?? 0
        if let str = try? c.decodeIfPresent(String.self, forKey: .fetchedAt) {
            fetchedAt = str
        } else if let tsInt = try? c.decodeIfPresent(Int64.self, forKey: .fetchedAt) {
            fetchedAt = tsInt > 0 ? Self.formatDate(Date(timeIntervalSince1970: TimeInterval(tsInt))) : ""
        } else if let tsDouble = try? c.decodeIfPresent(Double.self, forKey: .fetchedAt) {
            fetchedAt = tsDouble > 0 ? Self.formatDate(Date(timeIntervalSince1970: tsDouble)) : ""
        } else {
            fetchedAt = ""
        }
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName) ?? ""
        fileSHA256 = try c.decodeIfPresent(String.self, forKey: .fileSHA256) ?? ""
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        otherAvailableBuildCount = try c.decodeIfPresent(Int.self, forKey: .otherAvailableBuildCount)
            ?? snake.decodeIfPresent(Int.self, forKey: .otherAvailableBuildCount)
            ?? 0
        cheatSlipsCount = try c.decodeIfPresent(Int.self, forKey: .cheatSlipsCount)
            ?? snake.decodeIfPresent(Int.self, forKey: .cheatSlipsCount)
            ?? 0
        cheatSlipsURL = try c.decodeIfPresent(String.self, forKey: .cheatSlipsURL)
            ?? snake.decodeIfPresent(String.self, forKey: .cheatSlipsURL)
            ?? ""
        cheatSlipsStatus = try c.decodeIfPresent(String.self, forKey: .cheatSlipsStatus)
            ?? snake.decodeIfPresent(String.self, forKey: .cheatSlipsStatus)
            ?? ""
    }

    package var statusKind: CheatFetchStatus? {
        CheatFetchStatus(rawValue: status)
    }

    package var cheatSlipsStatusKind: CheatSlipsStatus {
        CheatSlipsStatus(rawStatus: cheatSlipsStatus)
    }

    package var safeCheatSlipsURL: URL? {
        guard !cheatSlipsURL.isEmpty,
              let url = URL(string: cheatSlipsURL),
              CheatSlipsClient.isAllowedWebURL(url) else {
            return nil
        }
        return url
    }

    package var fetchedDate: Date? {
        Self.parseDate(fetchedAt)
    }

    package static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: trimmed) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: trimmed) { return d }
        if let ts = Double(trimmed) {
            return Date(timeIntervalSince1970: ts)
        }
        return nil
    }

    package static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// Network transport abstraction for fetching cheat databases and CheatSlips APIs without hitting live servers in tests.
package protocol CheatFetchTransport: Sendable {
    func fetch(url: URL, timeout: TimeInterval, maxBytes: Int) async throws -> (statusCode: Int, data: Data)
    func send(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        maxBytes: Int
    ) async throws -> (statusCode: Int, data: Data)
}

package extension CheatFetchTransport {
    func send(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        maxBytes: Int
    ) async throws -> (statusCode: Int, data: Data) {
        try await fetch(url: url, timeout: timeout, maxBytes: maxBytes)
    }
}

package enum CheatFetchTransportError: Error, LocalizedError, Equatable, Sendable {
    case responseTooLarge(Int)
    case httpStatus(Int)
    case invalidURL

    package var errorDescription: String? {
        switch self {
        case .responseTooLarge(let limit):
            return "Response exceeded \(limit) bytes"
        case .httpStatus(let code):
            return "HTTP \(code)"
        case .invalidURL:
            return "Invalid URL"
        }
    }
}

/// Live URLSession transport enforcing per-request timeout and streaming byte ceiling (4 MiB).
package struct URLSessionCheatFetchTransport: CheatFetchTransport, Sendable {
    package let session: URLSession

    package init(session: URLSession = .shared) {
        self.session = session
    }

    package func fetch(url: URL, timeout: TimeInterval, maxBytes: Int) async throws -> (statusCode: Int, data: Data) {
        try await send(url: url, method: "GET", headers: [:], body: nil, timeout: timeout, maxBytes: maxBytes)
    }

    package func send(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        timeout: TimeInterval,
        maxBytes: Int
    ) async throws -> (statusCode: Int, data: Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("NX2Apple", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw CheatFetchTransportError.responseTooLarge(maxBytes)
        }
        var collected = Data()
        for try await byte in bytes {
            if collected.count >= maxBytes {
                throw CheatFetchTransportError.responseTooLarge(maxBytes)
            }
            collected.append(byte)
        }
        return (http.statusCode, collected)
    }
}

/// Outcome of querying online cheat repositories without touching local files.
package enum CheatOnlineLookupStatus: String, Equatable, Sendable {
    case found
    case notFound = "not_found"
    case offline
}

/// Raw online candidate returned by `CheatFetcher.fetchOnlineCandidate`.
package struct CheatOnlineCandidate: Equatable, Sendable {
    package var status: CheatOnlineLookupStatus
    package var onlineText: String?
    package var sources: [String]
    package var entryCount: Int
    package var detail: String
    package var otherAvailableBuildCount: Int
    package var cheatSlipsStatus: CheatSlipsStatus
    package var cheatSlipsCount: Int
    package var cheatSlipsURL: String

    package init(
        status: CheatOnlineLookupStatus,
        onlineText: String? = nil,
        sources: [String] = [],
        entryCount: Int = 0,
        detail: String = "",
        otherAvailableBuildCount: Int = 0,
        cheatSlipsStatus: CheatSlipsStatus = .none,
        cheatSlipsCount: Int = 0,
        cheatSlipsURL: String = ""
    ) {
        self.status = status
        self.onlineText = onlineText
        self.sources = sources
        self.entryCount = entryCount
        self.detail = detail
        self.otherAvailableBuildCount = otherAvailableBuildCount
        self.cheatSlipsStatus = cheatSlipsStatus
        self.cheatSlipsCount = cheatSlipsCount
        self.cheatSlipsURL = cheatSlipsURL
    }
}

/// Result returned by `CheatFetcher.fetch(titleID:buildID:into:transport:now:)`.
package struct CheatFetchResult: Equatable, Sendable {
    package var receipt: CheatFetchReceipt
    package var wroteFile: Bool
    package var onlineText: String?
    package var onlineSources: [String]
    package var onlineEntryCount: Int
    package var onlineLookupStatus: CheatOnlineLookupStatus
    package var otherAvailableBuildCount: Int
    package var cheatSlipsStatus: CheatSlipsStatus
    package var cheatSlipsCount: Int
    package var cheatSlipsURL: String

    package init(
        receipt: CheatFetchReceipt,
        wroteFile: Bool,
        onlineText: String? = nil,
        onlineSources: [String] = [],
        onlineEntryCount: Int = 0,
        onlineLookupStatus: CheatOnlineLookupStatus = .notFound,
        otherAvailableBuildCount: Int = 0,
        cheatSlipsStatus: CheatSlipsStatus = .none,
        cheatSlipsCount: Int = 0,
        cheatSlipsURL: String = ""
    ) {
        self.receipt = receipt
        self.wroteFile = wroteFile
        self.onlineText = onlineText
        self.onlineSources = onlineSources
        self.onlineEntryCount = onlineEntryCount
        self.onlineLookupStatus = onlineLookupStatus
        self.otherAvailableBuildCount = otherAvailableBuildCount
        self.cheatSlipsStatus = cheatSlipsStatus
        self.cheatSlipsCount = cheatSlipsCount
        self.cheatSlipsURL = cheatSlipsURL
    }
}

/// Online cheat database fetcher covering switch-cheats-db (3 JSON trees), `ibnux/switch-cheat` (Atmosphere .txt),
/// GitHub mirror fallback, and CheatSlips v1 API fallback.
package enum CheatFetcher {
    package static let receiptFileName = ".cheats-fetch.json"
    package static let requestTimeout: TimeInterval = 12.0
    package static let maxResponseBytes = 4 * 1024 * 1024

    package struct SourceSpec: Equatable, Sendable {
        package let name: String
        package let pathPrefix: String

        package func url(titleID: String) -> URL? {
            URL(string: "https://raw.githubusercontent.com/HamletDuFromage/switch-cheats-db/master/\(pathPrefix)/\(titleID).json")
        }
    }

    package static let sources: [SourceSpec] = [
        SourceSpec(name: "switch-cheats-db", pathPrefix: "cheats"),
        SourceSpec(name: "cheats_gbatemp", pathPrefix: "cheats_gbatemp"),
        SourceSpec(name: "cheats_gfx", pathPrefix: "cheats_gfx"),
    ]

    package struct ParsedSectionEntry: Equatable, Sendable {
        package var header: String
        package var dedupKey: String
        package var isMaster: Bool
        package var body: String
    }

    /// Normalizes a 16-hex-digit (or 32-hex-digit truncated to 16) uppercase identifier, or nil when invalid.
    package static func normalizedHex16(_ raw: String, allow32: Bool = false) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isHexDigit) else { return nil }
        if trimmed.count == 16 { return trimmed }
        if allow32 && trimmed.count == 32 { return String(trimmed.prefix(16)) }
        return nil
    }

    package static func receiptURL(in folder: URL) -> URL {
        folder.appendingPathComponent(receiptFileName)
    }

    package static func readReceipt(in folder: URL) -> CheatFetchReceipt? {
        let url = receiptURL(in: folder)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CheatFetchReceipt.self, from: data)
    }

    package static func writeReceipt(_ receipt: CheatFetchReceipt, in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(receipt)
        try data.write(to: receiptURL(in: folder), options: .atomic)
    }

    package static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts cheat entries matching `buildID` (case-insensitive, 16 hex or 32-hex prefix) from one source JSON document.
    package static func parseSourceJSON(_ data: Data, buildID: String) throws -> [ParsedSectionEntry] {
        try parseSourceJSONWithOtherBuilds(data, buildID: buildID).entries
    }

    /// Merges entries from ordered sources: `{...}` Master entries come first, duplicate entry names are deduplicated (first source wins).
    package static func renderMergedText(from perSource: [(source: String, entries: [ParsedSectionEntry])]) -> (text: String, sources: [String], entryCount: Int)? {
        var seenKeys = Set<String>()
        var masters: [ParsedSectionEntry] = []
        var regulars: [ParsedSectionEntry] = []
        var usedSources: [String] = []

        for (source, entries) in perSource {
            var contributed = false
            for entry in entries {
                guard seenKeys.insert(entry.dedupKey).inserted else { continue }
                if entry.isMaster {
                    masters.append(entry)
                } else {
                    regulars.append(entry)
                }
                contributed = true
            }
            if contributed {
                usedSources.append(source)
            }
        }

        let ordered = masters + regulars
        guard !ordered.isEmpty else { return nil }
        let text = ordered.map { "\($0.header)\n\($0.body)" }.joined(separator: "\n\n") + "\n"
        return (text, usedSources, ordered.count)
    }

    /// Locates an existing `<BID>.txt` (case-insensitive) in the flat cheats folder.
    package static func existingCheatFile(buildID: String, in folder: URL, fm: FileManager = .default) -> URL? {
        guard let bid16 = normalizedHex16(buildID, allow32: true) else { return nil }
        let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let expectedLower = "\(bid16.lowercased()).txt"
        if let exact = names.first(where: { $0 == "\(bid16).txt" }) {
            return folder.appendingPathComponent(exact)
        }
        if let ci = names.sorted().first(where: { $0.lowercased() == expectedLower }) {
            return folder.appendingPathComponent(ci)
        }
        return nil
    }

    /// Queries the four public cheat repositories (with GitHub mirror fallback), then falls back to CheatSlips v1
    /// only when public sources yield no matching entries. Never modifies disk files.
    package static func fetchOnlineCandidate(
        titleID: String,
        buildID: String,
        transport: CheatFetchTransport = URLSessionCheatFetchTransport(),
        cheatSlipsToken: String? = nil,
        cheatSlipsTokenStore: CheatSlipsTokenStore? = nil,
        enableCheatSlips: Bool = true
    ) async -> CheatOnlineCandidate {
        guard let tid16 = normalizedHex16(titleID), let bid16 = normalizedHex16(buildID, allow32: true) else {
            return CheatOnlineCandidate(status: .notFound, detail: "Invalid titleID or buildID")
        }

        var perSource: [(source: String, entries: [ParsedSectionEntry])] = []
        var networkErrors: [String] = []
        var otherBuilds = Set<String>()
        var preferredMirror: String? = nil

        for spec in sources {
            guard let url = spec.url(titleID: tid16) else { continue }
            do {
                let (statusCode, data) = try await fetchWithGitHubMirrors(
                    url: url,
                    transport: transport,
                    preferredMirror: &preferredMirror,
                    timeout: requestTimeout,
                    maxBytes: maxResponseBytes
                )
                if statusCode == 404 {
                    continue
                }
                let parsed = try parseSourceJSONWithOtherBuilds(data, buildID: bid16)
                otherBuilds.formUnion(parsed.otherBuildIDs)
                if !parsed.entries.isEmpty {
                    perSource.append((spec.name, parsed.entries))
                }
            } catch {
                networkErrors.append("\(spec.name): \(error.localizedDescription)")
            }
        }

        if let ibnuxURL = ibnuxURL(titleID: tid16, buildID: bid16) {
            do {
                let (statusCode, data) = try await fetchWithGitHubMirrors(
                    url: ibnuxURL,
                    transport: transport,
                    preferredMirror: &preferredMirror,
                    timeout: requestTimeout,
                    maxBytes: maxResponseBytes
                )
                if statusCode != 404 {
                    let parsed = parseAtmosphereText(String(decoding: data, as: UTF8.self))
                    if !parsed.isEmpty {
                        perSource.append((ibnuxSourceName, parsed))
                    }
                }
            } catch {
                networkErrors.append("\(ibnuxSourceName): \(error.localizedDescription)")
            }
        }

        let otherCount = otherBuilds.count

        if let merged = renderMergedText(from: perSource) {
            if merged.text.utf8.count > maxResponseBytes {
                return CheatOnlineCandidate(
                    status: .notFound,
                    detail: "Merged cheat file exceeded 4 MiB",
                    otherAvailableBuildCount: otherCount
                )
            }
            return CheatOnlineCandidate(
                status: .found,
                onlineText: merged.text,
                sources: merged.sources,
                entryCount: merged.entryCount,
                otherAvailableBuildCount: otherCount
            )
        }

        // Only query CheatSlips when public sources did not match, conserving daily API quota.
        var csStatus: CheatSlipsStatus = .none
        var csCount = 0
        var csURL = ""

        if enableCheatSlips {
            let token = cheatSlipsToken ?? cheatSlipsTokenStore?.loadToken()
            let csResult = await CheatSlipsClient.fetchCheats(
                titleID: tid16,
                buildID: bid16,
                token: token,
                transport: transport,
                timeout: requestTimeout,
                maxBytes: maxResponseBytes
            )
            switch csResult {
            case .found(let entries, let pageURL):
                if let merged = renderMergedText(from: [(CheatSlipsClient.sourceName, entries)]) {
                    if merged.text.utf8.count > maxResponseBytes {
                        return CheatOnlineCandidate(
                            status: .notFound,
                            detail: "Merged cheat file exceeded 4 MiB",
                            otherAvailableBuildCount: otherCount
                        )
                    }
                    return CheatOnlineCandidate(
                        status: .found,
                        onlineText: merged.text,
                        sources: merged.sources,
                        entryCount: merged.entryCount,
                        otherAvailableBuildCount: otherCount,
                        cheatSlipsStatus: .fetched,
                        cheatSlipsCount: merged.entryCount,
                        cheatSlipsURL: pageURL.absoluteString
                    )
                }
            case .availableNeedsToken(let count, let pageURL):
                csStatus = .availableNeedsToken
                csCount = count
                csURL = pageURL.absoluteString
            case .tokenInvalid(let pageURL):
                csStatus = .tokenInvalid
                csURL = pageURL?.absoluteString ?? ""
            case .rateLimited(let pageURL):
                csStatus = .rateLimited
                csURL = (pageURL ?? CheatSlipsClient.fallbackWebURL).absoluteString
            case .notFound:
                csStatus = .notFound
            case .networkError:
                csStatus = .networkError
            }
        }

        // Error aggregation fix: if no cheats were found and ANY public source failed with a network/5xx error,
        // never let a sibling 404 mask the failure as `.notFound`.
        let isOffline = !networkErrors.isEmpty
        return CheatOnlineCandidate(
            status: isOffline ? .offline : .notFound,
            detail: isOffline ? networkErrors.joined(separator: ", ") : "",
            otherAvailableBuildCount: otherCount,
            cheatSlipsStatus: csStatus,
            cheatSlipsCount: csCount,
            cheatSlipsURL: csURL
        )
    }

    /// Fetches cheat definitions across the public repositories and optional CheatSlips fallback.
    /// When no user-protected file exists, writes `<BID>.txt` + `.cheats-fetch.json`.
    /// When a user-supplied or edited `<BID>.txt` exists, leaves the local `<BID>.txt` and `.enabled` toggles untouched.
    package static func fetch(
        titleID: String,
        buildID: String,
        into folder: URL,
        transport: CheatFetchTransport = URLSessionCheatFetchTransport(),
        now: Date = Date(),
        fm: FileManager = .default,
        cheatSlipsToken: String? = nil,
        cheatSlipsTokenStore: CheatSlipsTokenStore? = nil,
        enableCheatSlips: Bool = true
    ) async -> CheatFetchResult {
        guard let tid16 = normalizedHex16(titleID), let bid16 = normalizedHex16(buildID, allow32: true) else {
            let receipt = CheatFetchReceipt(
                titleID: titleID.uppercased(),
                buildID: buildID.uppercased(),
                status: CheatFetchStatus.notFound.rawValue,
                fetchedAt: CheatFetchReceipt.formatDate(now),
                detail: "Invalid titleID or buildID"
            )
            return CheatFetchResult(receipt: receipt, wroteFile: false, onlineLookupStatus: .notFound)
        }

        let candidate = await fetchOnlineCandidate(
            titleID: tid16,
            buildID: bid16,
            transport: transport,
            cheatSlipsToken: cheatSlipsToken,
            cheatSlipsTokenStore: cheatSlipsTokenStore,
            enableCheatSlips: enableCheatSlips
        )
        let fetchedAt = CheatFetchReceipt.formatDate(now)
        let existingReceipt = readReceipt(in: folder)
        let existingFile = existingCheatFile(buildID: bid16, in: folder, fm: fm)

        // Check player file protection after network wait (Check-Read-Revalidate) so user files are never silently overwritten.
        if let existingFile, let diskData = try? Data(contentsOf: existingFile) {
            let diskHash = sha256Hex(diskData)
            let isManagedFetched = existingReceipt?.buildID.uppercased() == bid16
                && existingReceipt?.origin == "fetched"
                && existingReceipt?.fileSHA256.lowercased() == diskHash.lowercased()
            if !isManagedFetched {
                let preservedDetail: String
                switch candidate.status {
                case .found:
                    preservedDetail = "Preserved existing user cheat file"
                case .notFound:
                    preservedDetail = "Preserved existing user cheat file (not listed online)"
                case .offline:
                    preservedDetail = candidate.detail.isEmpty ? "Preserved existing user cheat file (offline)" : candidate.detail
                }
                let preserved = CheatFetchReceipt(
                    titleID: tid16,
                    buildID: bid16,
                    status: CheatFetchStatus.preservedUser.rawValue,
                    sources: existingReceipt?.sources ?? [],
                    entryCount: existingReceipt?.entryCount ?? 0,
                    fetchedAt: fetchedAt,
                    fileName: existingFile.lastPathComponent,
                    fileSHA256: diskHash,
                    origin: "user",
                    detail: preservedDetail,
                    otherAvailableBuildCount: candidate.otherAvailableBuildCount,
                    cheatSlipsCount: candidate.cheatSlipsCount,
                    cheatSlipsURL: candidate.cheatSlipsURL,
                    cheatSlipsStatus: candidate.cheatSlipsStatus.rawValue
                )
                try? writeReceipt(preserved, in: folder)
                return CheatFetchResult(
                    receipt: preserved,
                    wroteFile: false,
                    onlineText: candidate.onlineText,
                    onlineSources: candidate.sources,
                    onlineEntryCount: candidate.entryCount,
                    onlineLookupStatus: candidate.status,
                    otherAvailableBuildCount: candidate.otherAvailableBuildCount,
                    cheatSlipsStatus: candidate.cheatSlipsStatus,
                    cheatSlipsCount: candidate.cheatSlipsCount,
                    cheatSlipsURL: candidate.cheatSlipsURL
                )
            }
        }

        if candidate.status == .found, let onlineText = candidate.onlineText {
            let payload = Data(onlineText.utf8)
            let targetName = "\(bid16).txt"
            let targetURL = folder.appendingPathComponent(targetName)
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try payload.write(to: targetURL, options: .atomic)
                if let existingFile, existingFile.lastPathComponent != targetName {
                    try? fm.removeItem(at: existingFile)
                }
                let hash = sha256Hex(payload)
                let receipt = CheatFetchReceipt(
                    titleID: tid16,
                    buildID: bid16,
                    status: CheatFetchStatus.fetched.rawValue,
                    sources: candidate.sources,
                    entryCount: candidate.entryCount,
                    fetchedAt: fetchedAt,
                    fileName: targetName,
                    fileSHA256: hash,
                    origin: "fetched",
                    detail: "",
                    otherAvailableBuildCount: candidate.otherAvailableBuildCount,
                    cheatSlipsCount: candidate.cheatSlipsCount,
                    cheatSlipsURL: candidate.cheatSlipsURL,
                    cheatSlipsStatus: candidate.cheatSlipsStatus.rawValue
                )
                try writeReceipt(receipt, in: folder)
                return CheatFetchResult(
                    receipt: receipt,
                    wroteFile: true,
                    onlineText: onlineText,
                    onlineSources: candidate.sources,
                    onlineEntryCount: candidate.entryCount,
                    onlineLookupStatus: .found,
                    otherAvailableBuildCount: candidate.otherAvailableBuildCount,
                    cheatSlipsStatus: candidate.cheatSlipsStatus,
                    cheatSlipsCount: candidate.cheatSlipsCount,
                    cheatSlipsURL: candidate.cheatSlipsURL
                )
            } catch {
                let failed = CheatFetchReceipt(
                    titleID: tid16,
                    buildID: bid16,
                    status: CheatFetchStatus.offline.rawValue,
                    fetchedAt: fetchedAt,
                    detail: error.localizedDescription,
                    otherAvailableBuildCount: candidate.otherAvailableBuildCount,
                    cheatSlipsCount: candidate.cheatSlipsCount,
                    cheatSlipsURL: candidate.cheatSlipsURL,
                    cheatSlipsStatus: candidate.cheatSlipsStatus.rawValue
                )
                return CheatFetchResult(
                    receipt: failed,
                    wroteFile: false,
                    onlineLookupStatus: .offline,
                    otherAvailableBuildCount: candidate.otherAvailableBuildCount,
                    cheatSlipsStatus: candidate.cheatSlipsStatus,
                    cheatSlipsCount: candidate.cheatSlipsCount,
                    cheatSlipsURL: candidate.cheatSlipsURL
                )
            }
        }

        let status: CheatFetchStatus = candidate.status == .offline ? .offline : .notFound
        let preservedExisting = (existingFile != nil && existingReceipt?.origin == "fetched" && existingReceipt?.buildID.uppercased() == bid16)
        let receipt = CheatFetchReceipt(
            titleID: tid16,
            buildID: bid16,
            status: status.rawValue,
            sources: preservedExisting ? (existingReceipt?.sources ?? []) : [],
            entryCount: preservedExisting ? (existingReceipt?.entryCount ?? 0) : 0,
            fetchedAt: fetchedAt,
            fileName: preservedExisting ? (existingReceipt?.fileName ?? "") : "",
            fileSHA256: preservedExisting ? (existingReceipt?.fileSHA256 ?? "") : "",
            origin: preservedExisting ? "fetched" : "",
            detail: candidate.detail,
            otherAvailableBuildCount: candidate.otherAvailableBuildCount,
            cheatSlipsCount: candidate.cheatSlipsCount,
            cheatSlipsURL: candidate.cheatSlipsURL,
            cheatSlipsStatus: candidate.cheatSlipsStatus.rawValue
        )
        try? writeReceipt(receipt, in: folder)
        return CheatFetchResult(
            receipt: receipt,
            wroteFile: false,
            onlineLookupStatus: candidate.status,
            otherAvailableBuildCount: candidate.otherAvailableBuildCount,
            cheatSlipsStatus: candidate.cheatSlipsStatus,
            cheatSlipsCount: candidate.cheatSlipsCount,
            cheatSlipsURL: candidate.cheatSlipsURL
        )
    }
}
