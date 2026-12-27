import CryptoKit
import Foundation
import NXCore

/// R3-02 + R3-03: Strict manifest parsing, error classification, per-path/content-digest drift checks, and `.size` freezing for Apple device transfers.
extension SaveTransfer {
    /// R3-03 + R4-01 + R5-01: Treats a target as empty only when `devicectl` explicitly reports the target path missing.
    /// - Prefers structured `--json-output` errors (`com.apple.dt.CoreDeviceError 7001` with underlying `NSCocoaErrorDomain 260` / `NSPOSIXErrorDomain 2` and exact `NSFilePath`).
    /// - Text fallback matches exact fatal container/domain/app phrases to avoid false positives on metadata lines.
    /// - Disconnects, lock screens, permissions, read errors, missing container/app, child ENOENT, timeouts, or ambiguous errors return `false` to refuse writes.
    static func isMissingSubdirectoryError(
        _ rawOutput: String,
        requestedPath: String? = nil,
        jsonOutput: Data? = nil
    ) -> Bool {
        if let jsonOutput,
           let structuredDecision = classifyStructuredMissingSubdirectoryError(jsonOutput, requestedPath: requestedPath) {
            return structuredDecision
        }

        let lower = rawOutput.lowercased()
        let fatalHints = [
            "unable to read", "failed to read", "cannot read", "failed to list", "unable to list",
            "not connected", "disconnected", "locked", "passcode",
            "timed out", "timeout", "permission", "denied", "unauthorized",
            "broken pipe", "invalid", "corrupt",
            "device not found", "no device", "unknown device",
            "container not found", "no such container", "container missing", "missing container",
            "unknown container", "failed to get container", "unable to get container",
            "domain not found", "unknown domain", "unsupported domain",
            "application not found", "application is not installed", "no matching application",
            "app not installed", "bundle not found", "unknown bundle", "no such bundle",
            "could not connect", "failed to connect", "transport", "i/o error"
        ]
        if fatalHints.contains(where: { lower.contains($0) }) { return false }

        let explicitMissingPathHints = [
            "no such file",
            "does not exist",
            "doesn't exist",
            "enoent",
            "cocoa error 260",
            "nscocoaerrordomain error 260",
            "nsposixerrordomain error 2",
            "code=260",
            "file not found",
            "directory not found",
            "path not found",
            "cannot find path",
            "cannot find the path"
        ]
        guard explicitMissingPathHints.contains(where: { lower.contains($0) }) else {
            return false
        }
        // R5-01: Normalize any `Documents/...` or container path in error text and compare exact boundaries so child ENOENT never masquerades as a missing root.
        if let requestedPath, !requestedPath.isEmpty {
            let expected = normalizeDeviceRelativePath(requestedPath)
            let mentionedPaths = extractDeviceRelativePaths(from: lower)
            if !mentionedPaths.isEmpty {
                guard mentionedPaths.allSatisfy({ $0 == expected }) else {
                    return false
                }
            }
        }
        return true
    }

    /// Parses structured `devicectl --json-output` errors on non-zero exit.
    /// Returns `true`/`false` only when top-level `error` exists, otherwise `nil` to fall back to text checks.
    private static func classifyStructuredMissingSubdirectoryError(_ data: Data, requestedPath: String?) -> Bool? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let topError = root["error"] as? [String: Any] else {
            return nil
        }

        guard let topDomain = topError["domain"] as? String,
              topDomain == "com.apple.dt.CoreDeviceError",
              (topError["code"] as? NSNumber)?.intValue == 7001 else {
            return false
        }

        // Walk the entire underlying error chain requiring explicit ENOENT codes (NSCocoaErrorDomain 260 or NSPOSIXErrorDomain 2) at every level.
        var underlyingErrors: [[String: Any]] = []
        var cursor = topError
        for _ in 0..<12 {
            guard let userInfo = cursor["userInfo"] as? [String: Any],
                  let rawUnderlying = userInfo["NSUnderlyingError"] as? [String: Any] else {
                break
            }
            let nextError = (rawUnderlying["error"] as? [String: Any]) ?? rawUnderlying
            guard nextError["domain"] is String else { break }
            underlyingErrors.append(nextError)
            cursor = nextError
        }

