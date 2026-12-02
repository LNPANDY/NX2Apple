import Darwin
import Foundation

/// Detected Title ID conflict between the imported save and the target game.
package struct SaveTitleIDMismatch: Equatable, Sendable {
    package let expected: String
    package let found: String

    package init(expected: String, found: String) {
        self.expected = expected
        self.found = found
    }
}

/// A selectable save backup snapshot discovered inside a multi-backup JKSV or Checkpoint directory.
package struct SaveImportSnapshot: Equatable, Sendable, Identifiable {
    package let id: String
    package let label: String
    package let sourceSummary: String
    package let kind: SaveImportSourceKind
    package let fileCount: Int
    package let totalBytes: UInt64
    package let entries: [SaveImportEntry]
    package let detectedTitleID: String?
    package let titleIDMismatch: SaveTitleIDMismatch?
    package let recommendedMode: SaveImportMode
    let payload: SaveImportPlan.Payload

    /// Builds a display-only snapshot for DesignGallery previews and visual QA without disk I/O.
    package static func galleryPlaceholder(
        id: String,
        label: String,
        sourceSummary: String,
        kind: SaveImportSourceKind,
        entries: [SaveImportEntry],
        detectedTitleID: String? = nil,
        titleIDMismatch: SaveTitleIDMismatch? = nil,
        recommendedMode: SaveImportMode = .replace
    ) -> SaveImportSnapshot {
        let total = entries.reduce(UInt64(0)) { $0 + $1.byteCount }
        return SaveImportSnapshot(
            id: id,
            label: label,
            sourceSummary: sourceSummary,
            kind: kind,
            fileCount: entries.count,
            totalBytes: total,
            entries: entries,
            detectedTitleID: detectedTitleID,
            titleIDMismatch: titleIDMismatch,
            recommendedMode: recommendedMode,
            payload: .copies([])
        )
    }
}

