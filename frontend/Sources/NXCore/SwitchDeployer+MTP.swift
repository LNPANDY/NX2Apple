import Darwin
import Foundation

/// MTP directory entry used by `Walk` read-back and file size checks.
package struct SwitchMTPFileEntry: Equatable, Sendable {
    package var name: String
    package var fullPath: String
    package var size: UInt64
    package var isFolder: Bool

    package init(name: String, fullPath: String, size: UInt64, isFolder: Bool) {
        self.name = name
        self.fullPath = fullPath
        self.size = size
        self.isFolder = isFolder
    }
}

/// Testable DBI MTP transport abstraction.
package protocol SwitchMTPTransport: Sendable {
    func connect() throws
    func disconnect()
    func fileExists(remotePath: String) throws -> Bool
    func makeDirectory(remotePath: String) throws
    func uploadFile(localURL: URL, remotePath: String) throws
    func listDirectory(remotePath: String) throws -> [SwitchMTPFileEntry]
    /// Reads raw remote bytes under a strict per-path byte limit (CR-26/CR-27/CR-21: no UTF-8 guessing, rejects oversize).
    func readRemoteFileData(remotePath: String, maxBytes: UInt64) throws -> Data?
    /// Text-reading wrapper for legacy callers.
    func readSmallTextFile(remotePath: String) throws -> String?
}

package extension SwitchMTPTransport {
    func listDirectory(remotePath: String) throws -> [SwitchMTPFileEntry] { [] }
    func readRemoteFileData(remotePath: String, maxBytes: UInt64) throws -> Data? {
        guard let text = try readSmallTextFile(remotePath: remotePath) else { return nil }
        let data = Data(text.utf8)
        guard UInt64(data.count) <= maxBytes else {
            throw SwitchDeployFailure.mtpOperationFailed("Remote file \(remotePath) exceeds byte limit (\(maxBytes)).")
        }
        return data
    }
    func readSmallTextFile(remotePath: String) throws -> String? { nil }
}

private final class KalamCallbackSlot: @unchecked Sendable {
    static let shared = KalamCallbackSlot()
    let lock = NSLock()
    var lastResult: String?
    /// Go cgo shared libraries must never be dlclose'd and dlopen'd again; cache handles permanently per path for process lifetime.
    var cachedHandles: [String: UnsafeMutableRawPointer] = [:]

    func loadLibrary(path: String) throws -> UnsafeMutableRawPointer {
        lock.lock()
        defer { lock.unlock() }
        if let existing = cachedHandles[path] {
            return existing
        }
        guard FileManager.default.fileExists(atPath: path) else {
            throw SwitchDeployFailure.mtpLibraryUnavailable(path)
        }
        guard let h = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE) else {
            let reason = dlerror().map { String(cString: $0) } ?? "dlopen failed"
            throw SwitchDeployFailure.mtpLibraryUnavailable(reason)
        }
        cachedHandles[path] = h
        return h
    }
}

private let kalamOnDoneCallback: @convention(c) (UnsafePointer<CChar>?) -> Void = { ptr in
    KalamCallbackSlot.shared.lastResult = ptr.map { String(cString: $0) }
}

private let kalamNoOpCallback: @convention(c) (UnsafePointer<CChar>?) -> Void = { _ in }

