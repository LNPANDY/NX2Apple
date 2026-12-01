import Foundation

extension CheatFetcher {
    /// Mirror fallback prefixes for `raw.githubusercontent.com` requests (direct first, then mainland mirrors).
    package static let githubMirrorPrefixes: [String] = [
        "",
        "https://ghfast.top/",
        "https://gh-proxy.com/",
    ]

    package static let ibnuxSourceName = "ibnux/switch-cheat"

    package static func ibnuxURL(titleID: String, buildID: String) -> URL? {
        guard let tid16 = normalizedHex16(titleID),
              let bid16 = normalizedHex16(buildID, allow32: true) else {
            return nil
        }
        return URL(string: "https://raw.githubusercontent.com/ibnux/switch-cheat/master/atmosphere/titles/\(tid16)/cheats/\(bid16.lowercased()).txt")
    }

    /// Returns ordered mirror prefixes for one request, prioritizing `preferredMirror` when already known healthy.
    package static func orderedMirrorPrefixes(preferred: String?) -> [String] {
        guard let preferred, githubMirrorPrefixes.contains(preferred) else {
            return githubMirrorPrefixes
        }
        var out = [preferred]
        for prefix in githubMirrorPrefixes where prefix != preferred {
            out.append(prefix)
        }
        return out
    }

    /// Fetches a URL using `githubMirrorPrefixes` fallback when targeting `raw.githubusercontent.com`.
    /// Updates `preferredMirror` when any prefix returns HTTP 2xx or 404 so subsequent sources skip failing endpoints.
    static func fetchWithGitHubMirrors(
        url: URL,
        transport: CheatFetchTransport,
        preferredMirror: inout String?,
        timeout: TimeInterval = requestTimeout,
        maxBytes: Int = maxResponseBytes
    ) async throws -> (statusCode: Int, data: Data) {
        guard url.host?.lowercased() == "raw.githubusercontent.com" else {
            return try await transport.fetch(url: url, timeout: timeout, maxBytes: maxBytes)
        }

        let prefixes = orderedMirrorPrefixes(preferred: preferredMirror)
        var lastError: Error?

        for prefix in prefixes {
            let candidateURL: URL
            if prefix.isEmpty {
                candidateURL = url
            } else if let mirrored = URL(string: prefix + url.absoluteString) {
                candidateURL = mirrored
            } else {
                continue
            }
            do {
                let response = try await transport.fetch(url: candidateURL, timeout: timeout, maxBytes: maxBytes)
                if response.statusCode == 404 || (200..<300).contains(response.statusCode) {
                    preferredMirror = prefix
                    return response
                }
                lastError = CheatFetchTransportError.httpStatus(response.statusCode)
            } catch {
                lastError = error
            }
        }

        throw lastError ?? URLError(.cannotConnectToHost)
    }

    /// Parses one `switch-cheats-db` JSON document, returning matching entries for `buildID`
    /// plus the normalized uppercase 16-hex set of other available Build IDs for the same Title ID.
    package static func parseSourceJSONWithOtherBuilds(
        _ data: Data,
        buildID: String
    ) throws -> (entries: [ParsedSectionEntry], otherBuildIDs: Set<String>) {
        guard let bid16 = normalizedHex16(buildID, allow32: true) else { return ([], []) }
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        guard let root = obj as? [String: Any] else { return ([], []) }

        var matchedEntries: [String: Any]?
        var exactMatched = false
        var otherBuilds = Set<String>()

        for (rawKey, value) in root {
            if rawKey.caseInsensitiveCompare("attribution") == .orderedSame { continue }
            guard let dict = value as? [String: Any] else { continue }
            let upper = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if let normalizedKey = normalizedHex16(upper, allow32: true), !dict.isEmpty {
                if normalizedKey != bid16 {
                    otherBuilds.insert(normalizedKey)
                }
            }
            if !exactMatched {
                if upper == bid16 {
                    matchedEntries = dict
                    exactMatched = true
                } else if matchedEntries == nil, upper.count >= 16, upper.prefix(16) == bid16, upper.allSatisfy(\.isHexDigit) {
                    matchedEntries = dict
                }
            }
        }

        guard let entriesDict = matchedEntries else {
            return ([], otherBuilds)
        }

        var out: [ParsedSectionEntry] = []
        for rawHeader in entriesDict.keys.sorted() {
            guard let bodyText = extractBodyText(from: entriesDict[rawHeader]) else { continue }
            if let normalized = normalizeEntry(header: rawHeader, rawBody: bodyText) {
                out.append(normalized)
            }
        }
        return (out, otherBuilds)
    }

