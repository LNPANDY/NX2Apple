import CryptoKit
import Foundation

/// Deterministic 540-byte virtual NTAG215 `.bin` generator and validator matching the engine's `dm_amiibo_scan`.
package enum AmiiboNTAG215 {
    package static let byteCount = 540
    package static let minValidBytes = 520
    package static let maxValidBytes = 4096

    package enum Error: Swift.Error, Equatable, LocalizedError {
        case invalidModelID(String)
        case invalidFileSize(Int)
        case invalidHeaderMagic
        case invalidModelTrailer

        package var errorDescription: String? {
            switch self {
            case .invalidModelID(let id): return "Invalid Amiibo ID: \(id)"
            case .invalidFileSize(let size): return "Invalid Amiibo file size (\(size) bytes)"
            case .invalidHeaderMagic: return "Missing NTAG215 Amiibo header signature"
            case .invalidModelTrailer: return "Amiibo model ID must end with 0x02"
            }
        }
    }

    /// Normalizes a 16-hex Amiibo model ID: trims whitespace, strips optional `0x`/`0X`, lowercases,
    /// validates 16 ASCII hex digits, and requires final byte `0x02`.
    package static func normalizeIDHex(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("0x") || text.hasPrefix("0X") {
            text = String(text.dropFirst(2))
        }
        let lower = text.lowercased()
        guard lower.count == 16,
              lower.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              lower.hasSuffix("02") else {
            return nil
        }
        return lower
    }

    /// Generates a deterministic 540-byte virtual NTAG215 Amiibo image for `idHex`.
    /// Cross-platform vector: `idHex = "0181010100b40502"` produces UID `040cc18cf3d524` and SHA-256
    /// `c590b7452fd4118a1875822dc2424e1e3b1c75a4fa9964422d1e31df286a1e6c`.
    package static func generate(idHex raw: String) throws -> Data {
        guard let idHex = normalizeIDHex(raw), let modelBytes = parseHexBytes(idHex), modelBytes.count == 8 else {
            throw Error.invalidModelID(raw)
        }

        let seed = Data(("NX2Apple-NTAG215:" + idHex).utf8)
        let digest = Array(SHA256.hash(data: seed))
        let uid: [UInt8] = [0x04, digest[0], digest[1], digest[2], digest[3], digest[4], digest[5]]
        let bcc0: UInt8 = 0x88 ^ uid[0] ^ uid[1] ^ uid[2]
        let bcc1: UInt8 = uid[3] ^ uid[4] ^ uid[5] ^ uid[6]

        var buf = [UInt8](repeating: 0, count: byteCount)
        buf[0x00] = uid[0]
        buf[0x01] = uid[1]
        buf[0x02] = uid[2]
        buf[0x03] = bcc0
        buf[0x04] = uid[3]
        buf[0x05] = uid[4]
        buf[0x06] = uid[5]
        buf[0x07] = uid[6]
        buf[0x08] = bcc1
        buf[0x09] = 0x48
        buf[0x0A] = 0x0F
        buf[0x0B] = 0xE0
        buf[0x0C] = 0xF1
        buf[0x0D] = 0x10
        buf[0x0E] = 0xFF
        buf[0x0F] = 0xEE
        buf[0x10] = 0xA5
        buf[0x11] = 0x01
        buf[0x12] = 0x02
        for i in 0..<8 {
            buf[0x54 + i] = modelBytes[i]
        }
        return Data(buf)
    }

    /// Validates an NTAG215 Amiibo binary payload against `dm_amiibo_scan`'s requirements.
    package static func validate(_ data: Data) throws {
        guard data.count >= minValidBytes && data.count <= maxValidBytes else {
            throw Error.invalidFileSize(data.count)
        }
        let bytes = [UInt8](data)
        guard bytes[0x0C] == 0xF1, bytes[0x0D] == 0x10, bytes[0x0E] == 0xFF, bytes[0x0F] == 0xEE else {
            throw Error.invalidHeaderMagic
        }
        guard bytes[0x5B] == 0x02 else {
            throw Error.invalidModelTrailer
        }
    }

    package static func isValid(_ data: Data) -> Bool {
        (try? validate(data)) != nil
    }

    /// Extracts the 16-hex lowercase model ID (`0x54..0x5B`) from a valid Amiibo `.bin` payload.
    package static func extractIDHex(from data: Data) -> String? {
        guard isValid(data) else { return nil }
        return data[0x54..<0x5C].map { String(format: "%02x", $0) }.joined()
    }

    /// Computes lowercase SHA-256 hex digest of a payload.
    package static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Produces a deterministic, cross-platform safe filename:
    /// ASCII alphanumerics (spaces/hyphens converted to `_`, collapsed, trimmed to 48 chars, fallback `amiibo`)
    /// + `_` + `idHex[8..<14]` + `.bin` (for example `Isabelle_Winter_00b405.bin`).
    package static func sanitizedFileName(name: String, idHex rawID: String) -> String {
        let normalizedID: String
        if let valid = normalizeIDHex(rawID) {
            normalizedID = valid
        } else {
            let stripped = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "0x", with: "", options: [.anchored, .caseInsensitive])
                .lowercased()
                .filter { $0.isASCII && $0.isHexDigit }
            normalizedID = stripped.padding(toLength: 16, withPad: "0", startingAt: 0)
        }

        var stem = ""
        var lastWasUnderscore = false
        for scalar in name.unicodeScalars {
            let v = scalar.value
            let isDigit = (0x30...0x39).contains(v)
            let isUpper = (0x41...0x5A).contains(v)
            let isLower = (0x61...0x7A).contains(v)
            if isDigit || isUpper || isLower {
                stem.unicodeScalars.append(scalar)
                lastWasUnderscore = false
            } else if scalar == " " || scalar == "-" || scalar == "_" {
                if !stem.isEmpty && !lastWasUnderscore {
                    stem.append("_")
                    lastWasUnderscore = true
                }
            }
        }
        while stem.hasSuffix("_") { stem.removeLast() }
        if stem.count > 48 {
            stem = String(stem.prefix(48))
            while stem.hasSuffix("_") { stem.removeLast() }
        }
        if stem.isEmpty { stem = "amiibo" }

        let start = normalizedID.index(normalizedID.startIndex, offsetBy: 8)
        let end = normalizedID.index(start, offsetBy: 6)
        let suffix = String(normalizedID[start..<end])
        return "\(stem)_\(suffix).bin"
    }

    private static func parseHexBytes(_ hex: String) -> [UInt8]? {
        guard hex.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }
}

