import CryptoKit
import Darwin
import Foundation
import ShellUI
import SwitchSaveSync

/// Pre-launch cloud save inspection, backup creation and backup restoration for `ShellHost`, matching the binary format and
/// three-way comparison rules of `engine/dm/host/save_sync.c`.
public enum CloudSaveSyncCheck {
    public static let hashDigits = 32
    public static let keepBackups = 10
    public static let maxArchiveEntries = 10_000
    public static let maxArchiveBytes: UInt64 = 512 * 1024 * 1024

    private static let headerBytes = 8 + 4 + 4 + hashDigits + 8 + 24 + 64
    private static let entryHeaderBytes = 24
    private static let chunkBytes = 1 << 16
    private static let magic = Array("DMSYNC1\n".utf8)
    private static let endMarker = Array("DMSYNCE\n".utf8)
    private static let guestAttr = "org.d2rmobile.guest-name"
    private static let saveFolders = ["save", "save_device"]
    private static let sizeFiles = ["save.size", "save_device.size"]

    /// Metadata of one save snapshot (`hash == nil` means empty / no save files).
    public struct Save: Equatable, Sendable {
        public var hash: String?
        public var saved: Date?
        public var device: String?
        public var titleID: String?

        public init(hash: String?, saved: Date? = nil, device: String? = nil, titleID: String? = nil) {
            self.hash = hash
            self.saved = saved
            self.device = device
            self.titleID = titleID
        }

        public static let empty = Save(hash: nil)
    }

    /// Outcome of comparing local save, last-synced base hash and cloud archive before game launch.
    public enum Outcome: Equatable, Sendable {
        case same
        case onlyCloudChanged
        case onlyLocalChanged
        case noCloudSave
        case bothChanged
        case unreadable

        public var requiresPrompt: Bool {
            self == .bothChanged || self == .unreadable
        }
    }

    /// Player decision when `Outcome.requiresPrompt` is true.
    public enum Choice: Equatable, Sendable {
        case cloud
        case local
        case offline
    }

    /// Full pre-launch check report for one game.
    public struct Report: Equatable, Sendable {
        public var outcome: Outcome
        public var local: Save
        public var baseHash: String?
        public var cloud: Save?
        public var cloudFileURL: URL
        public var reason: String?

        public init(outcome: Outcome, local: Save, baseHash: String?, cloud: Save?, cloudFileURL: URL, reason: String? = nil) {
            self.outcome = outcome
            self.local = local
            self.baseHash = baseHash
            self.cloud = cloud
            self.cloudFileURL = cloudFileURL
            self.reason = reason
        }
    }

    /// One restorable backup directory under `<appFolder>/save-backups/`.
    public struct BackupInfo: Equatable, Sendable {
        public var url: URL
        public var name: String
        public var label: String

        public init(url: URL, name: String, label: String) {
            self.url = url
            self.name = name
            self.label = label
        }
    }

    // MARK: - Three-way decision (`ss_decide`)

    public static func decide(local: Save, base: String?, cloud: Save?) -> Outcome {
        guard let cloud else { return .unreadable }
        let l = local.hash ?? ""
        let r = cloud.hash ?? ""
        let b = base ?? ""
        if r.isEmpty { return l.isEmpty ? .same : .noCloudSave }
        if l == r { return .same }
        if l.isEmpty { return .onlyCloudChanged }
        if !b.isEmpty && l == b { return .onlyCloudChanged }
        if !b.isEmpty && r == b { return .onlyLocalChanged }
        return .bothChanged
    }

    /// Environment variable passed to the engine (`save_sync.c`, `read_choice`).
    /// When no conflict was found, `"ask"` tells the engine that a frontend owns conflict prompts so a race before mount will not overwrite either save.
    public static func nonInteractiveEnvironment() -> [String: String] {
        ["DM_SAVE_SYNC_CHOICE": "ask"]
    }

    public static func choiceEnvironment(_ choice: Choice, cloud: Save?) -> [String: String] {
        let key = "DM_SAVE_SYNC_CHOICE"
        switch choice {
        case .offline:
            return [key: "offline"]
        case .cloud:
            guard let hash = cloud?.hash, !hash.isEmpty else { return [:] }
            return [key: "cloud:\(hash)"]
        case .local:
            let hash = (cloud?.hash?.isEmpty == false) ? cloud!.hash! : "none"
            return [key: "local:\(hash)"]
        }
    }

    // MARK: - Paths & `.sync` base

    public static func saveURL(in appFolder: URL, slot: Int = 1) -> URL {
        appFolder.appendingPathComponent(ShellPlayerValidation.saveFolderName(slot: slot), isDirectory: true)
    }

    public static func backupsRoot(in appFolder: URL, slot: Int = 1) -> URL {
        appFolder.appendingPathComponent(ShellPlayerValidation.saveFolderName(slot: slot) + "-backups", isDirectory: true)
    }