/// Parses JKSV and Checkpoint directory layouts, extracts Title IDs from folder/metadata names,
/// strips outer backup wrapper directories, and enumerates selectable snapshots safely.
package enum SaveImportLayout {
    struct DirectoryInspection {
        let snapshots: [SaveImportSnapshot]
    }

    private struct Candidate {
        let id: String
        let label: String
        let url: URL
        let meta: JKSVArchive.Meta?
        let isCheckpoint: Bool
        let modDate: Date
    }

    private static let maxMetaBytes = 64 * 1024

    /// Extracts an uppercase 16-hex Switch Title ID from a file or folder name (`0x<ID>`, `[<ID>]`, bare `01...`/`04...`, or exact 16-hex).
    package static func extractTitleID(fromName name: String) -> String? {
        if let hex = firstMatch(#"(?:^|[^0-9A-Za-z])0[xX]([0-9A-Fa-f]{16})(?![0-9A-Fa-f])"#, in: name) {
            return hex.uppercased()
        }
        if let parsed = TitleID.parse(name) {
            return String(format: "%016llX", parsed)
        }
        let stem = (name as NSString).deletingPathExtension
        if let exact = firstMatch(#"^([0-9A-Fa-f]{16})$"#, in: name) ?? firstMatch(#"^([0-9A-Fa-f]{16})$"#, in: stem) {
            return exact.uppercased()
        }
        return nil
    }

    package static func normalizeTitleID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 16, trimmed.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return trimmed.uppercased()
    }

    package static func mismatch(expected: String, found: String?) -> SaveTitleIDMismatch? {
        guard let exp = normalizeTitleID(expected),
              let fnd = found.flatMap(normalizeTitleID(_:)),
              exp != fnd else { return nil }
        return SaveTitleIDMismatch(expected: exp, found: fnd)
    }

    /// True for Checkpoint title directories such as `0x0100FD8022DAA000 Super Mario Galaxy 2`.
    package static func isCheckpointTitleFolderName(_ name: String) -> Bool {
        firstMatch(#"^(0[xX][0-9A-Fa-f]{16})(?:$|[ _\-.(\[])"#, in: name) != nil
    }

    /// True for JKSV or Checkpoint timestamped backup directory names (e.g. `20260410-183022 Davy` or `Davy - 2026.04.10 @ 18.30.22`).
    package static func looksLikeTimestampedSnapshotName(_ name: String) -> Bool {
        if firstMatch(#"^(\d{8}[_-]\d{6})(?:$|[ _\-])"#, in: name) != nil { return true }
        return firstMatch(#"^(?:.*[-_ ]+)?(\d{4}[._-]\d{2}[._-]\d{2})(?:$|[ @_.\-T])"#, in: name) != nil
    }

    static func readJKSVMeta(in dir: URL, fm: FileManager) -> JKSVArchive.Meta? {
        let metaURL = dir.appendingPathComponent(JKSVArchive.metaFileName)
        var st = stat()
        guard lstat(metaURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_size >= JKSVArchive.metaByteCount, st.st_size <= maxMetaBytes else { return nil }
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return JKSVArchive.Meta.parse(data)
    }

    static func hasJKSVMetaFile(in dir: URL) -> Bool {
        let metaURL = dir.appendingPathComponent(JKSVArchive.metaFileName)
        var st = stat()
        return lstat(metaURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// Inspects a single picked directory for JKSV/Checkpoint single-snapshot or multi-snapshot layouts.
    /// Returns `nil` when `dir` should be handled as an ordinary flat save directory.
    static func inspectDirectory(
        _ dir: URL,
        expectedTitleID: String,
        hasExisting: Bool,
        fm: FileManager
    ) throws -> DirectoryInspection? {
        var st = stat()
        guard lstat(dir.path, &st) == 0 else { return nil }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK { throw SaveImportFailure.symlinkNotAllowed(dir.lastPathComponent) }
        guard kind == S_IFDIR else { return nil }

        let listing = try directChildren(of: dir, prefix: "", fm: fm)

        // Priority 1: `dir` directly contains `.nx_save_meta.bin` (unpacked JKSV backup folder).
        if let meta = readJKSVMeta(in: dir, fm: fm) {
            let tid = meta.formattedTitleID
                ?? titleID(forSnapshotDir: dir, rootDir: dir)
            let snap = try buildFolderSnapshot(
                id: dir.lastPathComponent,
                label: dir.lastPathComponent,
                dir: dir,
                kind: .jksvFolder(titleID: tid),
                defaultTargetFolder: meta.saveType == 3 ? "save_device" : "save",
                detectedTitleID: tid,
                expectedTitleID: expectedTitleID,
                hasExisting: hasExisting,
                fm: fm
            )
            return DirectoryInspection(snapshots: [snap])
        }

        // Remaining multi-level layouts apply only when `dir` itself has no direct regular save files.
        if !listing.files.isEmpty {
            // Priority 3: Folder containing only `.zip` backup archives (e.g. JKSV/<Game>/*.zip).
            let zipFiles = listing.files.filter { $0.pathExtension.lowercased() == "zip" }
            if listing.dirs.isEmpty, zipFiles.count == listing.files.count {
                let rootTID = extractTitleID(fromName: dir.lastPathComponent)
                var snapshots: [(snapshot: SaveImportSnapshot, modDate: Date)] = []
                for zipURL in zipFiles {
                    let preview: JKSVArchive.Preview
                    do {
                        preview = try JKSVArchive.preview(
                            zipURL,
                            expectedTitleID: expectedTitleID,
                            allowTitleIDMismatch: true,
                            fileManager: fm
                        )
                    } catch let failure as JKSVArchive.Failure {
                        throw SaveImport.mapJKSVFailure(failure)
                    }
                    let entries = preview.plannedFiles.map {
                        SaveImportEntry(targetFolder: $0.targetFolder, relativePath: $0.relativePath, byteCount: $0.entry.uncompressedSize)
                    }
                    let detectedTID = preview.detectedTitleID ?? rootTID
                    let resolvedMismatch = preview.titleIDMismatch ?? mismatch(expected: expectedTitleID, found: detectedTID)
                    let snapKind: SaveImportSourceKind
                    if let meta = preview.meta {
                        snapKind = .jksvZip(titleID: meta.formattedTitleID ?? detectedTID)
                    } else if detectedTID != nil && preview.meta == nil && isCheckpointTitleFolderName(dir.lastPathComponent) {
                        snapKind = .checkpointFolder(titleID: detectedTID)
                    } else {
                        snapKind = .zip
                    }
                    let isSlotOnly = preview.meta == nil
                        && preview.folders == ["save"]
                        && SaveImport.isSingleSlotEntrySet(entries)
                    let snap = SaveImportSnapshot(
                        id: zipURL.lastPathComponent,
                        label: zipURL.deletingPathExtension().lastPathComponent,
                        sourceSummary: zipURL.path,
                        kind: snapKind,
                        fileCount: preview.fileCount,
                        totalBytes: preview.totalBytes,
                        entries: entries,
                        detectedTitleID: detectedTID,
                        titleIDMismatch: resolvedMismatch,
                        recommendedMode: (hasExisting && isSlotOnly) ? .merge : .replace,
                        payload: .zip(preview)
                    )
                    snapshots.append((snap, modificationDate(of: zipURL)))
                }
                let sorted = snapshots.sorted {
                    if $0.modDate != $1.modDate { return $0.modDate > $1.modDate }
                    return $0.snapshot.id.localizedStandardCompare($1.snapshot.id) == .orderedAscending
                }.map(\.snapshot)
                return sorted.isEmpty ? nil : DirectoryInspection(snapshots: sorted)
            }
            return nil
        }

        let rootIsCheckpoint = isCheckpointTitleFolderName(dir.lastPathComponent)
        let rootTID = extractTitleID(fromName: dir.lastPathComponent)

        // Priority 2: Descendant `.nx_save_meta.bin` snapshots at depth 1 or depth 2.
        var metaCandidates: [Candidate] = []
        for sub in listing.dirs {
            let subName = sub.lastPathComponent
            if let meta = readJKSVMeta(in: sub, fm: fm) {
                metaCandidates.append(Candidate(
                    id: subName,
                    label: subName,
                    url: sub,
                    meta: meta,
                    isCheckpoint: rootIsCheckpoint,
                    modDate: modificationDate(of: sub)
                ))
            } else {
                let subListing = try directChildren(of: sub, prefix: subName, fm: fm)
                guard subListing.files.isEmpty else { continue }
                for grand in subListing.dirs {
                    if let meta = readJKSVMeta(in: grand, fm: fm) {
                        let rel = "\(subName)/\(grand.lastPathComponent)"
                        metaCandidates.append(Candidate(
                            id: rel,
                            label: "\(subName) / \(grand.lastPathComponent)",
                            url: grand,
                            meta: meta,
                            isCheckpoint: rootIsCheckpoint,
                            modDate: modificationDate(of: grand)
                        ))
                    }
                }
            }
        }
        if !metaCandidates.isEmpty {
            return try buildInspection(
                from: metaCandidates,
                rootDir: dir,
                rootTID: rootTID,
                expectedTitleID: expectedTitleID,
                hasExisting: hasExisting,
                fm: fm
            )
        }

        // Priority 4: Timestamped backup directories at depth 1 or depth 2 (JKSV / Checkpoint).
        var timestampCandidates: [Candidate] = []
        for sub in listing.dirs {
            let subName = sub.lastPathComponent
            if looksLikeTimestampedSnapshotName(subName), hasRegularFilesRecursively(in: sub, fm: fm) {
                timestampCandidates.append(Candidate(
                    id: subName,
                    label: subName,
                    url: sub,
                    meta: nil,
                    isCheckpoint: rootIsCheckpoint,
                    modDate: modificationDate(of: sub)
                ))
            } else if !SaveImport.looksLikeSlotDirectory(sub, fm: fm) {
                let subListing = try directChildren(of: sub, prefix: subName, fm: fm)
                guard subListing.files.isEmpty else { continue }
                for grand in subListing.dirs where looksLikeTimestampedSnapshotName(grand.lastPathComponent) {
                    if hasRegularFilesRecursively(in: grand, fm: fm) {
                        let rel = "\(subName)/\(grand.lastPathComponent)"
                        timestampCandidates.append(Candidate(
                            id: rel,
                            label: "\(subName) / \(grand.lastPathComponent)",
                            url: grand,
                            meta: nil,
                            isCheckpoint: rootIsCheckpoint,
                            modDate: modificationDate(of: grand)
                        ))
                    }
                }
            }
        }
        if !timestampCandidates.isEmpty {
            return try buildInspection(
                from: timestampCandidates,
                rootDir: dir,
                rootTID: rootTID,
                expectedTitleID: expectedTitleID,
                hasExisting: hasExisting,
                fm: fm
            )
        }

        // Priority 5: Checkpoint `0x<TitleID>` directory with non-timestamped backup folder(s).
        if rootIsCheckpoint {
            let candidateDirs = listing.dirs.filter {
                !SaveImport.looksLikeSlotDirectory($0, fm: fm) && hasRegularFilesRecursively(in: $0, fm: fm)
            }
            if candidateDirs.count >= 2 {
                let candidates = candidateDirs.map { sub in
                    Candidate(
                        id: sub.lastPathComponent,
                        label: sub.lastPathComponent,
                        url: sub,
                        meta: nil,
                        isCheckpoint: true,
                        modDate: modificationDate(of: sub)
                    )
                }
                return try buildInspection(
                    from: candidates,
                    rootDir: dir,
                    rootTID: rootTID,
                    expectedTitleID: expectedTitleID,
                    hasExisting: hasExisting,
                    fm: fm
                )
            } else if let only = candidateDirs.first {
                // Unwrap a single named Checkpoint backup folder only if it wraps game-internal directories;
                // a flat subfolder (e.g. `0x0100.../MarioGalaxy/GameData.bin`) is likely the game's own directory.
                let onlyChildren = try directChildren(of: only, prefix: only.lastPathComponent, fm: fm)
                if !onlyChildren.dirs.isEmpty {
                    let candidate = Candidate(
                        id: only.lastPathComponent,
                        label: only.lastPathComponent,
                        url: only,
                        meta: nil,
                        isCheckpoint: true,
                        modDate: modificationDate(of: only)
                    )
                    return try buildInspection(
                        from: [candidate],
                        rootDir: dir,
                        rootTID: rootTID,
                        expectedTitleID: expectedTitleID,
                        hasExisting: hasExisting,
                        fm: fm
                    )
                }
            }
        }

        return nil
    }

    static func titleID(forSnapshotDir dir: URL, rootDir: URL?) -> String? {
        if let direct = extractTitleID(fromName: dir.lastPathComponent) { return direct }
        if let rootDir, rootDir != dir, let rootTID = extractTitleID(fromName: rootDir.lastPathComponent) {
            return rootTID
        }
        let parent = dir.deletingLastPathComponent()
        if isCheckpointTitleFolderName(parent.lastPathComponent)
            || looksLikeTimestampedSnapshotName(dir.lastPathComponent)
            || hasJKSVMetaFile(in: dir) {
            if let parentTID = extractTitleID(fromName: parent.lastPathComponent) { return parentTID }
            let grandparent = parent.deletingLastPathComponent()
            if isCheckpointTitleFolderName(grandparent.lastPathComponent)
                || looksLikeTimestampedSnapshotName(parent.lastPathComponent) {
                if let grandTID = extractTitleID(fromName: grandparent.lastPathComponent) { return grandTID }
            }
        }
        return nil
    }

    private static func buildInspection(
        from candidates: [Candidate],
        rootDir: URL,
        rootTID: String?,
        expectedTitleID: String,
        hasExisting: Bool,
        fm: FileManager
    ) throws -> DirectoryInspection {
        let sorted = candidates.sorted {
            if $0.modDate != $1.modDate { return $0.modDate > $1.modDate }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
        var built: [SaveImportSnapshot] = []
        built.reserveCapacity(sorted.count)
        for c in sorted {
            let tid = c.meta?.formattedTitleID
                ?? extractTitleID(fromName: c.url.lastPathComponent)
                ?? rootTID
                ?? titleID(forSnapshotDir: c.url, rootDir: rootDir)
            let kind: SaveImportSourceKind = c.isCheckpoint
                ? .checkpointFolder(titleID: tid)
                : .jksvFolder(titleID: tid)
            let defaultFolder = (c.meta?.saveType == 3) ? "save_device" : "save"
            let snap = try buildFolderSnapshot(
                id: c.id,
                label: c.label,
                dir: c.url,
                kind: kind,
                defaultTargetFolder: defaultFolder,
                detectedTitleID: tid,
                expectedTitleID: expectedTitleID,
                hasExisting: hasExisting,
                fm: fm
            )
            built.append(snap)
        }
        return DirectoryInspection(snapshots: built)
    }

    private static func buildFolderSnapshot(
        id: String,
        label: String,
        dir: URL,
        kind: SaveImportSourceKind,
        defaultTargetFolder: String,
        detectedTitleID: String?,
        expectedTitleID: String,
        hasExisting: Bool,
        fm: FileManager
    ) throws -> SaveImportSnapshot {
        var copies: [SaveArchive.PlannedCopy] = []
        var entryCount = 0
        var totalBytes: UInt64 = 0

        do {
            for folder in SaveMigration.folders {
                let sub = dir.appendingPathComponent(folder)
                var subSt = stat()
                if lstat(sub.path, &subSt) == 0, (subSt.st_mode & S_IFMT) == S_IFDIR {
                    try SaveArchive.collectFilesSafely(
                        root: sub,
                        targetFolder: folder,
                        prefix: "",
                        entryCount: &entryCount,
                        totalBytes: &totalBytes,
                        out: &copies,
                        fm: fm
                    )
                }
            }
            if copies.isEmpty {
                try SaveArchive.collectFilesSafely(
                    root: dir,
                    targetFolder: defaultTargetFolder,
                    prefix: "",
                    entryCount: &entryCount,
                    totalBytes: &totalBytes,
                    out: &copies,
                    fm: fm
                )
            }
        } catch let failure as SaveArchive.Failure {
            throw SaveImport.mapArchiveFailure(failure)
        }

        guard !copies.isEmpty else { throw SaveImportFailure.nothingToImport }

        let entries = copies.map {
            SaveImportEntry(targetFolder: $0.targetFolder, relativePath: $0.relativePath, byteCount: $0.byteCount)
        }
        let recommendMerge = hasExisting && SaveImport.isSingleSlotEntrySet(entries)
        return SaveImportSnapshot(
            id: id,
            label: label,
            sourceSummary: dir.path,
            kind: kind,
            fileCount: copies.count,
            totalBytes: totalBytes,
            entries: entries,
            detectedTitleID: detectedTitleID,
            titleIDMismatch: mismatch(expected: expectedTitleID, found: detectedTitleID),
            recommendedMode: recommendMerge ? .merge : .replace,
            payload: .copies(copies)
        )
    }

    private static func directChildren(of dir: URL, prefix: String, fm: FileManager) throws -> (files: [URL], dirs: [URL]) {
        let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        var files: [URL] = []
        var dirs: [URL] = []
        for name in names {
            let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
            if JKSVArchive.isIgnoredMacMetadata(rel) { continue }
            guard ZipCodec.isSafePath(rel) else { throw SaveImportFailure.unsafePath(rel) }
            let child = dir.appendingPathComponent(name)
            var st = stat()
            guard lstat(child.path, &st) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK { throw SaveImportFailure.symlinkNotAllowed(rel) }
            if kind == S_IFDIR { dirs.append(child) }
            else if kind == S_IFREG { files.append(child) }
        }
        return (files, dirs)
    }

    private static func hasRegularFilesRecursively(in dir: URL, fm: FileManager, depth: Int = 0) -> Bool {
        guard depth <= 6, let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
        for name in names {
            if JKSVArchive.isIgnoredMacMetadata(name) || name == JKSVArchive.metaFileName { continue }
            let child = dir.appendingPathComponent(name)
            var st = stat()
            guard lstat(child.path, &st) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFREG { return true }
            if kind == S_IFDIR && hasRegularFilesRecursively(in: child, fm: fm, depth: depth + 1) { return true }
        }
        return false
    }

    private static func modificationDate(of url: URL, depth: Int = 0) -> Date {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return .distantPast }
        let kind = st.st_mode & S_IFMT
        let ownDate = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        guard kind == S_IFDIR, depth < 6,
              let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return ownDate
        }
        var latestFile: Date?
        for name in names where !JKSVArchive.isIgnoredMacMetadata(name) {
            let child = url.appendingPathComponent(name)
            var cst = stat()
            guard lstat(child.path, &cst) == 0 else { continue }
            let childKind = cst.st_mode & S_IFMT
            if childKind == S_IFREG {
                let d = Date(timeIntervalSince1970: TimeInterval(cst.st_mtimespec.tv_sec))
                if latestFile == nil || d > latestFile! { latestFile = d }
            } else if childKind == S_IFDIR {
                let subDate = latestRegularFileDate(in: child, depth: depth + 1)
                if let subDate, (latestFile == nil || subDate > latestFile!) { latestFile = subDate }
            }
        }
        return latestFile ?? ownDate
    }

    private static func latestRegularFileDate(in dir: URL, depth: Int) -> Date? {
        guard depth <= 6, let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        var latest: Date?
        for name in names where !JKSVArchive.isIgnoredMacMetadata(name) {
            let child = dir.appendingPathComponent(name)
            var st = stat()
            guard lstat(child.path, &st) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFREG {
                let d = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                if latest == nil || d > latest! { latest = d }
            } else if kind == S_IFDIR {
                if let sub = latestRegularFileDate(in: child, depth: depth + 1),
                   (latest == nil || sub > latest!) {
                    latest = sub
                }
            }
        }
        return latest
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }
}
