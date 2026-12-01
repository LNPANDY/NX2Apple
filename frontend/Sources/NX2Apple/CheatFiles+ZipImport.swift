import Darwin
import Foundation
import NXCore

extension CheatFiles {
    /// Shared decompression quota ceiling for `.zip` cheat archives (matches Windows/Qt `ZIP_IMPORT_MAX_*`).
    static let zipMaxEntries = 10_000
    static let zipMaxTotalBytes: UInt64 = 64 * 1024 * 1024

    /// Copies the cheat files (and `.zip` cheat archives) among the picked items into the folder as `<build ID>.txt` (upper case),
    /// replacing an older file of that build, with the `.meta.tsv` beside it when present. Switches in `.enabled` stay.
    func importFiles(from urls: [URL]) throws -> ImportResult {
        let fm = FileManager.default
        var result = ImportResult()
        for source in candidates(in: urls) {
            if source.pathExtension.lowercased() == "zip" {
                try importZipArchive(at: source, into: &result)
                continue
            }
            guard let id = Self.buildID(ofFileNamed: source.lastPathComponent) else {
                if !source.lastPathComponent.lowercased().hasSuffix(".meta.tsv") {
                    result.skipped.append(source.lastPathComponent)
                }
                continue
            }
            guard Self.isWithinSizeLimit(source) else {
                result.tooLarge.append(source.lastPathComponent)
                continue
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(id + ".txt")
            if source.standardizedFileURL != target.standardizedFileURL {
                try Data(contentsOf: source).write(to: target, options: .atomic)
            }
            let sourceMeta = source.deletingPathExtension().appendingPathExtension("meta.tsv")
            if fm.fileExists(atPath: sourceMeta.path), Self.isWithinSizeLimit(sourceMeta) {
                if sourceMeta.standardizedFileURL != metaFile(id).standardizedFileURL {
                    try Data(contentsOf: sourceMeta).write(to: metaFile(id), options: .atomic)
                }
            } else {
                try? fm.removeItem(at: metaFile(id))
            }
            // The same build's file in the Atmosphere tree would win over a flat one only when the flat is missing: the flat one is picked first.
            if !result.imported.contains(id) {
                result.imported.append(id)
            }
        }
        return result
    }

    private struct StagedZipCheat {
        let buildID: String
        let txtData: Data
        let metaData: Data?
    }

    /// Validates and extracts a `.zip` cheat archive in memory using `ZipCodec` (pure Swift + Compression framework,
    /// zero subprocesses), rejecting symlinks, unsafe paths, and quota violations atomically before writing any file.
    private func importZipArchive(at zipURL: URL, into result: inout ImportResult) throws {
        // Reject symlinks and non-regular files at the archive path itself without following symlinks.
        var st = stat()
        guard lstat(zipURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            result.skipped.append(zipURL.lastPathComponent)
            return
        }
        let fd = open(zipURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            result.skipped.append(zipURL.lastPathComponent)
            return
        }
        var fdStat = stat()
        guard fstat(fd, &fdStat) == 0, (fdStat.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            result.skipped.append(zipURL.lastPathComponent)
            return
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        let staged: [StagedZipCheat]
        var pendingSkipped: [String] = []
        var pendingTooLarge: [String] = []

        do {
            let entries = try ZipCodec.parseCentralDirectory(
                handle: handle,
                maxEntries: Self.zipMaxEntries,
                maxTotalBytes: Self.zipMaxTotalBytes
            )
            var remainingBudget = Self.zipMaxTotalBytes

            var metaByDirAndStem: [String: ZipCodec.CentralEntry] = [:]
            var txtEntries: [(dirKey: String, fileName: String, entry: ZipCodec.CentralEntry)] = []

            for entry in entries where !entry.isDirectory {
                let parts = entry.rawName.split(separator: "/").map(String.init)
                guard let fileName = parts.last, !fileName.isEmpty else { continue }
                if parts.contains("__MACOSX") || fileName.hasPrefix(".") {
                    continue
                }
                let dirParts = Array(parts.dropLast())
                let dirTitleIDs = dirParts.filter { $0.count == 16 && Self.isHex($0) }.map { $0.uppercased() }
                if dirTitleIDs.contains(where: { $0 != titleID }) {
                    continue
                }
                let dirKey = dirParts.joined(separator: "/")
                let lowerName = fileName.lowercased()
                if lowerName.hasSuffix(".meta.tsv") {
                    let stemLower = String(lowerName.dropLast(".meta.tsv".count))
                    metaByDirAndStem["\(dirKey)/\(stemLower)"] = entry
                } else if lowerName.hasSuffix(".txt") {
                    txtEntries.append((dirKey: dirKey, fileName: fileName, entry: entry))
                }
            }

            txtEntries.sort { $0.entry.rawName < $1.entry.rawName }

            var extracted: [StagedZipCheat] = []
            for item in txtEntries {
                guard let id = Self.buildID(ofFileNamed: item.fileName) else {
                    pendingSkipped.append(item.fileName)
                    continue
                }
                guard item.entry.uncompressedSize <= UInt64(Self.maxFileBytes) else {
                    pendingTooLarge.append(item.fileName)
                    continue
                }
                let txtData = try ZipCodec.extractData(handle: handle, entry: item.entry, remainingBudget: &remainingBudget)
                guard txtData.count <= Self.maxFileBytes else {
                    pendingTooLarge.append(item.fileName)
                    continue
                }

                let stemLower = String(item.fileName.lowercased().dropLast(4))
                var metaData: Data? = nil
                if let metaEntry = metaByDirAndStem["\(item.dirKey)/\(stemLower)"],
                   metaEntry.uncompressedSize <= UInt64(Self.maxFileBytes) {
                    let rawMeta = try ZipCodec.extractData(handle: handle, entry: metaEntry, remainingBudget: &remainingBudget)
                    if rawMeta.count <= Self.maxFileBytes {
                        metaData = rawMeta
                    }
                }

                extracted.append(StagedZipCheat(buildID: id, txtData: txtData, metaData: metaData))
            }
            staged = extracted
        } catch {
            // Whole archive rejected on any path traversal, symlink, corrupt stream, or quota violation.
            result.skipped.append(zipURL.lastPathComponent)
            return
        }

        let fm = FileManager.default
        if !staged.isEmpty {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for item in staged {
                let target = folder.appendingPathComponent(item.buildID + ".txt")
                try item.txtData.write(to: target, options: .atomic)
                if let metaData = item.metaData {
                    try metaData.write(to: metaFile(item.buildID), options: .atomic)
                } else {
                    try? fm.removeItem(at: metaFile(item.buildID))
                }
                if !result.imported.contains(item.buildID) {
                    result.imported.append(item.buildID)
                }
            }
        }
        result.skipped.append(contentsOf: pendingSkipped)
        result.tooLarge.append(contentsOf: pendingTooLarge)
    }
}