/// Per-game local Amiibo `.bin` folder management (`~/Library/Application Support/nxnative/<TITLE_ID>/amiibo/`).
package struct AmiiboFiles: Sendable {
    package let titleID: String
    package let folder: URL

    package struct LocalAmiibo: Equatable, Hashable, Identifiable, Sendable {
        package let url: URL
        package let fileName: String
        package let idHex: String?
        package let byteCount: Int
        package var id: String { fileName }

        package init(url: URL, fileName: String, idHex: String?, byteCount: Int) {
            self.url = url
            self.fileName = fileName
            self.idHex = idHex
            self.byteCount = byteCount
        }
    }

    package struct ImportResult: Equatable, Sendable {
        package var imported: [LocalAmiibo] = []
        package var rejected: [String] = []

        package init(imported: [LocalAmiibo] = [], rejected: [String] = []) {
            self.imported = imported
            self.rejected = rejected
        }
    }

    package enum FileError: Error, Equatable, LocalizedError {
        case invalidFileName(String)
        case noValidFilesImported([String])

        package var errorDescription: String? {
            switch self {
            case .invalidFileName(let name): return "Invalid filename: \(name)"
            case .noValidFilesImported(let names): return "Invalid Amiibo .bin file: \(names.joined(separator: ", "))"
            }
        }
    }

    package init(titleID: String, folder: URL) {
        self.titleID = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.folder = folder
    }

    package init(
        titleID: String,
        support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    ) {
        self.init(titleID: titleID, folder: Self.macFolder(titleID: titleID, support: support))
    }

    /// Standard per-game Mac Amiibo folder, mirroring `CheatFiles.macFolder` under `nxnative/<TITLE_ID>/amiibo`.
    package static func macFolder(titleID: String, support: URL) -> URL {
        support
            .appendingPathComponent("nxnative", isDirectory: true)
            .appendingPathComponent(titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), isDirectory: true)
            .appendingPathComponent("amiibo", isDirectory: true)
    }

    /// Lists all valid `.bin` files in the local per-game `amiibo/` folder, sorted by filename.
    /// Checks file size before reading to avoid loading oversized files into memory.
    package func listLocal(fm: FileManager = .default) -> [LocalAmiibo] {
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        var out: [LocalAmiibo] = []
        for name in names.sorted() {
            guard !name.hasPrefix("."), name.lowercased().hasSuffix(".bin") else { continue }
            let url = folder.appendingPathComponent(name)
            guard let data = readValidatedBin(at: url, fm: fm) else { continue }
            out.append(LocalAmiibo(
                url: url,
                fileName: name,
                idHex: AmiiboNTAG215.extractIDHex(from: data),
                byteCount: data.count
            ))
        }
        return out
    }

    package func hasValidLocalFiles(fm: FileManager = .default) -> Bool {
        !listLocal(fm: fm).isEmpty
    }

    /// Generates and writes one virtual NTAG215 `.bin` file for a catalog entry.
    @discardableResult
    package func writeGenerated(entry: AmiiboEntry, fm: FileManager = .default) throws -> LocalAmiibo {
        let payload = try AmiiboNTAG215.generate(idHex: entry.id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let fileName = entry.suggestedFileName
        let dest = folder.appendingPathComponent(fileName)
        try payload.write(to: dest, options: .atomic)
        return LocalAmiibo(url: dest, fileName: fileName, idHex: entry.id, byteCount: payload.count)
    }

    /// Generates and writes virtual NTAG215 `.bin` files for multiple catalog entries.
    @discardableResult
    package func writeGenerated(entries: [AmiiboEntry], fm: FileManager = .default) throws -> [LocalAmiibo] {
        var written: [LocalAmiibo] = []
        written.reserveCapacity(entries.count)
        for entry in entries {
            written.append(try writeGenerated(entry: entry, fm: fm))
        }
        return written
    }

    /// Validates and imports external `.bin` files into the local per-game `amiibo/` folder.
    /// Rejects files that fail size (520..4096), header magic (`F1 10 FF EE`), or trailer (`0x5B == 0x02`) checks.
    package func importBinFiles(from urls: [URL], fm: FileManager = .default) throws -> ImportResult {
        var result = ImportResult()
        var dirCreated = false
        for url in urls {
            let baseName = url.lastPathComponent
            guard let data = readValidatedBin(at: url, fm: fm) else {
                result.rejected.append(baseName)
                continue
            }
            let safeName = sanitizeImportedFileName(baseName, idHex: AmiiboNTAG215.extractIDHex(from: data))
            if !dirCreated {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                dirCreated = true
            }
            let dest = folder.appendingPathComponent(safeName)
            try data.write(to: dest, options: .atomic)
            result.imported.append(LocalAmiibo(
                url: dest,
                fileName: safeName,
                idHex: AmiiboNTAG215.extractIDHex(from: data),
                byteCount: data.count
            ))
        }
        if result.imported.isEmpty && !result.rejected.isEmpty {
            throw FileError.noValidFilesImported(result.rejected)
        }
        return result
    }

    /// Deletes a single `.bin` file in `folder`, rejecting path traversal attempts.
    package func removeLocal(fileName: String, fm: FileManager = .default) throws {
        guard !fileName.isEmpty,
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains(":"),
              fileName != ".",
              fileName != "..",
              !fileName.contains("..") else {
            throw FileError.invalidFileName(fileName)
        }
        let target = folder.appendingPathComponent(fileName)
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
    }

    private func readValidatedBin(at url: URL, fm: FileManager) -> Data? {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= Int64(AmiiboNTAG215.minValidBytes),
              size <= Int64(AmiiboNTAG215.maxValidBytes) else {
            return nil
        }
        guard let data = try? Data(contentsOf: url), AmiiboNTAG215.isValid(data) else { return nil }
        return data
    }

    private func sanitizeImportedFileName(_ rawName: String, idHex: String?) -> String {
        let strippedExt = rawName.lowercased().hasSuffix(".bin") ? String(rawName.dropLast(4)) : rawName
        let cleaned = strippedExt
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty && !cleaned.hasPrefix(".") {
            return cleaned + ".bin"
        }
        return AmiiboNTAG215.sanitizedFileName(name: "amiibo", idHex: idHex ?? "0000000000000002")
    }
}