    /// Mirrors `cloud_path_user` in `save_sync.c`: `<folder>/save.dmsync` (slot 1) or `save_user<slot>.dmsync` (slots 2...8),
    /// under `<folder>/<TITLEID>/` unless `folder` is already named `<TITLEID>`.
    public static func cloudFileURL(folder: URL, titleID: String, slot: Int = 1) -> URL {
        let upper = titleID.uppercased()
        let fileName = ShellPlayerValidation.cloudArchiveName(slot: slot)
        if folder.lastPathComponent.caseInsensitiveCompare(upper) == .orderedSame {
            return folder.appendingPathComponent(fileName, isDirectory: false)
        }
        return folder.appendingPathComponent(upper, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    public static func base(save: URL) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: save.path + ".sync")) else { return nil }
        var found: String?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("base\t") {
            let hash = line.dropFirst(5).prefix(hashDigits)
            if hash.count == hashDigits, hash.allSatisfy({ isLowerHex($0) }) {
                found = String(hash)
            }
        }
        return found
    }

    @discardableResult
    public static func writeBase(save: URL, hash: String) -> Bool {
        guard hash.count == hashDigits, hash.allSatisfy({ isLowerHex($0) }) else { return false }
        let syncPath = save.path + ".sync"
        let tmpPath = syncPath + ".tmp"
        let parent = save.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let content = "# save sync (dm/host/save_sync.h): the save last known to be the same here and in the cloud\nbase\t\(hash)\n"
        do {
            try Data(content.utf8).write(to: URL(fileURLWithPath: tmpPath), options: [])
            if rename(tmpPath, syncPath) != 0 {
                unlink(tmpPath)
                return false
            }
            return true
        } catch {
            unlink(tmpPath)
            return false
        }
    }

    public static func clearBase(save: URL) {
        try? FileManager.default.removeItem(atPath: save.path + ".sync")
    }

    // MARK: - Pre-launch check

    /// Inspects the cloud folder and local save off the main actor. Triggers download of an undownloaded `.save.dmsync.icloud`
    /// placeholder with a bounded wait so launch never hangs indefinitely.
    public static func inspect(cloudFolder: URL, titleID: String, appFolder: URL,
                               slot: Int = 1,
                               downloadTimeout: TimeInterval = 4.0,
                               fileManager fm: FileManager = .default) -> Report {
        let save = saveURL(in: appFolder, slot: slot)
        let local = localSave(save: save, includeDevice: slot == 1) ?? .empty
        let baseHash = base(save: save)
        let cloudFile = cloudFileURL(folder: cloudFolder, titleID: titleID, slot: slot)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cloudFolder.path, isDirectory: &isDir), isDir.boolValue else {
            return Report(outcome: .unreadable, local: local, baseHash: baseHash, cloud: nil, cloudFileURL: cloudFile,
                          reason: hostText("The cloud saves folder could not be reached on this device."))
        }

        let placeholder = cloudFile.deletingLastPathComponent()
            .appendingPathComponent(".\(cloudFile.lastPathComponent).icloud", isDirectory: false)
        if !fm.fileExists(atPath: cloudFile.path), fm.fileExists(atPath: placeholder.path) {
            try? fm.startDownloadingUbiquitousItem(at: cloudFile)
            let deadline = Date().addingTimeInterval(max(0, downloadTimeout))
            while !fm.fileExists(atPath: cloudFile.path) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if !fm.fileExists(atPath: cloudFile.path) {
                return Report(outcome: .unreadable, local: local, baseHash: baseHash, cloud: nil, cloudFileURL: cloudFile,
                              reason: hostText("The cloud saves folder could not be reached on this device."))
            }
        }

        guard fm.fileExists(atPath: cloudFile.path) else {
            let outcome = decide(local: local, base: baseHash, cloud: .empty)
            return Report(outcome: outcome, local: local, baseHash: baseHash, cloud: .empty, cloudFileURL: cloudFile)
        }

        guard let verified = readArchive(at: cloudFile, into: nil) else {
            return Report(outcome: .unreadable, local: local, baseHash: baseHash, cloud: nil, cloudFileURL: cloudFile,
                          reason: hostText("The save file in iCloud Drive is damaged or incomplete."))
        }

        if let packedTitle = verified.titleID,
           !packedTitle.isEmpty,
           packedTitle.caseInsensitiveCompare(titleID) != .orderedSame {
            return Report(outcome: .unreadable, local: local, baseHash: baseHash, cloud: nil, cloudFileURL: cloudFile,
                          reason: hostText("The save file in iCloud Drive belongs to another game."))
        }

        let outcome = decide(local: local, base: baseHash, cloud: verified)
        return Report(outcome: outcome, local: local, baseHash: baseHash, cloud: verified, cloudFileURL: cloudFile)
    }

    // MARK: - Applying conflict choices & backups

    /// Applies the player's conflict resolution before launching the engine:
    /// - `.cloud`: backs up any non-empty local save into `save-backups/<timestamp> local`, atomically unpacks the verified cloud
    ///   archive into `save` and `save_device`, writes `save.sync`, and returns `DM_SAVE_SYNC_CHOICE=cloud:<hash>`.
    /// - `.local`: unpacks the verified cloud archive into `save-backups/<timestamp> cloud` so it is never lost, updates `save.sync`
    ///   to the cloud hash so `save_sync.c` pushes local without duplicating the backup, and returns `DM_SAVE_SYNC_CHOICE=local:<hash>`.
    /// - `.offline`: leaves local and cloud untouched and returns `DM_SAVE_SYNC_CHOICE=offline`.
    public static func applyChoice(_ choice: Choice, report: Report, appFolder: URL, slot: Int = 1, now: Date = Date(),
                                   fileManager fm: FileManager = .default) throws -> [String: String] {
        try applyChoiceCapturingBackup(choice, report: report, appFolder: appFolder, slot: slot, now: now, fileManager: fm).env
    }

    /// R3-05: Returns environment variables passed to the engine and the newly created `cloud` backup folder name so it can be protected and pruned after publish.
    public static func applyChoiceCapturingBackup(
        _ choice: Choice,
        report: Report,
        appFolder: URL,
        slot: Int = 1,
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) throws -> (env: [String: String], createdCloudBackupName: String?) {
        let save = saveURL(in: appFolder, slot: slot)
        switch choice {
        case .offline:
            return (choiceEnvironment(.offline, cloud: nil), nil)

        case .cloud:
            guard let cloud = report.cloud, let cloudHash = cloud.hash, !cloudHash.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let staging = appFolder.appendingPathComponent("\(save.lastPathComponent).sync-stage-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            guard let unpacked = readArchive(at: report.cloudFileURL, into: staging),
                  unpacked.hash == cloudHash else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var createdBackup: URL?
            if hasLocalSaveEntries(in: appFolder, slot: slot) {
                createdBackup = try backupLocalSave(in: appFolder, slot: slot, now: now, prune: false, fileManager: fm)
            }
            try replaceSaveFolders(in: appFolder, from: staging, slot: slot, fileManager: fm)
            if let createdBackup {
                pruneBackups(
                    in: backupsRoot(in: appFolder, slot: slot),
                    side: "local",
                    protectedNames: [createdBackup.lastPathComponent],
                    fileManager: fm
                )
            }
            _ = writeBase(save: save, hash: cloudHash)
            return (choiceEnvironment(.cloud, cloud: cloud), nil)

        case .local:
            var createdCloudBackupName: String?
            if let cloud = report.cloud, let cloudHash = cloud.hash, !cloudHash.isEmpty {
                // R3-05: Explicitly throw stale if the report claims a conflicting cloud save that disappeared before backup instead of skipping silently.
                guard fm.fileExists(atPath: report.cloudFileURL.path) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                // R2-07: Verify the cloud file on disk still matches the report before backing it up.
                guard let currentCloud = readArchive(at: report.cloudFileURL, into: nil),
                      currentCloud.hash == cloudHash else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let root = backupsRoot(in: appFolder, slot: slot)
                let backupDir = try SwitchSaveBackup.backupArchive(
                    at: report.cloudFileURL,
                    toBackupsRoot: root,
                    side: "cloud",
                    now: now,
                    prune: false,
                    metadata: SwitchBackupMetadata(side: "cloud", playerSlot: slot, savedAt: now),
                    allowCorruptRescue: true,
                    fileManager: fm
                )
                createdCloudBackupName = backupDir.lastPathComponent
                // R2-07: Do not prune historical cloud backups before the engine publishes the new cloud save.
                // Pruning waits until publish succeeds so failed launches preserve all existing backups (R3-05).
                guard writeBase(save: save, hash: cloudHash) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            return (choiceEnvironment(.local, cloud: report.cloud), createdCloudBackupName)
        }
    }

    /// R2-07: Prunes historical `cloud` backups to 10 only after the local save has been confirmed published to the cloud.
    public static func pruneCloudBackupsAfterPublish(
        in appFolder: URL,
        slot: Int = 1,
        protectedNames: Set<String> = [],
        fileManager fm: FileManager = .default
    ) {
        pruneBackups(
            in: backupsRoot(in: appFolder, slot: slot),
            side: "cloud",
            protectedNames: protectedNames,
            fileManager: fm
        )
    }

    // MARK: - Local save scanning & packing (`ss_scan` / `ss_pack`)

    public static func localSave(save: URL, includeDevice: Bool = true) -> Save? {
        var sha = SHA256()
        var files = 0
        var newest: Int64 = 0
        let folders = includeDevice ? saveFolders : ["save"]
        for (index, folder) in folders.enumerated() {
            let dir = index == 0 ? save.path : save.path + "_device"
            guard hasEntries(dir) else { continue }
            guard walk(dir, folder, { abs, rel, st in
                let isFile = (st.st_mode & S_IFMT) == S_IFREG
                var guest = [UInt8](repeating: 0, count: 1024)
                var gl = getxattr(abs, guestAttr, &guest, guest.count, 0, XATTR_NOFOLLOW)
                if gl < 0 { gl = 0 }
                let pathBytes = Array(rel.utf8)
                guard pathBytes.count <= Int(UInt16.max), gl <= Int(UInt16.max) else { return false }
                var h = [UInt8](repeating: 0, count: 16)
                h[0] = isFile ? 2 : 1
                putLE(UInt16(pathBytes.count), into: &h, at: 2)
                putLE(UInt16(gl), into: &h, at: 4)
                putLE(isFile ? UInt64(max(0, st.st_size)) : 0, into: &h, at: 8)
                sha.update(data: h)
                sha.update(data: pathBytes)
                sha.update(data: guest.prefix(gl))
                guard isFile else { return true }
                guard let stream = InputStream(fileAtPath: abs) else { return false }
                stream.open()
                defer { stream.close() }
                var remaining = Int64(st.st_size)
                var buffer = [UInt8](repeating: 0, count: chunkBytes)
                while remaining > 0 {
                    let count = stream.read(&buffer, maxLength: Int(min(Int64(buffer.count), remaining)))
                    if count <= 0 { return false }
                    sha.update(data: buffer.prefix(count))
                    remaining -= Int64(count)
                }
                files += 1
                let mt = Int64(st.st_mtimespec.tv_sec)
                if mt > 0 { newest = max(newest, mt) }
                return true
            }) else { return nil }
        }
        if files > 0 {
            for index in 0..<folders.count {
                switch readSizeRecord(at: sizeFilePath(save: save, index: index)) {
                case .ioError: return nil
                case .absentOrInvalid: continue
                case .loaded(let canonical, let mt):
                    let pathBytes = Array(sizeFiles[index].utf8)
                    let payload = Array(canonical.utf8)
                    var h = [UInt8](repeating: 0, count: 16)
                    h[0] = 3
                    putLE(UInt16(pathBytes.count), into: &h, at: 2)
                    putLE(UInt16(0), into: &h, at: 4)
                    putLE(UInt64(payload.count), into: &h, at: 8)
                    sha.update(data: h)
                    sha.update(data: pathBytes)
                    sha.update(data: payload)
                    if mt > 0 { newest = max(newest, mt) }
                }
            }
        }
        guard files > 0 else { return .empty }
        let digest = sha.finalize()
        let hash = digest.prefix(hashDigits / 2).map { String(format: "%02x", $0) }.joined()
        return Save(hash: hash, saved: newest > 0 ? Date(timeIntervalSince1970: TimeInterval(newest)) : nil)
    }

    /// Packs `<save>` (and `<save>_device` when `includeDevice` is true) into a `DMSYNC1` archive matching `ss_pack` in `save_sync.c`.
    @discardableResult
    public static func packSave(save: URL, titleID: String, device: String = "iPhone", to destination: URL,
                                includeDevice: Bool = true,
                                fileManager fm: FileManager = .default) -> Save? {
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil),
              let out = try? FileHandle(forWritingTo: destination) else { return nil }

        var sha = SHA256()
        var entries: UInt32 = 0
        var files = 0
        var newest: Int64 = 0
        var failed = false
        let folders = includeDevice ? saveFolders : ["save"]

        do {
            try out.write(contentsOf: Data(repeating: 0, count: headerBytes))
            for (index, folder) in folders.enumerated() {
                let dir = index == 0 ? save.path : save.path + "_device"
                guard hasEntries(dir) else { continue }
                let ok = walk(dir, folder) { abs, rel, st in
                    guard entries < UInt32(maxArchiveEntries) else { return false }
                    let isFile = (st.st_mode & S_IFMT) == S_IFREG
                    var guest = [UInt8](repeating: 0, count: 1024)
                    var gl = getxattr(abs, guestAttr, &guest, guest.count, 0, XATTR_NOFOLLOW)
                    if gl < 0 { gl = 0 }
                    let pathBytes = Array(rel.utf8)
                    guard pathBytes.count <= Int(UInt16.max), gl <= Int(UInt16.max) else { return false }
                    let size = isFile ? UInt64(max(0, st.st_size)) : 0
                    let mt = Int64(st.st_mtimespec.tv_sec)
                    var h = [UInt8](repeating: 0, count: entryHeaderBytes)
                    h[0] = isFile ? 2 : 1
                    putLE(UInt16(pathBytes.count), into: &h, at: 2)
                    putLE(UInt16(gl), into: &h, at: 4)
                    putLE(size, into: &h, at: 8)
                    putLE(mt, into: &h, at: 16)
                    sha.update(data: h.prefix(16))
                    sha.update(data: pathBytes)
                    sha.update(data: guest.prefix(gl))
                    do {
                        try out.write(contentsOf: Data(h))
                        try out.write(contentsOf: Data(pathBytes))
                        if gl > 0 { try out.write(contentsOf: Data(guest.prefix(gl))) }
                    } catch {
                        return false
                    }
                    entries += 1
                    guard isFile else { return true }
                    guard let stream = InputStream(fileAtPath: abs) else { return false }
                    stream.open()
                    defer { stream.close() }
                    var remaining = size
                    var buffer = [UInt8](repeating: 0, count: chunkBytes)
                    while remaining > 0 {
                        let chunkLen = Int(min(UInt64(buffer.count), remaining))
                        let got = stream.read(&buffer, maxLength: chunkLen)
                        if got <= 0 { return false }
                        sha.update(data: buffer.prefix(got))
                        do {
                            try out.write(contentsOf: Data(buffer.prefix(got)))
                        } catch {
                            return false
                        }
                        remaining -= UInt64(got)
                    }
                    files += 1
                    if mt > 0 { newest = max(newest, mt) }
                    return true
                }
                if !ok {
                    failed = true
                    break
                }
            }
            if !failed && files > 0 {
                for index in 0..<folders.count {
                    switch readSizeRecord(at: sizeFilePath(save: save, index: index)) {
                    case .ioError:
                        failed = true
                    case .absentOrInvalid:
                        continue
                    case .loaded(let canonical, let mt):
                        guard entries < UInt32(maxArchiveEntries) else {
                            failed = true
                            break
                        }
                        let pathBytes = Array(sizeFiles[index].utf8)
                        let payload = Array(canonical.utf8)
                        var h = [UInt8](repeating: 0, count: entryHeaderBytes)
                        h[0] = 3
                        putLE(UInt16(pathBytes.count), into: &h, at: 2)
                        putLE(UInt16(0), into: &h, at: 4)
                        putLE(UInt64(payload.count), into: &h, at: 8)
                        putLE(mt, into: &h, at: 16)
                        sha.update(data: h.prefix(16))
                        sha.update(data: pathBytes)
                        sha.update(data: payload)
                        try out.write(contentsOf: Data(h))
                        try out.write(contentsOf: Data(pathBytes))
                        try out.write(contentsOf: Data(payload))
                        entries += 1
                        if mt > 0 { newest = max(newest, mt) }
                    }
                    if failed { break }
                }
            }
            if !failed {
                try out.write(contentsOf: Data(endMarker))
                let digest = sha.finalize()
                let hash = files > 0 ? digest.prefix(hashDigits / 2).map { String(format: "%02x", $0) }.joined() : ""
                var hdr = [UInt8](repeating: 0, count: headerBytes)
                for (i, b) in magic.enumerated() { hdr[i] = b }
                putLE(UInt32(1), into: &hdr, at: 8)
                putLE(entries, into: &hdr, at: 12)
                writeFixedCString(hash, into: &hdr, range: 16..<48, nullTerminated: false)
                putLE(newest, into: &hdr, at: 48)
                writeFixedCString(titleID.uppercased(), into: &hdr, range: 56..<80, nullTerminated: true)
                writeFixedCString(device, into: &hdr, range: 80..<144, nullTerminated: true)
                try out.seek(toOffset: 0)
                try out.write(contentsOf: Data(hdr))
                try out.synchronize()
                try out.close()
                return Save(hash: hash.isEmpty ? nil : hash,
                            saved: newest > 0 ? Date(timeIntervalSince1970: TimeInterval(newest)) : nil,
                            device: device,
                            titleID: titleID.uppercased())
            }
        } catch {
            failed = true
        }
        try? out.close()
        try? fm.removeItem(at: destination)
        return nil
    }

    // MARK: - Verified `DMSYNC1` archive reading & bounded extraction (`ss_read`)

    /// Verifies every entry, path, checksum and end marker of a `DMSYNC1` bundle, optionally unpacking into `targetRoot`.
    /// Cleans any partial files under `targetRoot` if verification or extraction fails.
    public static func readArchive(at bundleURL: URL, into targetRoot: URL?, fileManager fm: FileManager = .default) -> Save? {
        guard let handle = try? FileHandle(forReadingFrom: bundleURL) else { return nil }
        defer { try? handle.close() }

        func fail() -> Save? {
            if let targetRoot {
                for folder in saveFolders {
                    try? fm.removeItem(at: targetRoot.appendingPathComponent(folder, isDirectory: true))
                }
                for sf in sizeFiles {
                    try? fm.removeItem(at: targetRoot.appendingPathComponent(sf, isDirectory: false))
                }
            }
            return nil
        }

        guard let hdr = readExact(handle, count: headerBytes),
              Array(hdr.prefix(8)) == magic else { return fail() }
        let version = loadLE(UInt32.self, from: hdr, at: 8)
        let entryCount = loadLE(UInt32.self, from: hdr, at: 12)
        guard version == 1, entryCount <= UInt32(maxArchiveEntries) else { return fail() }

        let wantHash = readCString(hdr, range: 16..<48)
        let savedSec = loadLE(Int64.self, from: hdr, at: 48)
        let packedTitle = readCString(hdr, range: 56..<79)
        let device = readCString(hdr, range: 80..<143)

        if !wantHash.isEmpty {
            guard wantHash.count == hashDigits, wantHash.allSatisfy({ isLowerHex($0) }) else { return fail() }
        }

        var sha = SHA256()
        var files = 0
        var usedBytes: UInt64 = 0
        var seenSizeMask: UInt32 = 0

        for _ in 0..<entryCount {
            guard let eh = readExact(handle, count: entryHeaderBytes) else { return fail() }
            let kind = eh[0]
            let pathLen = Int(loadLE(UInt16.self, from: eh, at: 2))
            let guestLen = Int(loadLE(UInt16.self, from: eh, at: 4))
            let size = loadLE(UInt64.self, from: eh, at: 8)
            let mtime = loadLE(Int64.self, from: eh, at: 16)

            guard (kind == 1 || kind == 2 || kind == 3),
                  pathLen > 0, pathLen < Int(PATH_MAX),
                  guestLen <= 1024 else {
                return fail()
            }
            if kind == 1 && size != 0 { return fail() }
            if kind == 3 && (guestLen != 0 || size == 0 || size >= 128) { return fail() }
            if kind == 2 {
                guard size <= maxArchiveBytes - usedBytes else { return fail() }
                usedBytes += size
            }

            guard let pathData = readExact(handle, count: pathLen),
                  let guestData = readExact(handle, count: guestLen),
                  !pathData.contains(0),
                  let relPath = String(bytes: pathData, encoding: .utf8) else {
                return fail()
            }

            if kind == 3 {
                guard let si = sizeFiles.firstIndex(of: relPath) else { return fail() }
                let bit = UInt32(1) << UInt32(si)
                guard (seenSizeMask & bit) == 0,
                      let sizePayload = readExact(handle, count: Int(size)),
                      parseSizeRecord(sizePayload) != nil else {
                    return fail()
                }
                seenSizeMask |= bit
                sha.update(data: eh.prefix(16))
                sha.update(data: pathData)
                sha.update(data: sizePayload)
                if let targetRoot {
                    do {
                        try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)
                    } catch {
                        return fail()
                    }
                    let targetURL = targetRoot.appendingPathComponent(relPath, isDirectory: false)
                    let fd = open(targetURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
                    if fd < 0 { return fail() }
                    let wroteOK = sizePayload.withUnsafeBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return true }
                        return writeAll(fd: fd, ptr: base, count: sizePayload.count)
                    }
                    // B11: Keep entry mtime as 0 (unknown) when <= 0 instead of falling back to savedSec, which may reflect container write time.
                    let effectiveMtime: Int64 = mtime > 0 ? mtime : 0
                    var times = [timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0), timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0)]
                    _ = futimens(fd, &times)
                    let closeRC = close(fd)
                    if !wroteOK || closeRC != 0 { return fail() }
                }
                continue
            }

            guard isSafeArchivePath(relPath) else {
                return fail()
            }

            sha.update(data: eh.prefix(16))
            sha.update(data: pathData)
            sha.update(data: guestData)

            var outFD: Int32 = -1
            defer {
                if outFD >= 0 { close(outFD) }
            }

            if let targetRoot {
                let targetURL = targetRoot.appendingPathComponent(relPath, isDirectory: kind == 1)
                let targetPath = targetURL.path
                if kind == 1 {
                    do {
                        try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                    } catch {
                        return fail()
                    }
                } else {
                    do {
                        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    } catch {
                        return fail()
                    }
                    outFD = open(targetPath, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                    if outFD < 0 { return fail() }
                }
                if guestLen > 0 {
                    let rc = guestData.withUnsafeBytes { raw -> Int32 in
                        guard let base = raw.baseAddress else { return -1 }
                        return setxattr(targetPath, guestAttr, base, guestLen, 0, XATTR_NOFOLLOW)
                    }
                    if rc != 0 { return fail() }
                }
            }

            var remaining = size
            while remaining > 0 {
                let step = Int(min(UInt64(chunkBytes), remaining))
                guard let chunk = readExact(handle, count: step) else { return fail() }
                sha.update(data: chunk)
                if outFD >= 0 {
                    let wroteOK = chunk.withUnsafeBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return true }
                        return writeAll(fd: outFD, ptr: base, count: step)
                    }
                    if !wroteOK { return fail() }
                }
                remaining -= UInt64(step)
            }

            if outFD >= 0 {
                // B11: Keep entry mtime as 0 (unknown) when <= 0 instead of falling back to savedSec, which may reflect container write time.
                let effectiveMtime: Int64 = mtime > 0 ? mtime : 0
                var times = [timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0), timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0)]
                _ = futimens(outFD, &times)
                let closeRC = close(outFD)
                outFD = -1
                if closeRC != 0 { return fail() }
            }

            if kind == 2 {
                files += 1
            }
        }

        if seenSizeMask != 0 && files == 0 {
            return fail()
        }

        guard let tail = readExact(handle, count: endMarker.count),
              Array(tail) == endMarker else {
            return fail()
        }
        // Refuse trailing garbage bytes just as `fgetc(f) != EOF` does in `save_sync.c`.
        do {
            if let extra = try handle.read(upToCount: 1), !extra.isEmpty {
                return fail()
            }
        } catch {
            return fail()
        }

        let computed = files > 0 ? sha.finalize().prefix(hashDigits / 2).map { String(format: "%02x", $0) }.joined() : ""
        guard computed == wantHash else { return fail() }

        return Save(
            hash: computed.isEmpty ? nil : computed,
            saved: savedSec > 0 ? Date(timeIntervalSince1970: TimeInterval(savedSec)) : nil,
            device: device.isEmpty ? nil : device,
            titleID: packedTitle.isEmpty ? nil : packedTitle
        )
    }

    /// Validates an archive relative path: must start with `save/` or `save_device/`, with no leading slash, backslash, colon,
    /// empty segment, `.` or `..` segment.
    static func isSafeArchivePath(_ path: String) -> Bool {
        guard path.hasPrefix("save/") || path.hasPrefix("save_device/") else { return false }
        if path.contains("\\") || path.contains(":") || path.hasSuffix("/") { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." { return false }
        }
        return true
    }

    // MARK: - Local backup listing & restoration (`save-backups/`)

    /// Returns the newest restorable backup in `<appFolder>/<save>-backups/`, or nil when none exists.
    public static func latestBackup(in appFolder: URL, slot: Int = 1, fileManager fm: FileManager = .default) -> BackupInfo? {
        listBackups(in: appFolder, slot: slot, fileManager: fm).first
    }

    /// Lists restorable backups under `<appFolder>/<save>-backups/` newest-first.
    /// CODE-13: sorts by `(timestamp, suffixInt)` so `2 < 10`.
    /// PLAN-08: includes seconds/suffix on same-minute collisions plus short device ID / player slot from metadata.
    public static func listBackups(in appFolder: URL, slot: Int = 1, fileManager fm: FileManager = .default) -> [BackupInfo] {
        let root = backupsRoot(in: appFolder, slot: slot)
        guard let rawNames = namesInByteOrder(root.path) else { return [] }
        let sortedNames = rawNames.sorted(by: SwitchSaveBackup.compareBackupNames)
        var validEntries: [(name: String, dir: URL, minutePrefix: String)] = []
        var minuteCounts: [String: Int] = [:]
        for name in sortedNames where !name.hasPrefix(".") {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
                  backupHasSavePayload(dir) else { continue }
            let minutePrefix = String(name.prefix(16))
            minuteCounts[minutePrefix, default: 0] += 1
            validEntries.append((name: name, dir: dir, minutePrefix: minutePrefix))
        }
        let backups: [BackupInfo] = validEntries.map { entry in
            let meta = SwitchSaveBackup.loadMetadata(in: entry.dir)
            let includeSeconds = (minuteCounts[entry.minutePrefix] ?? 0) > 1
            return BackupInfo(
                url: entry.dir,
                name: entry.name,
                label: displayLabel(forBackupName: entry.name, metadata: meta, includeSeconds: includeSeconds)
            )
        }
        return backups.reversed()
    }

    public static func restoreLatestBackup(in appFolder: URL, slot: Int = 1, now: Date = Date(),
                                           fileManager fm: FileManager = .default) throws -> BackupInfo {
        guard let chosen = latestBackup(in: appFolder, slot: slot, fileManager: fm) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try restoreBackup(chosen, in: appFolder, slot: slot, now: now, fileManager: fm)
        return chosen
    }

    public static func restoreBackup(_ backup: BackupInfo, in appFolder: URL, slot: Int = 1, now: Date = Date(),
                                     fileManager fm: FileManager = .default) throws {
        guard backupHasSavePayload(backup.url) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let save = saveURL(in: appFolder, slot: slot)
        let folders = slot == 1 ? saveFolders : ["save"]
        let staging = appFolder.appendingPathComponent("\(save.lastPathComponent).restore-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for (index, folder) in folders.enumerated() {
            let src = backup.url.appendingPathComponent(folder, isDirectory: true)
            if hasEntries(src.path) {
                try fm.copyItem(at: src, to: staging.appendingPathComponent(folder, isDirectory: true))
            }
            let szSrc = backup.url.appendingPathComponent(sizeFiles[index], isDirectory: false)
            if fm.fileExists(atPath: szSrc.path) {
                try fm.copyItem(at: szSrc, to: staging.appendingPathComponent(sizeFiles[index], isDirectory: false))
            }
        }
        var createdBackup: URL?
        if hasLocalSaveEntries(in: appFolder, slot: slot) {
            createdBackup = try backupLocalSave(in: appFolder, slot: slot, now: now, prune: false, protectedNames: [backup.name], fileManager: fm)
        }
        try replaceSaveFolders(in: appFolder, from: staging, slot: slot, fileManager: fm)
        if let createdBackup {
            pruneBackups(
                in: backupsRoot(in: appFolder, slot: slot),
                side: "local",
                protectedNames: [backup.name, createdBackup.lastPathComponent],
                fileManager: fm
            )
        }
        clearBase(save: save)
    }

    // MARK: - Atomic folder swap & backup helpers

    private static func targetFolder(_ folder: String, in appFolder: URL, slot: Int) -> URL {
        folder == "save" ? saveURL(in: appFolder, slot: slot) : appFolder.appendingPathComponent(folder, isDirectory: true)
    }

    private static func hasLocalSaveEntries(in appFolder: URL, slot: Int = 1) -> Bool {
        let folders = slot == 1 ? saveFolders : ["save"]
        return folders.contains { hasEntries(targetFolder($0, in: appFolder, slot: slot).path) }
    }

    private static func backupHasSavePayload(_ dir: URL) -> Bool {
        saveFolders.contains { hasEntries(dir.appendingPathComponent($0, isDirectory: true).path) }
    }

    /// CODE-06 + CODE-07: stages local backup inside a hidden sibling directory and publishes atomically via `renamex_np(..., RENAME_EXCL)`;
    /// pruning defaults to deferred (`false`) so failed replacements never discard older history.
    @discardableResult
    static func backupLocalSave(in appFolder: URL, slot: Int = 1, now: Date, prune: Bool = false, protectedNames: Set<String> = [],
                                fileManager fm: FileManager = .default) throws -> URL {
        let root = backupsRoot(in: appFolder, slot: slot)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".backup-stage-\(UUID().uuidString)", isDirectory: true)
        var published = false
        defer {
            if !published { try? fm.removeItem(at: staging) }
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let save = saveURL(in: appFolder, slot: slot)
        let folders = slot == 1 ? saveFolders : ["save"]
        for (index, folder) in folders.enumerated() {
            let src = targetFolder(folder, in: appFolder, slot: slot)
            if hasEntries(src.path) {
                try fm.copyItem(at: src, to: staging.appendingPathComponent(folder, isDirectory: true))
            }
            let szSrc = URL(fileURLWithPath: sizeFilePath(save: save, index: index))
            if fm.fileExists(atPath: szSrc.path) {
                try fm.copyItem(at: szSrc, to: staging.appendingPathComponent(sizeFiles[index], isDirectory: false))
            }
        }
        let meta = SwitchBackupMetadata(side: "local", playerSlot: slot, savedAt: now)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let metaData = try? encoder.encode(meta) {
            try metaData.write(to: staging.appendingPathComponent(SwitchBackupMetadata.fileName, isDirectory: false), options: .atomic)
        }
        let backupDir = try SwitchSaveBackup.publishDirectoryAtomically(staging: staging, into: root, side: "local", now: now)
        published = true
        if prune {
            var keep = protectedNames
            keep.insert(backupDir.lastPathComponent)
            pruneBackups(in: root, side: "local", protectedNames: keep, fileManager: fm)
        }
        return backupDir
    }

    /// Replaces the slot's committed save folder(s) from `stagedRoot` with precise rollback (CR-03):
    /// tracks every actually moved original and every actually installed new entry so failures never remove untouched
    /// originals (e.g. `save_device` / `.size`), restores moved items in reverse order, and keeps `rollbackRoot` if any
    /// restore step fails.
    static func replaceSaveFolders(
        in appFolder: URL,
        from stagedRoot: URL,
        slot: Int = 1,
        fileManager fm: FileManager = .default,
        faultHook: ((String) throws -> Void)? = nil
    ) throws {
        try fm.createDirectory(at: appFolder, withIntermediateDirectories: true)
        let mainSave = saveURL(in: appFolder, slot: slot)
        let folders = slot == 1 ? saveFolders : ["save"]
        let rollbackRoot = appFolder.appendingPathComponent("\(mainSave.lastPathComponent).rollback-\(UUID().uuidString)", isDirectory: true)
        var movedOld: [(backup: URL, target: URL, label: String)] = []
        var installedNew: [URL] = []
        var swappedOK = false
        defer {
            if swappedOK {
                try? fm.removeItem(at: rollbackRoot)
            }
        }

        do {
            try fm.createDirectory(at: rollbackRoot, withIntermediateDirectories: true)
            for (index, folder) in folders.enumerated() {
                let target = targetFolder(folder, in: appFolder, slot: slot)
                if fm.fileExists(atPath: target.path) {
                    try faultHook?("beforeMoveOld:\(folder)")
                    let backup = rollbackRoot.appendingPathComponent(folder, isDirectory: true)
                    try fm.moveItem(at: target, to: backup)
                    movedOld.append((backup: backup, target: target, label: folder))
                    try faultHook?("afterMoveOld:\(folder)")
                }
                let sizeName = sizeFiles[index]
                let szTarget = URL(fileURLWithPath: sizeFilePath(save: mainSave, index: index))
                if fm.fileExists(atPath: szTarget.path) {
                    try faultHook?("beforeMoveOld:\(sizeName)")
                    let backup = rollbackRoot.appendingPathComponent(sizeName, isDirectory: false)
                    try fm.moveItem(at: szTarget, to: backup)
                    movedOld.append((backup: backup, target: szTarget, label: sizeName))
                    try faultHook?("afterMoveOld:\(sizeName)")
                }
            }
            try faultHook?("afterMoveOld")
            for (index, folder) in folders.enumerated() {
                let incoming = stagedRoot.appendingPathComponent(folder, isDirectory: true)
                let target = targetFolder(folder, in: appFolder, slot: slot)
                if fm.fileExists(atPath: incoming.path) {
                    try faultHook?("beforeMoveIncoming:\(folder)")
                    try fm.moveItem(at: incoming, to: target)
                    installedNew.append(target)
                    try faultHook?("afterMoveIncoming:\(folder)")
                }
                let sizeName = sizeFiles[index]
                let incomingSize = stagedRoot.appendingPathComponent(sizeName, isDirectory: false)
                let szTarget = URL(fileURLWithPath: sizeFilePath(save: mainSave, index: index))
                if fm.fileExists(atPath: incomingSize.path) {
                    try faultHook?("beforeMoveIncoming:\(sizeName)")
                    try fm.moveItem(at: incomingSize, to: szTarget)
                    installedNew.append(szTarget)
                    try faultHook?("afterMoveIncoming:\(sizeName)")
                }
            }
            try faultHook?("afterMoveIncoming")
            if !fm.fileExists(atPath: mainSave.path) {
                try faultHook?("beforeCreateEmptySave")
                try fm.createDirectory(at: mainSave, withIntermediateDirectories: true)
                installedNew.append(mainSave)
            }
            swappedOK = true
        } catch {
            var restoredAll = true
            for installed in installedNew.reversed() {
                if fm.fileExists(atPath: installed.path) {
                    do {
                        try fm.removeItem(at: installed)
                    } catch {
                        restoredAll = false
                    }
                }
            }
            for item in movedOld.reversed() {
                do {
                    try faultHook?("beforeRestore:\(item.label)")
                    try fm.moveItem(at: item.backup, to: item.target)
                } catch {
                    restoredAll = false
                }
            }
            if restoredAll {
                try? fm.removeItem(at: rollbackRoot)
            }
            throw error
        }
    }

    static func pruneBackups(in backupsRoot: URL, side: String, protectedNames: Set<String>, fileManager fm: FileManager = .default) {
        SwitchSaveBackup.pruneBackups(
            in: backupsRoot,
            side: side,
            keep: keepBackups,
            protectedNames: protectedNames,
            fileManager: fm
        )
    }

    /// Matches `is_backup` in `save_sync.c`: `"YYYY-MM-DD HH.MM.SS <side>"` or `"YYYY-MM-DD HH.MM.SS <side> <k>"`.
    static func isAutoBackupName(_ name: String, side: String) -> Bool {
        SwitchSaveBackup.isAutoBackupName(name, side: side)
    }

    static func backupTimestamp(_ date: Date) -> String {
        SwitchSaveBackup.backupTimestamp(date)
    }

    static func displayLabel(
        forBackupName name: String,
        metadata: SwitchBackupMetadata? = nil,
        includeSeconds: Bool = false
    ) -> String {
        let bytes = Array(name.utf8)
        if bytes.count >= 19,
           bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-"),
           bytes[10] == UInt8(ascii: " "), bytes[13] == UInt8(ascii: "."), bytes[16] == UInt8(ascii: ".") {
            let datePart = String(decoding: bytes[0..<10], as: UTF8.self)
            let hh = String(decoding: bytes[11..<13], as: UTF8.self)
            let mm = String(decoding: bytes[14..<16], as: UTF8.self)
            let ss = String(decoding: bytes[17..<19], as: UTF8.self)
            let parsed = SwitchSaveBackup.parseAutoBackupName(name)
            let hasNumericSuffix = (parsed?.suffix ?? 1) > 1
            let timeStr = (includeSeconds || hasNumericSuffix) ? "\(hh):\(mm):\(ss)" : "\(hh):\(mm)"
            var base = "\(datePart) \(timeStr)"
            if let suffix = parsed?.suffix, suffix > 1 {
                base += " #\(suffix)"
            }
            var tags: [String] = []
            if isAutoBackupName(name, side: "switch") {
                if let shortID = metadata?.shortDeviceID {
                    tags.append("Switch #\(shortID)")
                } else {
                    tags.append("Switch")
                }
            } else if isAutoBackupName(name, side: "cloud") {
                if let shortID = metadata?.shortDeviceID {
                    tags.append("iCloud · #\(shortID)")
                } else {
                    tags.append("iCloud")
                }
            } else if let shortID = metadata?.shortDeviceID {
                tags.append("#\(shortID)")
            }
            if let slot = metadata?.playerSlot, slot > 1 {
                tags.append("P\(slot)")
            }
            if !tags.isEmpty {
                return "\(base) (\(tags.joined(separator: " · ")))"
            }
            return base
        }
        return name
    }

    // MARK: - Low-level helpers

    private enum SizeRecordRead {
        case absentOrInvalid
        case loaded(canonical: String, mtime: Int64)
        case ioError
    }

    private static func sizeFilePath(save: URL, index: Int) -> String {
        index == 0 ? save.path + ".size" : save.path + "_device.size"
    }

    static func parseSizeRecord(_ data: Data) -> (Int64, Int64)? {
        guard !data.isEmpty, data.count < 128, !data.contains(0),
              let str = String(bytes: data, encoding: .utf8) else { return nil }
        let bytes = Array(str.utf8)
        var i = 0
        func isWS(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d || b == 0x0b || b == 0x0c }
        func skipWS() { while i < bytes.count && isWS(bytes[i]) { i += 1 } }
        func parseInt() -> Int64? {
            skipWS()
            let start = i
            if i < bytes.count && (bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-")) { i += 1 }
            let digits = i
            while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") { i += 1 }
            guard i > digits else { return nil }
            return Int64(String(decoding: bytes[start..<i], as: UTF8.self))
        }
        guard let s = parseInt(), s > 0, i < bytes.count, isWS(bytes[i]),
              let j = parseInt(), j >= 0 else { return nil }
        skipWS()
        guard i == bytes.count else { return nil }
        return (s, j)
    }

    private static func readSizeRecord(at path: String) -> SizeRecordRead {
        var st = stat()
        if lstat(path, &st) != 0 { return errno == ENOENT ? .absentOrInvalid : .ioError }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .absentOrInvalid }
        let fd = open(path, O_RDONLY)
        if fd < 0 { return errno == ENOENT ? .absentOrInvalid : .ioError }
        defer { close(fd) }
        var raw = [UInt8](repeating: 0, count: 128)
        var got = 0
        while got < raw.count {
            let k = raw.withUnsafeMutableBytes { buf -> ssize_t in
                guard let base = buf.baseAddress else { return -1 }
                return read(fd, base.advanced(by: got), buf.count - got)
            }
            if k < 0 { if errno == EINTR { continue }; return .ioError }
            if k == 0 { break }
            got += Int(k)
        }
        if got == raw.count { return .absentOrInvalid }
        guard let (s, j) = parseSizeRecord(Data(raw.prefix(got))) else { return .absentOrInvalid }
        return .loaded(canonical: "\(s) \(j)\n", mtime: Int64(st.st_mtimespec.tv_sec))
    }

    private static func isLowerHex(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= UInt8(ascii: "0") && ascii <= UInt8(ascii: "9"))
            || (ascii >= UInt8(ascii: "a") && ascii <= UInt8(ascii: "f"))
    }

    private static func putLE<T: FixedWidthInteger>(_ value: T, into bytes: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            for (i, b) in raw.enumerated() {
                bytes[offset + i] = b
            }
        }
    }

    private static func loadLE<T: FixedWidthInteger>(_ type: T.Type, from data: Data, at offset: Int) -> T {
        var value: T = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: value)
    }

    private static func writeFixedCString(_ string: String, into bytes: inout [UInt8], range: Range<Int>, nullTerminated: Bool) {
        let maxCount = nullTerminated ? max(0, range.count - 1) : range.count
        let utf8 = Array(string.utf8.prefix(maxCount))
        for (i, b) in utf8.enumerated() {
            bytes[range.lowerBound + i] = b
        }
    }

    private static func readCString(_ data: Data, range: Range<Int>) -> String {
        let slice = data.subdata(in: range).prefix { $0 != 0 }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func readExact(_ handle: FileHandle, count: Int) -> Data? {
        if count == 0 { return Data() }
        guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    private static func writeAll(fd: Int32, ptr: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = write(fd, ptr.advanced(by: offset), count - offset)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    private static func namesInByteOrder(_ dir: String) -> [String]? {
        guard let d = opendir(dir) else { return nil }
        defer { closedir(d) }
        var out: [[UInt8]] = []
        while let e = readdir(d) {
            let name = withUnsafeBytes(of: e.pointee.d_name) { raw in
                Array(raw.prefix(Int(e.pointee.d_namlen)))
            }
            if name == [46] || name == [46, 46] { continue }
            out.append(name)
        }
        return out.sorted { $0.lexicographicallyPrecedes($1) }.map { String(decoding: $0, as: UTF8.self) }
    }

    private static func hasEntries(_ dir: String) -> Bool {
        (namesInByteOrder(dir) ?? []).contains { $0 != ".DS_Store" }
    }

    private static func walk(_ abs: String, _ rel: String, _ visit: (String, String, stat) -> Bool) -> Bool {
        guard let list = namesInByteOrder(abs) else { return false }
        for name in list where name != ".DS_Store" {
            let a = abs + "/" + name
            let r = rel + "/" + name
            var st = stat()
            guard lstat(a, &st) == 0 else { return false }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                guard visit(a, r, st), walk(a, r, visit) else { return false }
            case S_IFREG:
                guard visit(a, r, st) else { return false }
            default:
                continue
            }
        }
        return true
    }
}
