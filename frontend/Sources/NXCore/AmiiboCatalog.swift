import Foundation

/// HTTP transport abstraction for fetching the remote AmiiboAPI catalog files, enabling deterministic offline tests.
package protocol AmiiboCatalogTransport: Sendable {
    func fetch(url: URL) async throws -> Data
}

/// Default `URLSession`-backed transport for downloading AmiiboAPI JSON data.
package struct URLSessionAmiiboCatalogTransport: AmiiboCatalogTransport {
    private let timeout: TimeInterval

    package init(timeout: TimeInterval = 20) {
        self.timeout = timeout
    }

    package func fetch(url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("NX2Apple", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AmiiboCatalogError.httpStatus(http.statusCode)
        }
        guard !data.isEmpty else { throw AmiiboCatalogError.emptyResponse }
        return data
    }
}

/// Errors produced when fetching or parsing the Amiibo catalog.
package enum AmiiboCatalogError: Error, Equatable, LocalizedError {
    case httpStatus(Int)
    case emptyResponse
    case invalidJSON
    case emptyCatalog

    package var errorDescription: String? {
        switch self {
        case .httpStatus(let code): return "HTTP \(code)"
        case .emptyResponse: return "Empty response"
        case .invalidJSON: return "Invalid Amiibo catalog JSON"
        case .emptyCatalog: return "No valid Amiibo entries found"
        }
    }
}

/// One parsed Amiibo entry from AmiiboAPI (`amiibo.json` + `games_info.json`).
package struct AmiiboEntry: Equatable, Hashable, Identifiable, Codable, Sendable {
    /// Lowercase 16-hex Amiibo model ID ending with `02` (matching `dm_amiibo_scan`'s `raw[0x5B] == 0x02`).
    package let id: String
    package let name: String
    package let amiiboSeries: String
    package let gameSeries: String
    package let type: String
    /// Map from uppercase 16-hex Switch title ID to deduplicated usage descriptions for that game.
    package let usagesByTitleID: [String: [String]]

    package init(
        id: String,
        name: String,
        amiiboSeries: String,
        gameSeries: String,
        type: String,
        usagesByTitleID: [String: [String]] = [:]
    ) {
        self.id = id
        self.name = name
        self.amiiboSeries = amiiboSeries
        self.gameSeries = gameSeries
        self.type = type
        self.usagesByTitleID = usagesByTitleID
    }

    package func isCompatible(withTitleID titleID: String) -> Bool {
        guard let normalized = AmiiboCatalog.normalizeTitleID(titleID) else { return false }
        return usagesByTitleID[normalized] != nil
    }

    package func usageSummary(forTitleID titleID: String) -> String {
        guard let normalized = AmiiboCatalog.normalizeTitleID(titleID),
              let usages = usagesByTitleID[normalized], !usages.isEmpty else {
            return ""
        }
        return usages.joined(separator: " · ")
    }

    package var suggestedFileName: String {
        AmiiboNTAG215.sanitizedFileName(name: name, idHex: id)
    }
}

/// Cached catalog snapshot persisted as JSON. Only non-empty valid catalogs are ever cached.
package struct AmiiboCatalogData: Equatable, Codable, Sendable {
    package let entries: [AmiiboEntry]
    package let fetchedAt: Date

    package init(entries: [AmiiboEntry], fetchedAt: Date) {
        self.entries = entries
        self.fetchedAt = fetchedAt
    }
}

/// Result of loading the Amiibo catalog with disk cache and offline stale-cache fallback.
package struct AmiiboCatalogLoadResult: Equatable, Sendable {
    package enum Source: Equatable, Sendable {
        case network
        case freshCache
        case staleCache
    }

    package let catalog: AmiiboCatalogData
    package let source: Source
    package let refreshError: String?

    package init(catalog: AmiiboCatalogData, source: Source, refreshError: String? = nil) {
        self.catalog = catalog
        self.source = source
        self.refreshError = refreshError
    }
}