        guard !underlyingErrors.isEmpty else { return false }
        for err in underlyingErrors {
            let domain = err["domain"] as? String ?? ""
            let code = (err["code"] as? NSNumber)?.intValue
            let isExplicitMissing = (domain == "NSCocoaErrorDomain" && code == 260)
                || (domain == "NSPOSIXErrorDomain" && code == 2)
            if !isExplicitMissing {
                return false
            }
        }

        if let requestedPath, !requestedPath.isEmpty {
            let expected = normalizeDeviceRelativePath(requestedPath)
            let topUserInfo = topError["userInfo"] as? [String: Any]
            guard let rawTopPath = extractDevicectlStringValue(topUserInfo?["NSFilePath"]),
                  let normalizedTopPath = extractNormalizedDeviceRelativePath(fromSinglePath: rawTopPath),
                  normalizedTopPath == expected else {
                return false
            }

            // Cross-check physical paths/URLs inside underlying errors so child paths cannot spoof a missing root.
            for err in underlyingErrors {
                guard let info = err["userInfo"] as? [String: Any] else { continue }
                for key in ["NSFilePath", "NSURL"] {
                    if let rawVal = extractDevicectlStringValue(info[key]),
                       let normalized = extractNormalizedDeviceRelativePath(fromSinglePath: rawVal),
                       normalized != expected {
                        return false
                    }
                }
            }
        }

