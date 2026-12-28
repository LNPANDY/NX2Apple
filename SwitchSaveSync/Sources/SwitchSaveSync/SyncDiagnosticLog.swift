import Foundation

/// Thread-safe, bounded dual-file rotating, strictly redacted, exportable local diagnostic log.
/// Never logs keys, pairing codes, tokens, or save contents and never uploads remotely.
public final class SyncDiagnosticLog: @unchecked Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public let ts: String
        public let level: String
        public let component: String
        public let opID: String?
        public let event: String
        public let trigger: String?
        public let durationMs: Int?
        public let fields: [String: String]?
    }

    public static let defaultMaxFileBytes: Int = 512 * 1024 // 2 * 512 KB = 1 MB cap

    public let logFileURL: URL
    public let rotatedLogFileURL: URL
    public let maxFileBytes: Int
    private let queue = DispatchQueue(label: "org.nx2apple.sync-diagnostic-log", qos: .utility)
    private let iso = ISO8601DateFormatter()
    private let nowProvider: @Sendable () -> Date

    public init(
        logFileURL: URL,
        maxFileBytes: Int = SyncDiagnosticLog.defaultMaxFileBytes,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.logFileURL = logFileURL
        self.rotatedLogFileURL = URL(fileURLWithPath: logFileURL.path + ".1")
        self.maxFileBytes = max(4 * 1024, maxFileBytes)
        self.nowProvider = now
        self.iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    /// Appends a structured event with automatic key and value redaction, rotating when needed.
    public func record(
        level: String = "info",
        component: String,
        event: String,
        opID: String? = nil,
        trigger: String? = nil,
        durationMs: Int? = nil,
        fields: [String: String] = [:]
    ) {
        let timestamp = iso.string(from: nowProvider())
        let safeOp = opID.map { Self.sanitizeValue(key: "opID", value: $0) }
        let safeTrigger = trigger.map { Self.sanitizeValue(key: "trigger", value: $0) }
        var safeFields: [String: String]? = nil
        if !fields.isEmpty {
            var dict: [String: String] = [:]
            dict.reserveCapacity(fields.count)
            for (k, v) in fields {
                dict[k] = Self.sanitizeValue(key: k, value: v)
            }
            safeFields = dict
        }
        let entry = Entry(
            ts: timestamp,
            level: level,
            component: component,
            opID: safeOp,
            event: event,
            trigger: safeTrigger,
            durationMs: durationMs,
            fields: safeFields
        )
        queue.sync {
            self.appendLocked(entry)
        }
    }

    /// Reads the active log (including `.1` backup) and exports entries in chronological order.
    public func readCombinedText() -> String {
        queue.sync {
            let fm = FileManager.default
            var parts: [String] = []
            if fm.fileExists(atPath: rotatedLogFileURL.path),
               let oldData = try? Data(contentsOf: rotatedLogFileURL),
               let oldStr = String(data: oldData, encoding: .utf8), !oldStr.isEmpty {
                parts.append(oldStr)
            }
            if fm.fileExists(atPath: logFileURL.path),
               let curData = try? Data(contentsOf: logFileURL),
               let curStr = String(data: curData, encoding: .utf8), !curStr.isEmpty {
                parts.append(curStr)
            }
            return parts.joined()
        }
    }

    public func export(to destinationURL: URL) throws {
        let text = readCombinedText()
        let parent = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        guard let data = text.data(using: .utf8) else { return }
        try data.write(to: destinationURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
    }

    public func clear() {
        queue.sync {
            let fm = FileManager.default
            try? fm.removeItem(at: logFileURL)
            try? fm.removeItem(at: rotatedLogFileURL)
        }
    }

    private func appendLocked(_ entry: Entry) {
        let fm = FileManager.default
        let dir = logFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var lineData = try? encoder.encode(entry) else { return }
        lineData.append(0x0A)

        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? NSNumber,
           size.intValue + lineData.count > maxFileBytes {
            try? fm.removeItem(at: rotatedLogFileURL)
            try? fm.moveItem(at: logFileURL, to: rotatedLogFileURL)
        }

        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: lineData, attributes: [.posixPermissions: 0o600])
            return
        }
        guard let handle = try? FileHandle(forWritingTo: logFileURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: lineData)
        } catch {
            // Diagnostic log write failures must never break primary workflows
        }
    }

    // MARK: - Strict redaction rules

    private static let sensitiveKeyTokens = [
        "key", "secret", "token", "pin", "code", "psk", "nonce",
        "salt", "cert", "password", "passwd", "auth", "cookie",
        "bookmark", "payload", "savecontent", "content", "ciphertext"
    ]

    private static let longHexRegex = try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{32,}\b"#)
    private static let pinDigitsRegex = try! NSRegularExpression(pattern: #"(?i)("?(?:pin|code|pair_code|passcode)"?\s*[=:]\s*"?)[0-9]{4,8}\b"#)
    private static let userHomeRegex = try! NSRegularExpression(pattern: #"/Users/[^/\s"']+"#)

    /// Redacts any field value: sensitive keys become `<redacted>`, and non-sensitive values mask long hex keys/hashes and pairing codes.
    public static func sanitizeValue(key: String, value: String) -> String {
        let lowerKey = key.lowercased()
        let isHashKey = lowerKey == "hash" || lowerKey.hasSuffix("hash") || lowerKey == "localhash" || lowerKey == "switchhash" || lowerKey == "cloudhash"
        if isHashKey {
            // Keep only the first 12 characters as a short correlation fingerprint instead of the full digest
            return value.count > 12 ? String(value.prefix(12)) + ".." : value
        }
        for token in sensitiveKeyTokens where lowerKey.contains(token) {
            return "<redacted>"
        }
        var out = value
        if out.count > 240 {
            out = String(out.prefix(240)) + "..."
        }
        out = pinDigitsRegex.stringByReplacingMatches(
            in: out,
            range: NSRange(out.startIndex..., in: out),
            withTemplate: "$1<redacted>"
        )
        out = userHomeRegex.stringByReplacingMatches(
            in: out,
            range: NSRange(out.startIndex..., in: out),
            withTemplate: "/Users/<redacted>"
        )
        out = longHexRegex.stringByReplacingMatches(
            in: out,
            range: NSRange(out.startIndex..., in: out),
            withTemplate: "<hex-redacted>"
        )
        return out
    }
}