/// Static AmiiboAPI catalog parser, 7-day disk cache, and Switch title ID filter.
package enum AmiiboCatalog {
    package static let amiiboJSONURL = URL(string: "https://raw.githubusercontent.com/N3evin/AmiiboAPI/master/database/amiibo.json")!
    package static let gamesInfoJSONURL = URL(string: "https://raw.githubusercontent.com/N3evin/AmiiboAPI/master/database/games_info.json")!
    package static let cacheTTL: TimeInterval = 7 * 24 * 60 * 60
    package static let cacheFileName = "amiibo-catalog-v1.json"

    package static func defaultCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("NX2Apple/amiibo-catalog", isDirectory: true)
    }

    /// Normalizes a Switch title ID into 16 uppercase hex characters, returning nil if malformed.
    package static func normalizeTitleID(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("0x") || text.hasPrefix("0X") {
            text = String(text.dropFirst(2))
        }
        guard text.count == 16, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return text.uppercased()
    }

    /// Parses `amiibo.json` and optional `games_info.json` from `N3evin/AmiiboAPI`.
    /// Entries with malformed IDs or a final byte other than `0x02` are ignored.
    package static func parse(
        amiiboData: Data,
        gamesInfoData: Data?,
        fetchedAt: Date = Date()
    ) throws -> AmiiboCatalogData {
        guard let root = try? JSONSerialization.jsonObject(with: amiiboData) as? [String: Any],
              let amiibosRaw = root["amiibos"] as? [String: Any] else {
            throw AmiiboCatalogError.invalidJSON
        }

        let amiiboSeriesMap = normalizedStringMap(root["amiibo_series"] as? [String: Any])
        let gameSeriesMap = normalizedStringMap(root["game_series"] as? [String: Any])
        let typesMap = normalizedStringMap(root["types"] as? [String: Any])
        let usagesByAmiiboID = parseGamesInfo(gamesInfoData)

        var entries: [AmiiboEntry] = []
        entries.reserveCapacity(amiibosRaw.count)

        for (rawKey, rawValue) in amiibosRaw {
            guard let idHex = AmiiboNTAG215.normalizeIDHex(rawKey),
                  let dict = rawValue as? [String: Any] else {
                continue
            }
            let rawName = (dict["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else { continue }

            let gameSeriesKey = "0x" + String(idHex.prefix(3))
            let typeKey = "0x" + substring(idHex, start: 6, length: 2)
            let amiiboSeriesKey = "0x" + substring(idHex, start: 12, length: 2)

            let entry = AmiiboEntry(
                id: idHex,
                name: rawName,
                amiiboSeries: amiiboSeriesMap[amiiboSeriesKey] ?? "",
                gameSeries: gameSeriesMap[gameSeriesKey] ?? "",
                type: typesMap[typeKey] ?? "",
                usagesByTitleID: usagesByAmiiboID[idHex] ?? [:]
            )
            entries.append(entry)
        }

        guard !entries.isEmpty else { throw AmiiboCatalogError.emptyCatalog }

        entries.sort { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id < rhs.id
        }
        return AmiiboCatalogData(entries: entries, fetchedAt: fetchedAt)
    }

    /// Returns all catalog entries compatible with the given 16-hex Switch title ID.
    package static func compatibleEntries(in catalog: AmiiboCatalogData, forTitleID titleID: String) -> [AmiiboEntry] {
        guard let normalized = normalizeTitleID(titleID) else { return [] }
        return catalog.entries.filter { $0.usagesByTitleID[normalized] != nil }
    }

    /// Reads the cached catalog if it exists, decodes cleanly, and contains at least one entry.
    package static func readCache(in cacheDirectory: URL) -> AmiiboCatalogData? {
        let url = cacheDirectory.appendingPathComponent(cacheFileName)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(AmiiboCatalogData.self, from: data),
              !decoded.entries.isEmpty else {
            return nil
        }
        return decoded
    }

    /// Persists a non-empty catalog atomically. Empty catalogs are never written.
    package static func writeCache(_ catalog: AmiiboCatalogData, in cacheDirectory: URL) throws {
        guard !catalog.entries.isEmpty else { return }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(catalog)
        let url = cacheDirectory.appendingPathComponent(cacheFileName)
        try data.write(to: url, options: .atomic)
    }

    /// Loads the catalog using a 7-day disk cache, refreshing from AmiiboAPI when expired or forced,
    /// and falling back gracefully to stale cache when offline. Never caches failures or empty catalogs.
    package static func load(
        cacheDirectory: URL = defaultCacheDirectory(),
        forceRefresh: Bool = false,
        transport: AmiiboCatalogTransport = URLSessionAmiiboCatalogTransport(),
        now: Date = Date()
    ) async throws -> AmiiboCatalogLoadResult {
        let cached = readCache(in: cacheDirectory)
        if !forceRefresh, let cached, now.timeIntervalSince(cached.fetchedAt) < cacheTTL {
            return AmiiboCatalogLoadResult(catalog: cached, source: .freshCache)
        }

        do {
            async let amiiboFetch = transport.fetch(url: amiiboJSONURL)
            async let gamesFetch = transport.fetch(url: gamesInfoJSONURL)
            let amiiboData = try await amiiboFetch
            let gamesData = try? await gamesFetch
            let parsed = try parse(amiiboData: amiiboData, gamesInfoData: gamesData, fetchedAt: now)
            try? writeCache(parsed, in: cacheDirectory)
            return AmiiboCatalogLoadResult(catalog: parsed, source: .network)
        } catch {
            if let cached {
                return AmiiboCatalogLoadResult(
                    catalog: cached,
                    source: .staleCache,
                    refreshError: error.localizedDescription
                )
            }
            throw error
        }
    }

    // MARK: - Private Parsing Helpers

    private static func normalizedStringMap(_ raw: [String: Any]?) -> [String: String] {
        guard let raw else { return [:] }
        var out: [String: String] = [:]
        out.reserveCapacity(raw.count)
        for (key, value) in raw {
            guard let text = value as? String else { continue }
            out[key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out
    }

    private static func parseGamesInfo(_ data: Data?) -> [String: [String: [String]]] {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let amiibosRaw = root["amiibos"] as? [String: Any] else {
            return [:]
        }

        var result: [String: [String: [String]]] = [:]
        result.reserveCapacity(amiibosRaw.count)

        for (rawKey, rawValue) in amiibosRaw {
            guard let idHex = AmiiboNTAG215.normalizeIDHex(rawKey),
                  let info = rawValue as? [String: Any],
                  let switchGames = info["gamesSwitch"] as? [[String: Any]] else {
                continue
            }

            var perTitle: [String: [String]] = [:]
            for game in switchGames {
                let rawIDs: [String]
                if let list = game["gameID"] as? [String] {
                    rawIDs = list
                } else if let single = game["gameID"] as? String {
                    rawIDs = [single]
                } else {
                    continue
                }

                let validTitleIDs = rawIDs.compactMap { normalizeTitleID($0) }
                guard !validTitleIDs.isEmpty else { continue }

                var usages: [String] = []
                if let usageList = game["amiiboUsage"] as? [[String: Any]] {
                    for item in usageList {
                        let text = (item["Usage"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty, !usages.contains(text) {
                            usages.append(text)
                        }
                    }
                }

                for tid in validTitleIDs {
                    var existing = perTitle[tid] ?? []
                    for text in usages where !existing.contains(text) {
                        existing.append(text)
                    }
                    perTitle[tid] = existing
                }
            }

            if !perTitle.isEmpty {
                result[idHex] = perTitle
            }
        }

        return result
    }

    private static func substring(_ text: String, start: Int, length: Int) -> String {
        let begin = text.index(text.startIndex, offsetBy: start)
        let end = text.index(begin, offsetBy: length)
        return String(text[begin..<end])
    }
}