        return true
    }

    private static func extractDevicectlStringValue(_ raw: Any?) -> String? {
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = raw as? [String: Any] {
            for key in ["string", "url"] {
                if let str = dict[key] as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }

    private static func extractNormalizedDeviceRelativePath(fromSinglePath rawPath: String) -> String? {
        let decoded = rawPath.removingPercentEncoding ?? rawPath
        let lowered = decoded.lowercased()
        let extracted = extractDeviceRelativePaths(from: lowered)
        if let first = extracted.first {
            return first
        }
        let normalized = normalizeDeviceRelativePath(decoded)
        return normalized.isEmpty ? nil : normalized
    }

    private static func normalizeDeviceRelativePath(_ path: String) -> String {
        path.lowercased()
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
            .joined(separator: "/")
    }

    private static func extractDeviceRelativePaths(from lowercasedOutput: String) -> [String] {
        // Match relative `Documents/...`, leading-slash `/Documents/...`, and full container `/private/var/mobile/Containers/Data/Application/<UUID>/Documents/...` paths.
        guard let regex = try? NSRegularExpression(pattern: #"(?<![a-z0-9_.-])documents/[^\s"'`,:;)}\]]+"#) else {
            return []
        }
        let ns = lowercasedOutput as NSString
        let matches = regex.matches(in: lowercasedOutput, range: NSRange(location: 0, length: ns.length))
        let trimChars = CharacterSet(charactersIn: ".,;:'\"()[]{}/")
        return matches.compactMap { match in
            let raw = ns.substring(with: match.range).trimmingCharacters(in: trimChars)
            let norm = normalizeDeviceRelativePath(raw)
            return norm.isEmpty ? nil : norm
        }
    }

    /// R3-03: Strictly parses `devicectl device info files --json-output`.
    /// - Requires top-level `result` and `result.files` array; returns `nil` if either is missing.
    /// - Counts non-directory entries even without `modificationDate`/`lastModDate` so files are never skipped as empty.
    static func parseListingDetailed(
        _ data: Data,
        folderPrefix: String
    ) -> (files: Int, newest: Date?, manifest: [FileManifestEntry])? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let topFiles = result["files"] as? [[String: Any]] else {
            return nil
        }

        var files = 0
        var newest: Date?
        var manifest: [FileManifestEntry] = []
        var malformed = false

        func walkEntries(_ entries: [[String: Any]], pathStack: [String]) {
            for dict in entries {
                if malformed { return }
                if let rawMeta = dict["metadata"], !(rawMeta is NSNull), !(rawMeta is [String: Any]) {
                    malformed = true
                    return
                }
                if let rawRes = dict["resources"], !(rawRes is NSNull), !(rawRes is [String: Any]) {
                    malformed = true
                    return
                }
                let metadata = dict["metadata"] as? [String: Any]
                let resources = dict["resources"] as? [String: Any]
                let rawName = (dict["relativePath"] as? String)
                    ?? (dict["name"] as? String)
                    ?? (dict["path"] as? String)
                guard let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                    malformed = true
                    return
                }

                let normalizedComponents = name
                    .split(separator: "/")
                    .map(String.init)
                    .filter { !$0.isEmpty && $0 != "." }
                guard !normalizedComponents.isEmpty else {
                    malformed = true
                    return
                }
                let nextStack: [String] = {
                    if name.contains("/") {
                        return normalizedComponents
                    }
                    return pathStack + normalizedComponents
                }()

                // R4-01 + R5-01: Reject the entire manifest if children/files/contents exists (including explicit null) with a non-array value.
                var nestedChildren: [[String: Any]]?
                var hasNestedKey = false
                for nestedKey in ["files", "children", "contents"] {
                    if let rawNested = dict[nestedKey] {
                        if rawNested is NSNull {
                            malformed = true
                            return
                        }
                        hasNestedKey = true
                        guard let parsedNested = rawNested as? [[String: Any]] else {
                            malformed = true
                            return
                        }
                        if nestedChildren == nil {
                            nestedChildren = parsedNested
                        } else {
                            nestedChildren?.append(contentsOf: parsedNested)
                        }
                    }
                }

                let kind = ["fileType", "type", "kind"]
                    .compactMap { dict[$0] as? String }
                    .joined()
                    .lowercased()
                let explicitlyFile = (!kind.isEmpty && !kind.contains("dir") && (kind.contains("file") || kind.contains("regular")))
                    || (resources?["isDirectory"] as? Bool == false)
                let explicitlyDir = kind.contains("dir") || (resources?["isDirectory"] as? Bool == true)

                // R4-01: Reject contradictory entries (marked as regular file with children, or claiming both directory and file).
                if (explicitlyFile && (hasNestedKey || explicitlyDir)) {
                    malformed = true
                    return
                }

                let isDir = explicitlyDir || hasNestedKey

                if isDir {
                    if let nestedChildren {
                        walkEntries(nestedChildren, pathStack: nextStack)
                    }
                    continue
                }

                // R3-03: Always include regular files even when modificationDate / lastModDate is absent.
                files += 1
                let rawMod = dict["modificationDate"]
                    ?? metadata?["modificationDate"]
                    ?? metadata?["lastModDate"]
                let modDate = rawMod.flatMap { date($0) }
                if let modDate {
                    newest = max(newest ?? modDate, modDate)
                }
                let rawSize = (dict["size"] as? NSNumber)
                    ?? (metadata?["size"] as? NSNumber)
                    ?? (resources?["fileSize"] as? NSNumber)
                let rel = ([folderPrefix] + nextStack).filter { !$0.isEmpty }.joined(separator: "/")
                manifest.append(FileManifestEntry(
                    path: rel,
                    size: rawSize?.uint64Value,
                    modified: modDate
                ))
            }
        }

        walkEntries(topFiles, pathStack: [])
        if malformed { return nil }
        return (files, newest, manifest)
    }

    /// R3-03: Computes exact `(relativePath -> byteSize)` and full content SHA-256 across the staged device save directory.
    /// `folderPairs` maps `(logicalFolderName, stagedSubdirName)` so slots like `save_user<N>` match manifest paths.
    static func inspectStagedDeviceDirectory(
        in stagedRoot: URL,
        folderPairs: [(logical: String, staged: String)]
    ) -> (fileSizes: [String: UInt64], sha256: String)? {
        let fm = FileManager.default
        var fileSizes: [String: UInt64] = [:]
        var orderedFiles: [(relPath: String, url: URL, size: UInt64)] = []

        for pair in folderPairs {
            let dir = stagedRoot.appendingPathComponent(pair.staged, isDirectory: true)
            guard fm.fileExists(atPath: dir.path) else { continue }
            guard let walk = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return nil }
            let basePath = dir.standardizedFileURL.path
            for case let url as URL in walk {
                guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      vals.isRegularFile == true else { continue }
                let fullPath = url.standardizedFileURL.path
                guard fullPath.hasPrefix(basePath + "/") else { return nil }
                let subRel = String(fullPath.dropFirst(basePath.count + 1))
                let logicalRel = pair.logical.isEmpty ? subRel : "\(pair.logical)/\(subRel)"
                let size = UInt64(max(0, vals.fileSize ?? 0))
                fileSizes[logicalRel] = size
                orderedFiles.append((logicalRel, url, size))
            }
        }

        orderedFiles.sort { $0.relPath < $1.relPath }
        var hasher = SHA256()
        for item in orderedFiles {
            hasher.update(data: Data(item.relPath.utf8))
            hasher.update(data: Data([0]))
            var leSize = item.size.littleEndian
            withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }
            guard let stream = InputStream(url: item.url) else { return nil }
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let n = stream.read(&buf, maxLength: buf.count)
                if n < 0 { return nil }
                if n == 0 { break }
                hasher.update(data: buf.prefix(n))
            }
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (fileSizes, hex)
    }

    /// R3-03: Matches read-back files 1-to-1 against the device manifest by exact relative path and byte size.
    /// - Prefers exact full relative path matching.
    /// - Supports flattened `devicectl --recurse` entries that provide only `name` by matching 1-to-1 within the same logical folder.
    /// - Catches wrong filenames, missing/extra files, and size changes.
    static func verifyStagedMatchesManifest(
        stagedSizes: [String: UInt64],
        expectedManifest: [FileManifestEntry]
    ) -> Bool {
        guard stagedSizes.count == expectedManifest.count else { return false }
        var remaining = stagedSizes
        var unresolvedFlat: [FileManifestEntry] = []

        for entry in expectedManifest {
            if let actualSize = remaining[entry.path] {
                if let expectedSize = entry.size, actualSize != expectedSize {
                    return false
                }
                remaining.removeValue(forKey: entry.path)
            } else {
                unresolvedFlat.append(entry)
            }
        }

        for entry in unresolvedFlat {
            let comps = entry.path.split(separator: "/").map(String.init)
            // Match `<folder>/.../<basename>` only when the manifest item is a flat `<folder>/<basename>` entry.
            guard comps.count == 2 else { return false }
            let folderPrefix = comps[0] + "/"
            let fileName = comps[1]
            let matchKey = remaining.keys.sorted().first { key in
                guard key.hasPrefix(folderPrefix) else { return false }
                let base = (key as NSString).lastPathComponent
                guard base == fileName else { return false }
                if let expectedSize = entry.size, remaining[key] != expectedSize {
                    return false
                }
                return true
            }
            guard let matched = matchKey else { return false }
            remaining.removeValue(forKey: matched)
        }

        return remaining.isEmpty
    }

    /// R3-03: Computes a read-only content digest of the device's existing save before confirmation.
    /// Returns `nil` when empty, or the full content SHA-256 so lock-time verification catches same-size/same-mtime edits.
    func snapshotDeviceContentDigest(at base: String, folders: [String]) throws -> String? {
        guard !folders.isEmpty else { return nil }
        let fm = FileManager.default
        let probeDir = scratch.appendingPathComponent(".nx-device-digest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: probeDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: probeDir) }
        var pairs: [(logical: String, staged: String)] = []
        for f in folders {
            try copyFrom(base + "/" + f, to: probeDir.appendingPathComponent(f, isDirectory: true))
            pairs.append((logical: f, staged: f))
        }
        guard let inspected = Self.inspectStagedDeviceDirectory(in: probeDir, folderPairs: pairs) else {
            throw Failure.device("Failed to compute device save content digest")
        }
        return inspected.sha256
    }

    /// R3-02: Copies matching sibling quota files (`.size` / `_device.size`) into the frozen Mac source root
    /// so `CloudSaveCheck.localSave` hashes the exact same scope on source and frozen copies.
    /// Note: `devicectl copy to` still sends only `here.folders` and never overwrites `.size` files on the device.
    static func copyValidSizeRecords(
        from sourceRoot: URL,
        to frozenPrimary: URL,
        includeDevice: Bool,
        fileManager fm: FileManager
    ) throws {
        let count = includeDevice ? 2 : 1
        for i in 0..<count {
            let srcPath = CloudSaveCheck.sizeFilePath(save: sourceRoot, index: i)
            switch CloudSaveCheck.readSizeRecord(at: srcPath) {
            case .ioError:
                throw Failure.authorizationStale
            case .absentOrInvalid:
                continue
            case .loaded:
                let dstPath = CloudSaveCheck.sizeFilePath(save: frozenPrimary, index: i)
                if fm.fileExists(atPath: dstPath) {
                    try fm.removeItem(atPath: dstPath)
                }
                try fm.copyItem(atPath: srcPath, toPath: dstPath)
            }
        }
    }
}
