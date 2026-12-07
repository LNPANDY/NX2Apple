import Darwin
import Foundation

/// Discovers local DLC images (`aoc/<index>.img` for indices 1..2000) and safely extracts them from existing `.ipa` bundles.
package enum SeedAOCFinder {
    private static let ipaExtractScript = """
    import os, re, shutil, sys, zipfile
    ipa_path, stage_dir = sys.argv[1], sys.argv[2]
    pat = re.compile(r'^Payload/[^/]+\\.app/aoc/([1-9][0-9]{0,3}\\.img)$', re.IGNORECASE)
    extracted = []
    with zipfile.ZipFile(ipa_path, 'r') as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            if ((info.external_attr >> 16) & 0o170000) == 0o120000:
                continue
            norm = info.filename.replace('\\\\', '/').strip('/')
            m = pat.fullmatch(norm)
            if not m or info.file_size <= 0:
                continue
            idx_stem = m.group(1)[:-4]
            if int(idx_stem) > 2000:
                continue
            os.makedirs(stage_dir, exist_ok=True)
            try:
                if shutil.disk_usage(stage_dir).free < info.file_size + (128 << 20):
                    continue
            except OSError:
                pass
            out_name = f'{int(idx_stem)}.img'
            part = os.path.join(stage_dir, '.' + out_name + '.partial')
            dst = os.path.join(stage_dir, out_name)
            try:
                with zf.open(info, 'r') as src, open(part, 'wb') as out:
                    head = src.read(8)
                    if head != b'DMROMFS1':
                        continue
                    out.write(head)
                    written = 8
                    max_entry = min(info.file_size + (64 << 20), 64 << 30)
                    while True:
                        chunk = src.read(1024 * 1024)
                        if not chunk:
                            break
                        written += len(chunk)
                        if written > max_entry:
                            raise ValueError('zip entry exceeded declared size')
                        out.write(chunk)
                os.replace(part, dst)
                extracted.append(dst)
            except (OSError, ValueError):
                continue
            finally:
                if os.path.exists(part):
                    try:
                        os.unlink(part)
                    except OSError:
                        pass
    sys.stdout.write(str(len(extracted)))
    """

    package nonisolated static func isValidDLCImageName(_ name: String) -> Bool {
        let low = name.lowercased()
        guard low.hasSuffix(".img") else { return false }
        let stem = String(name.dropLast(4))
        guard !stem.isEmpty, stem.count <= 4,
              let first = stem.first, first >= "1" && first <= "9",
              stem.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let num = Int(stem), (1...2000).contains(num) else {
            return false
        }
        return true
    }

    package nonisolated static func isValidAOCDirectory(
        _ path: String,
        workDir: String? = nil,
        fm: FileManager = .default
    ) -> Bool {
        guard !path.isEmpty, !isSymlink(path, fm: fm) else { return false }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return false }
        if let workDir, !workDir.isEmpty, isInsideExternalDLCStaging(path, workDir: workDir) {
            return false
        }
        guard let entries = try? fm.contentsOfDirectory(atPath: path) else { return false }
        for entry in entries.sorted() where !entry.hasPrefix(".") {
            guard isValidDLCImageName(entry) else { continue }
            let full = path + "/" + entry
            guard !isSymlink(full, fm: fm),
                  RomFSArchive.hasValidRomFSHeader(atPath: full) else {
                continue
            }
            return true
        }
        return false
    }

    package nonisolated static func collectLocalAOCDirectory(
        titleID: String,
        outDir: String,
        gameName: String?,
        macAppPath: String?,
        oneGameIPAPath: String?,
        knownArchivePath: String?,
        workDir: String?,
        fm: FileManager = .default
    ) -> String? {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !tid.isEmpty else { return nil }

        var candidates: [String] = []
        var seen = Set<String>()
        func appendAOC(_ dir: String) {
            guard !dir.isEmpty else { return }
            let key = BuildSeedCache.canonicalFileIdentityKey(atPath: dir)
            guard seen.insert(key).inserted else { return }
            candidates.append(dir)
        }

        if let knownArchivePath, !knownArchivePath.isEmpty {
            let base = knownArchivePath.lowercased().hasSuffix(".img")
                ? (knownArchivePath as NSString).deletingLastPathComponent
                : knownArchivePath
            appendAOC(base + "/aoc")
        }

        if !outDir.isEmpty {
            let gamesRoot = outDir + "/games"
            if let gameName, !gameName.isEmpty {
                let safe = RomFSArchive.sanitizeGameName(gameName, fallback: tid)
                appendAOC(gamesRoot + "/" + safe + "/aoc")
                appendAOC(gamesRoot + "/" + gameName + "/aoc")
            }
            for dir in RomFSArchive.archiveDirectories(forTitleID: tid, gamesRoot: gamesRoot, fm: fm) {
                appendAOC(dir + "/aoc")
            }
            appendAOC(gamesRoot + "/" + tid + "/aoc")
            appendAOC(gamesRoot + "/" + tid.lowercased() + "/aoc")
        }

        if let oneGameIPAPath, !oneGameIPAPath.isEmpty {
            appendAOC(OneGameIPA.separateRomfsDirectory(forIPA: oneGameIPAPath) + "/aoc")
        }
        if !outDir.isEmpty {
            appendAOC(OneGameIPA.separateRomfsDirectory(forIPA: OneGameIPA.path(folder: outDir, titleID: tid)) + "/aoc")
        }

        func appendMacAppAOC(_ appPath: String) {
            guard !appPath.isEmpty else { return }
            appendAOC(appPath + "/Contents/PlugIns/AddOnContent.bundle/Contents/Resources/aoc")
            appendAOC(appPath + "/Contents/Resources/aoc")
        }

        if let macAppPath, !macAppPath.isEmpty {
            appendMacAppAOC(macAppPath)
        }
        if !outDir.isEmpty {
            if let gameName, !gameName.isEmpty {
                let safe = RomFSArchive.sanitizeGameName(gameName, fallback: tid)
                appendMacAppAOC(outDir + "/" + safe + ".app")
                appendMacAppAOC(outDir + "/" + gameName + ".app")
            }
            appendMacAppAOC(outDir + "/" + tid + ".app")
            if let entries = try? fm.contentsOfDirectory(atPath: outDir) {
                for entry in entries.sorted() where entry.hasSuffix(".app") {
                    appendMacAppAOC(outDir + "/" + entry)
                }
            }
        }

        if let workDir, !workDir.isEmpty {
            appendAOC(workDir + "/aoc")
        }

        return candidates.first { isValidAOCDirectory($0, workDir: workDir, fm: fm) }
    }

    package nonisolated static func existingIPACandidates(
        titleID: String,
        outDir: String,
        oneGameIPAPath: String?,
        fm: FileManager = .default
    ) -> [String] {
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var out: [String] = []
        var seen = Set<String>()
        func addIPA(_ path: String?) {
            guard let path, !path.isEmpty, !isSymlink(path, fm: fm) else { return }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return }
            let key = BuildSeedCache.canonicalFileIdentityKey(atPath: path)
            if seen.insert(key).inserted { out.append(path) }
        }
        addIPA(oneGameIPAPath)
        if !outDir.isEmpty && !tid.isEmpty {
            addIPA(OneGameIPA.path(folder: outDir, titleID: tid, upstream: .nxnative))
            addIPA(outDir + "/" + tid + ".ipa")
        }
        return out
    }

    /// Streams `Payload/<App>.app/aoc/<1..2000>.img` out of the first existing `.ipa` that contains valid DLC images.
    package nonisolated static func extractAOCFromExistingIPAs(
        ipaPaths: [String],
        stageDir: String,
        pythonPath: String,
        workDir: String? = nil,
        fm: FileManager = .default
    ) -> String? {
        for ipa in ipaPaths {
            guard !ipa.isEmpty, !isSymlink(ipa, fm: fm) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: ipa, isDirectory: &isDir), !isDir.boolValue else { continue }
            if extractWithSwiftZipCodec(ipaPath: ipa, stageDir: stageDir, fm: fm),
               isValidAOCDirectory(stageDir, workDir: workDir, fm: fm) {
                return stageDir
            }
            if !pythonPath.isEmpty, fm.isExecutableFile(atPath: pythonPath),
               extractWithPythonZipfile(ipaPath: ipa, stageDir: stageDir, pythonPath: pythonPath),
               isValidAOCDirectory(stageDir, workDir: workDir, fm: fm) {
                return stageDir
            }
            try? fm.removeItem(atPath: stageDir)
        }
        return nil
    }

    private nonisolated static func extractWithSwiftZipCodec(ipaPath: String, stageDir: String, fm: FileManager) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: ipaPath) else { return false }
        defer { try? handle.close() }
        let maxBudget = UInt64(64) * 1024 * 1024 * 1024
        guard let entries = try? ZipCodec.parseCentralDirectory(
            handle: handle,
            maxEntries: 50_000,
            maxTotalBytes: maxBudget
        ) else {
            return false
        }
        var targets: [(entry: ZipCodec.CentralEntry, fileName: String)] = []
        for entry in entries where !entry.isDirectory && !entry.isSymlink {
            let norm = entry.rawName.replacingOccurrences(of: "\\", with: "/")
            let parts = norm.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  parts[0] == "Payload",
                  parts[1].hasSuffix(".app"),
                  parts[2].lowercased() == "aoc" else {
                continue
            }
            let fileName = String(parts[3])
            guard isValidDLCImageName(fileName), entry.uncompressedSize >= 8 else { continue }
            let stemNum = Int(fileName.dropLast(4)) ?? 0
            targets.append((entry, "\(stemNum).img"))
        }
        guard !targets.isEmpty else { return false }
        do {
            try fm.createDirectory(atPath: stageDir, withIntermediateDirectories: true)
            var remainingBudget = maxBudget
            var placed = 0
            for item in targets {
                let dst = stageDir + "/" + item.fileName
                let part = stageDir + "/." + item.fileName + ".partial-" + UUID().uuidString.prefix(8)
                defer { try? fm.removeItem(atPath: part) }
                _ = fm.createFile(atPath: part, contents: nil)
                try ZipCodec.extractToFile(
                    handle: handle,
                    entry: item.entry,
                    destination: URL(fileURLWithPath: part),
                    remainingBudget: &remainingBudget
                )
                guard RomFSArchive.hasValidRomFSHeader(atPath: part) else { continue }
                if fm.fileExists(atPath: dst) {
                    _ = try fm.replaceItemAt(URL(fileURLWithPath: dst), withItemAt: URL(fileURLWithPath: part))
                } else {
                    try fm.moveItem(atPath: part, toPath: dst)
                }
                placed += 1
            }
            return placed > 0
        } catch {
            try? fm.removeItem(atPath: stageDir)
            return false
        }
    }

    private nonisolated static func extractWithPythonZipfile(ipaPath: String, stageDir: String, pythonPath: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-c", ipaExtractScript, ipaPath, stageDir]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return false
        }
        guard proc.terminationStatus == 0 else { return false }
        let countText = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (Int(countText) ?? 0) > 0
    }

    private nonisolated static func isInsideExternalDLCStaging(_ path: String, workDir: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let extBase = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().standardizedFileURL.path + "/external-dlc"
        for prefix in [extBase, extBase + ".partial", extBase + ".old.partial"] {
            if resolved == prefix || resolved.hasPrefix(prefix + "/") {
                return true
            }
        }
        return false
    }

    private nonisolated static func isSymlink(_ path: String, fm: FileManager) -> Bool {
        (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
    }
}