/// DBI MTP transport backed by bundled OpenMTP `kalam.dylib` / `kalam-seg5.dylib`.
package final class OpenMTPKalamTransport: SwitchMTPTransport, @unchecked Sendable {
    package static let legacyDylibPath = "/Applications/OpenMTP.app/Contents/Resources/bin/arm64/kalam.dylib"
    package static let seg5DylibPath = "/Applications/OpenMTP.app/Contents/Resources/bin/arm64/kalam-seg5.dylib"

    package static var defaultDylibPath: String {
        let fm = FileManager.default
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 {
            if fm.fileExists(atPath: seg5DylibPath) { return seg5DylibPath }
            return legacyDylibPath
        }
        if fm.fileExists(atPath: legacyDylibPath) { return legacyDylibPath }
        return seg5DylibPath
    }

    private let dylibPath: String
    private let selectedStorageID: UInt32?
    private var handle: UnsafeMutableRawPointer?
    package private(set) var storageID: UInt32 = 0

    private typealias CallbackFn = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias ZeroArgFn = @convention(c) (CallbackFn) -> Void
    private typealias OneArgFn = @convention(c) (UnsafePointer<CChar>, CallbackFn) -> Void
    private typealias TransferFn = @convention(c) (UnsafePointer<CChar>, CallbackFn, CallbackFn, CallbackFn) -> Void

    package init(dylibPath: String? = nil, selectedStorageID: UInt32? = nil) {
        self.dylibPath = dylibPath ?? Self.defaultDylibPath
        self.selectedStorageID = selectedStorageID
    }

    package static var isAvailableOnThisMac: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: seg5DylibPath) || fm.fileExists(atPath: legacyDylibPath)
    }

    private func invokeZeroArg(_ symbol: String) throws -> String {
        guard let h = handle, let sym = dlsym(h, symbol) else {
            throw SwitchDeployFailure.mtpLibraryUnavailable("Missing kalam symbol: \(symbol)")
        }
        let fn = unsafeBitCast(sym, to: ZeroArgFn.self)
        KalamCallbackSlot.shared.lock.lock()
        defer { KalamCallbackSlot.shared.lock.unlock() }
        KalamCallbackSlot.shared.lastResult = nil
        fn(kalamOnDoneCallback)
        return KalamCallbackSlot.shared.lastResult ?? ""
    }

    private func invokeOneArg(_ symbol: String, payload: [String: Any]) throws -> String {
        guard let h = handle, let sym = dlsym(h, symbol) else {
            throw SwitchDeployFailure.mtpConnectionFailed("MTP not connected or missing symbol: \(symbol)")
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let json = String(decoding: data, as: UTF8.self)
        let fn = unsafeBitCast(sym, to: OneArgFn.self)
        KalamCallbackSlot.shared.lock.lock()
        defer { KalamCallbackSlot.shared.lock.unlock() }
        KalamCallbackSlot.shared.lastResult = nil
        json.withCString { ptr in
            fn(ptr, kalamOnDoneCallback)
        }
        return KalamCallbackSlot.shared.lastResult ?? ""
    }

    private func invokeTransfer(_ symbol: String, payload: [String: Any]) throws -> String {
        guard let h = handle, let sym = dlsym(h, symbol) else {
            throw SwitchDeployFailure.mtpConnectionFailed("MTP not connected or missing symbol: \(symbol)")
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let json = String(decoding: data, as: UTF8.self)
        let fn = unsafeBitCast(sym, to: TransferFn.self)
        KalamCallbackSlot.shared.lock.lock()
        defer { KalamCallbackSlot.shared.lock.unlock() }
        KalamCallbackSlot.shared.lastResult = nil
        json.withCString { ptr in
            fn(ptr, kalamNoOpCallback, kalamNoOpCallback, kalamOnDoneCallback)
        }
        return KalamCallbackSlot.shared.lastResult ?? ""
    }

    package func connect() throws {
        handle = try KalamCallbackSlot.shared.loadLibrary(path: dylibPath)

        let initJSON = try invokeZeroArg("Initialize")
        if let err = Self.extractKalamError(from: initJSON) {
            disconnect()
            throw SwitchDeployFailure.mtpConnectionFailed(err)
        }

        let storagesJSON = try invokeZeroArg("FetchStorages")
        if let err = Self.extractKalamError(from: storagesJSON) {
            disconnect()
            throw SwitchDeployFailure.mtpConnectionFailed(err)
        }
        if let parsed = Self.pickSDStorageID(fromKalamJSON: storagesJSON, selectedStorageID: selectedStorageID) {
            storageID = parsed
        } else {
            disconnect()
            throw SwitchDeployFailure.mtpConnectionFailed("Switch SD card storage not found in DBI MTP responder.")
        }
    }

    package func disconnect() {
        if let h = handle {
            if dlsym(h, "Dispose") != nil {
                _ = try? invokeZeroArg("Dispose")
            }
            handle = nil
        }
        storageID = 0
    }

    package func deleteFile(remotePath: String) throws {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let raw = try invokeOneArg("DeleteFile", payload: [
            "storageId": Int(storageID),
            "files": [normalized],
        ])
        if let err = Self.extractKalamError(from: raw) {
            throw SwitchDeployFailure.mtpOperationFailed(err)
        }
    }

    package func fileExists(remotePath: String) throws -> Bool {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let raw = try invokeOneArg("FileExists", payload: [
            "storageId": Int(storageID),
            "files": [normalized],
        ])
        if let err = Self.extractKalamError(from: raw) {
            throw SwitchDeployFailure.mtpOperationFailed(err)
        }
        return try Self.parseFileExists(fromKalamJSON: raw, remotePath: normalized)
    }

    package func makeDirectory(remotePath: String) throws {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let raw = try invokeOneArg("MakeDirectory", payload: [
            "storageId": Int(storageID),
            "fullPath": normalized,
        ])
        if let err = Self.extractKalamError(from: raw) {
            let lower = err.lowercased()
            if !lower.contains("exist") {
                throw SwitchDeployFailure.mtpOperationFailed(err)
            }
        }
    }

    package func uploadFile(localURL: URL, remotePath: String) throws {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let parent = (normalized as NSString).deletingLastPathComponent
        let destination = parent.isEmpty ? "/" : parent
        let raw = try invokeTransfer("UploadFiles", payload: [
            "storageId": Int(storageID),
            "sources": [localURL.path],
            "destination": destination,
            "preprocessFiles": false,
        ])
        try Self.validateKalamTransferResponse(raw, operation: "UploadFiles")
    }

    package func listDirectory(remotePath: String) throws -> [SwitchMTPFileEntry] {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let raw = try invokeOneArg("Walk", payload: [
            "storageId": Int(storageID),
            "fullPath": normalized,
            "recursive": false,
            "skipDisallowedFiles": false,
            "skipHiddenFiles": false,
        ])
        if let err = Self.extractKalamError(from: raw) {
            throw SwitchDeployFailure.mtpOperationFailed(err)
        }
        return try Self.parseWalkEntries(fromKalamJSON: raw)
    }

    /// Pulls a remote file via Kalam `DownloadFiles` into a temp folder, reads raw bytes under the cap, and cleans up immediately.
    package func readRemoteFileData(remotePath: String, maxBytes: UInt64) throws -> Data? {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("nx2apple-mtp-read-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let raw = try invokeTransfer("DownloadFiles", payload: [
            "storageId": Int(storageID),
            "sources": [normalized],
            "destination": tempDir.path,
            "preprocessFiles": false,
        ])
        try Self.validateKalamTransferResponse(raw, operation: "DownloadFiles")
        return try Self.readDownloadedFileData(in: tempDir, remotePath: normalized, maxBytes: maxBytes, fm: fm)
    }

    package func readSmallTextFile(remotePath: String) throws -> String? {
        guard let data = try readRemoteFileData(remotePath: remotePath, maxBytes: 64 * 1024) else {
            return nil
        }
        guard let utf8 = String(data: data, encoding: .utf8) else {
            throw SwitchDeployFailure.mtpOperationFailed("Remote file \(remotePath) is not valid UTF-8 text.")
        }
        return utf8
    }

    /// Locates and reads raw bytes produced by Kalam `DownloadFiles` (flat or nested layout, strict byte cap, no UTF-8 guessing).
    package static func readDownloadedFileData(
        in destinationDir: URL,
        remotePath: String,
        maxBytes: UInt64,
        fm: FileManager = .default
    ) throws -> Data? {
        let normalized = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let fileName = (normalized as NSString).lastPathComponent
        let flatCandidate = destinationDir.appendingPathComponent(fileName, isDirectory: false)
        let relPath = normalized.hasPrefix("/") ? String(normalized.dropFirst()) : normalized
        let nestedCandidate = destinationDir.appendingPathComponent(relPath, isDirectory: false)

        let downloaded: URL
        if fm.fileExists(atPath: flatCandidate.path) {
            downloaded = flatCandidate
        } else if fm.fileExists(atPath: nestedCandidate.path) {
            downloaded = nestedCandidate
        } else {
            return nil
        }

        let attrs = try fm.attributesOfItem(atPath: downloaded.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard size <= maxBytes else {
            throw SwitchDeployFailure.mtpOperationFailed("Remote file \(normalized) exceeds byte limit (\(maxBytes) bytes).")
        }
        return try Data(contentsOf: downloaded)
    }

    package static func readDownloadedSmallFile(
        in destinationDir: URL,
        remotePath: String,
        maxBytes: UInt64 = 64 * 1024,
        fm: FileManager = .default
    ) throws -> String? {
        guard let data = try readDownloadedFileData(in: destinationDir, remotePath: remotePath, maxBytes: maxBytes, fm: fm) else {
            return nil
        }
        guard let utf8 = String(data: data, encoding: .utf8) else {
            throw SwitchDeployFailure.mtpOperationFailed("Remote file \(remotePath) is not valid UTF-8 text.")
        }
        return utf8
    }

    /// CR-21: Strictly validates Kalam JSON responses; rejects bad/empty JSON, non-dictionaries, errors, or ok=false.
    package static func extractKalamError(from json: String) -> String? {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Empty Kalam MTP response."
        }
        guard let data = trimmed.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "Malformed Kalam MTP JSON response."
        }
        if let err = dict["error"] as? String, !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return err
        }
        if let errType = dict["errorType"] as? String, !errType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Kalam MTP errorType=\(errType)"
        }
        if let ok = dict["ok"] as? Bool, !ok {
            return "Kalam MTP operation reported ok=false."
        }
        if let status = (dict["status"] as? String)?.lowercased(), status == "error" || status == "failed" {
            return "Kalam MTP operation reported status=\(status)."
        }
        return nil
    }

    /// CR-21: Allowlists valid `UploadFiles` / `DownloadFiles` success payloads,
    /// rejecting `{}`, `{"data":false}`, missing `"data"`, or unrecognized forms.
    package static func validateKalamTransferResponse(_ json: String, operation: String) throws {
        if let err = extractKalamError(from: json) {
            throw SwitchDeployFailure.mtpOperationFailed("\(operation) failed: \(err)")
        }
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned malformed JSON.")
        }
        guard let payload = dict["data"] else {
            throw SwitchDeployFailure.mtpOperationFailed("\(operation) response missing required 'data' confirmation.")
        }
        func isJSONBool(_ value: Any) -> Bool {
            CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
        }

        func isValidTransferItemObject(_ obj: [String: Any]) -> Bool {
            guard !obj.isEmpty else { return false }
            if let innerErr = obj["error"] as? String, !innerErr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
            if let innerErrType = obj["errorType"] as? String, !innerErrType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
            // CR-21: Require all boolean success flags to be true; reject explicit false values.
            let boolOutcomeKeys = ["ok", "success", "uploaded", "downloaded", "transferred"]
            var hasPositiveConfirmation = false
            for key in boolOutcomeKeys {
                if let val = obj[key] {
                    if isJSONBool(val), let b = val as? Bool {
                        guard b else { return false }
                        hasPositiveConfirmation = true
                    } else if let n = val as? NSNumber {
                        guard n.int64Value > 0 else { return false }
                        hasPositiveConfirmation = true
                    } else {
                        return false
                    }
                }
            }
            if let statusVal = obj["status"] {
                guard let status = (statusVal as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      status == "ok" || status == "success" || status == "done" || status == "completed" else {
                    return false
                }
                hasPositiveConfirmation = true
            }
            for strKey in ["name", "path", "fullpath", "fullPath"] {
                if let val = obj[strKey] {
                    guard let s = val as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return false
                    }
                    hasPositiveConfirmation = true
                }
            }
            for numKey in ["size", "bytes", "files"] {
                if let val = obj[numKey] {
                    guard !isJSONBool(val), let n = val as? NSNumber, n.int64Value > 0 else {
                        return false
                    }
                    hasPositiveConfirmation = true
                }
            }
            return hasPositiveConfirmation
        }

        if let flag = payload as? Bool {
            guard flag else {
                throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned data=false.")
            }
            return
        }
        if let list = payload as? [Any] {
            guard !list.isEmpty else {
                throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned empty data list.")
            }
            for item in list {
                if let b = item as? Bool {
                    guard b else {
                        throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned false item in data list.")
                    }
                } else if let obj = item as? [String: Any] {
                    guard isValidTransferItemObject(obj) else {
                        throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned invalid or failed item object in data list.")
                    }
                } else {
                    throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned unsupported item type in data list.")
                }
            }
            return
        }
        if let obj = payload as? [String: Any] {
            guard isValidTransferItemObject(obj) else {
                throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned empty or unconfirmed data object.")
            }
            return
        }
        // Some Kalam Go endpoints return {"error":"","errorType":"","data":null} on success:
        // accept only when both error and errorType are explicitly empty strings.
        if payload is NSNull {
            let hasExplicitEmptyError = (dict["error"] as? String) == ""
            let hasExplicitEmptyErrorType = (dict["errorType"] as? String) == ""
            guard hasExplicitEmptyError && hasExplicitEmptyErrorType else {
                throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned ambiguous null data without explicit empty error fields.")
            }
            return
        }
        throw SwitchDeployFailure.mtpOperationFailed("\(operation) returned unsupported data confirmation type.")
    }

    /// CR-26: Lexically scans raw JSON bytes tracking nesting depth,
    /// matching only a unique top-level (`depth == 1`) `key` whose unescaped string literal equals `expectedLowercaseTrimmed`.
    package static func hasUniqueTopLevelPlainJSONString(
        in rawData: Data,
        key: String,
        expectedLowercaseTrimmed: String
    ) -> Bool {
        let bytes = Array(rawData)
        let n = bytes.count
        var i = 0
        func skipWS() {
            while i < n && (bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D) {
                i += 1
            }
        }
        func scanStringLiteral() -> (raw: String, hasEscape: Bool)? {
            guard i < n, bytes[i] == UInt8(ascii: "\"") else { return nil }
            i += 1
            let start = i
            var hasEscape = false
            while i < n {
                let b = bytes[i]
                if b == UInt8(ascii: "\\") {
                    hasEscape = true
                    i += 2
                    continue
                }
                if b == UInt8(ascii: "\"") {
                    let s = String(decoding: bytes[start..<i], as: UTF8.self)
                    i += 1
                    return (s, hasEscape)
                }
                i += 1
            }
            return nil
        }
        func trimASCII(_ raw: String) -> String {
            var v = raw.unicodeScalars[...]
            while let f = v.first, f.value == 0x20 || f.value == 0x09 || f.value == 0x0A || f.value == 0x0B || f.value == 0x0C || f.value == 0x0D {
                v = v.dropFirst()
            }
            while let l = v.last, l.value == 0x20 || l.value == 0x09 || l.value == 0x0A || l.value == 0x0B || l.value == 0x0C || l.value == 0x0D {
                v = v.dropLast()
            }
            return String(v)
        }

        skipWS()
        guard i < n, bytes[i] == UInt8(ascii: "{") else { return false }
        var depth = 0
        var topLevelMatches = 0
        var matchedValue = false

        while i < n {
            skipWS()
            guard i < n else { break }
            let b = bytes[i]
            if b == UInt8(ascii: "{") || b == UInt8(ascii: "[") {
                depth += 1
                i += 1
                continue
            }
            if b == UInt8(ascii: "}") || b == UInt8(ascii: "]") {
                depth -= 1
                i += 1
                if depth < 0 { return false }
                continue
            }
            if b == UInt8(ascii: "\"") {
                guard let lit = scanStringLiteral() else { return false }
                skipWS()
                // Following ':' indicates an object key
                if i < n && bytes[i] == UInt8(ascii: ":") {
                    i += 1
                    skipWS()
                    if depth == 1 && !lit.hasEscape && lit.raw == key {
                        topLevelMatches += 1
                        guard i < n, bytes[i] == UInt8(ascii: "\""), let valLit = scanStringLiteral() else {
                            return false
                        }
                        if valLit.hasEscape { return false }
                        matchedValue = (trimASCII(valLit.raw).lowercased() == expectedLowercaseTrimmed)
                    }
                }
                continue
            }
            i += 1
        }
        return depth == 0 && topLevelMatches == 1 && matchedValue
    }

    /// CR-21: Strictly parses target path existence; throws on bad JSON, missing `data`, empty array, missing target, or missing `exists` bool.
    package static func parseFileExists(fromKalamJSON json: String, remotePath: String) throws -> Bool {
        if let err = extractKalamError(from: json) {
            throw SwitchDeployFailure.mtpOperationFailed("FileExists failed: \(err)")
        }
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SwitchDeployFailure.mtpOperationFailed("Malformed FileExists JSON response.")
        }
        if let flag = dict["data"] as? Bool {
            return flag
        }
        guard let list = dict["data"] as? [[String: Any]], !list.isEmpty else {
            throw SwitchDeployFailure.mtpOperationFailed("FileExists response missing target data for \(remotePath).")
        }
        let wanted = normalizeMTPPath(remotePath)
        guard let match = list.first(where: { item in
            guard let rawPath = (item["fullpath"] as? String) ?? (item["fullPath"] as? String) ?? (item["path"] as? String) else {
                return false
            }
            return normalizeMTPPath(rawPath) == wanted
        }) else {
            throw SwitchDeployFailure.mtpOperationFailed("FileExists response did not contain entry for \(remotePath).")
        }
        guard let exists = match["exists"] as? Bool else {
            throw SwitchDeployFailure.mtpOperationFailed("FileExists entry for \(remotePath) missing boolean 'exists' field.")
        }
        return exists
    }

    private static func normalizeMTPPath(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if !p.hasPrefix("/") { p = "/" + p }
        return p
    }

    package static func parseWalkEntries(fromKalamJSON json: String) throws -> [SwitchMTPFileEntry] {
        if let err = extractKalamError(from: json) {
            throw SwitchDeployFailure.mtpOperationFailed("Walk failed: \(err)")
        }
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = dict["data"] as? [[String: Any]] else {
            throw SwitchDeployFailure.mtpOperationFailed("Malformed Walk JSON response.")
        }
        return list.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            let fullPath = (item["path"] as? String)
                ?? (item["fullPath"] as? String)
                ?? (item["fullpath"] as? String)
                ?? name
            let size = (item["size"] as? NSNumber)?.uint64Value ?? 0
            let isFolder = (item["isFolder"] as? Bool) ?? false
            return SwitchMTPFileEntry(name: name, fullPath: fullPath, size: size, isFolder: isFolder)
        }
    }

    /// Parses OpenMTP `FetchStorages` JSON (CR-21):
    /// Accepts only explicit SD card storage (or a user-selected valid storageID); never falls back to Internal Storage.
    package static func pickSDStorageID(fromKalamJSON json: String, selectedStorageID: UInt32? = nil) -> UInt32? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let list: [[String: Any]]
        if let arr = obj as? [[String: Any]] {
            list = arr
        } else if let dict = obj as? [String: Any], let arr = dict["data"] as? [[String: Any]] {
            list = arr
        } else {
            return nil
        }
        for item in list {
            let idVal = (item["Sid"] as? NSNumber)?.uint32Value
                ?? (item["sid"] as? NSNumber)?.uint32Value
                ?? (item["id"] as? NSNumber)?.uint32Value
            guard let sid = idVal else { continue }
            let desc = ((item["Info"] as? [String: Any])?["StorageDescription"] as? String
                        ?? item["StorageDescription"] as? String
                        ?? item["name"] as? String
                        ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isVirtualOrInternal = desc.contains("install")
                || desc.contains("nand")
                || desc.contains("saves")
                || desc.contains("album")
                || desc.contains("homebrew")
                || desc.contains("internal")
            if let selectedStorageID {
                if sid == selectedStorageID && !isVirtualOrInternal {
                    return sid
                }
                continue
            }
            if !isVirtualOrInternal && (desc.contains("sd card") || desc.contains("external sd") || desc.contains("microsd") || desc == "sd") {
                return sid
            }
        }
        return nil
    }
}