    /// Parses Atmosphere plain-text cheat content (`[Name]` / `{Master}` headers followed by 8-digit hex word lines).
    /// Used for `ibnux/switch-cheat` `.txt` files and CheatSlips v1 `content` payloads.
    package static func parseAtmosphereText(_ text: String) -> [ParsedSectionEntry] {
        var normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        while normalized.hasPrefix("\u{FEFF}") {
            normalized.removeFirst()
        }

        var out: [ParsedSectionEntry] = []
        var currentHeader: String?
        var currentLines: [String] = []
        var currentBroken = false

        func flushCurrent() {
            defer {
                currentHeader = nil
                currentLines = []
                currentBroken = false
            }
            guard !currentBroken, let header = currentHeader, !currentLines.isEmpty else { return }
            if let entry = normalizeEntry(header: header, rawBody: currentLines.joined(separator: "\n")) {
                out.append(entry)
            }
        }

        for rawLine in normalized.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" }) {
            var trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmed.hasPrefix("\u{FEFF}") {
                trimmed.removeFirst()
                trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !trimmed.isEmpty else { continue }

            if (trimmed.hasPrefix("[") || trimmed.hasPrefix("{")) {
                let endChar: Character = trimmed.hasPrefix("[") ? "]" : "}"
                if let closeIdx = trimmed.dropFirst().firstIndex(of: endChar),
                   closeIdx > trimmed.index(after: trimmed.startIndex) {
                    flushCurrent()
                    currentHeader = String(trimmed[...closeIdx])
                    let trailing = String(trimmed[trimmed.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trailing.isEmpty {
                        switch classifyCodeLine(trailing) {
                        case .valid(let line):
                            currentLines.append(line)
                        case .prose:
                            break
                        case .malformed:
                            currentBroken = true
                        }
                    }
                    continue
                }
            }

            guard currentHeader != nil else { continue }
            switch classifyCodeLine(trimmed) {
            case .valid(let line):
                currentLines.append(line)
            case .prose:
                break
            case .malformed:
                currentBroken = true
            }
        }
        flushCurrent()
        return out
    }

    private enum CodeLineClass {
        case valid(String)
        case prose
        case malformed
    }

    private static func classifyCodeLine(_ trimmed: String) -> CodeLineClass {
        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !tokens.isEmpty else { return .prose }
        var hasHexWord = false
        var hasProse = false
        var hasBadHex = false
        var normalizedWords: [String] = []

        for token in tokens {
            let s = String(token)
            if s.allSatisfy(\.isHexDigit) {
                if s.count % 8 == 0 {
                    hasHexWord = true
                    var idx = s.startIndex
                    while idx < s.endIndex {
                        let next = s.index(idx, offsetBy: 8)
                        normalizedWords.append(String(s[idx..<next]).uppercased())
                        idx = next
                    }
                } else {
                    hasBadHex = true
                }
            } else {
                hasProse = true
            }
        }

        if hasProse && !hasHexWord && !hasBadHex {
            return .prose
        }
        if hasProse || hasBadHex || normalizedWords.isEmpty {
            return .malformed
        }
        return .valid(normalizedWords.joined(separator: " "))
    }

    static func extractBodyText(from rawValue: Any?) -> String? {
        if let str = rawValue as? String {
            return str
        }
        if let lines = rawValue as? [String] {
            return lines.joined(separator: "\n")
        }
        return nil
    }

    static func normalizeEntry(header rawHeader: String, rawBody: String) -> ParsedSectionEntry? {
        let trimmedHeader = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHeader.isEmpty else { return nil }

        let isMaster: Bool
        let bareName: String
        let canonicalHeader: String
        if trimmedHeader.hasPrefix("{") && trimmedHeader.hasSuffix("}") && trimmedHeader.count > 2 {
            isMaster = true
            bareName = String(trimmedHeader.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            canonicalHeader = "{\(bareName)}"
        } else if trimmedHeader.hasPrefix("[") && trimmedHeader.hasSuffix("]") && trimmedHeader.count > 2 {
            isMaster = false
            bareName = String(trimmedHeader.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            canonicalHeader = "[\(bareName)]"
        } else {
            isMaster = false
            bareName = trimmedHeader
            canonicalHeader = "[\(bareName)]"
        }
        guard !bareName.isEmpty else { return nil }

        var lines = rawBody
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let first = lines.first {
            if first == canonicalHeader || first.caseInsensitiveCompare(canonicalHeader) == .orderedSame {
                lines.removeFirst()
            } else if isMaster, first == "{\(bareName)}" {
                lines.removeFirst()
            } else if !isMaster, first == "[\(bareName)]" {
                lines.removeFirst()
            }
        }
        guard !lines.isEmpty else { return nil }
        return ParsedSectionEntry(
            header: canonicalHeader,
            dedupKey: "\(isMaster ? "M" : "C"):\(bareName.lowercased())",
            isMaster: isMaster,
            body: lines.joined(separator: "\n")
        )
    }
}
