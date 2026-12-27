import Darwin
import Foundation

/// Lightweight hidden metadata stored inside backup directories (PLAN-08: keeps directory naming unchanged while tagging device short ID, slot, and rescue status).
public struct SwitchBackupMetadata: Codable, Equatable, Sendable {
    public static let fileName = ".nx2apple-backup-meta.json"

    public var side: String
    public var deviceID: String?
    public var deviceName: String?
    public var playerSlot: Int?
    public var savedAt: Date?
    public var archiveHash: String?
    public var isRescueCopy: Bool

    public init(
        side: String,
        deviceID: String? = nil,
        deviceName: String? = nil,
        playerSlot: Int? = nil,
        savedAt: Date? = nil,
        archiveHash: String? = nil,
        isRescueCopy: Bool = false
    ) {
        self.side = side
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.playerSlot = playerSlot
        self.savedAt = savedAt
        self.archiveHash = archiveHash
        self.isRescueCopy = isRescueCopy
    }

    public var shortDeviceID: String? {
        guard let deviceID, !deviceID.isEmpty else { return nil }
        return String(deviceID.suffix(4)).uppercased()
    }
}

/// Bidirectional pre-overwrite backup configuration and test hooks for iCloud and Switch saves.
public struct SwitchSyncBackupHooks: Sendable {
    /// Target `<save>-backups` root. Falls back to scope-isolated `relayBackupsRoot(scope:)` only when `requireExplicitBackupsRoot == false`.
    public var backupsRoot: URL?
    /// When `true`, throws if `backupsRoot == nil` or cannot be created (CODE-13).
    public var requireExplicitBackupsRoot: Bool
    /// Device and player metadata written into the backup folder (PLAN-08).
    public var deviceID: String?
    public var deviceName: String?
    public var playerSlot: Int?
    /// Clock used for backup timestamps.
    public var now: @Sendable () -> Date
    /// Test fault-injection hook invoked before writing a backup ahead of an iCloud overwrite.
    public var beforeCloudBackupWrite: (@Sendable (URL) throws -> Void)?
    /// Test fault-injection hook invoked before writing a backup ahead of a Switch overwrite.
    public var beforeSwitchBackupWrite: (@Sendable (URL) throws -> Void)?

    public init(
        backupsRoot: URL? = nil,
        requireExplicitBackupsRoot: Bool = false,
        deviceID: String? = nil,
        deviceName: String? = nil,
        playerSlot: Int? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        beforeCloudBackupWrite: (@Sendable (URL) throws -> Void)? = nil,
        beforeSwitchBackupWrite: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.backupsRoot = backupsRoot
        self.requireExplicitBackupsRoot = requireExplicitBackupsRoot
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.playerSlot = playerSlot
        self.now = now
        self.beforeCloudBackupWrite = beforeCloudBackupWrite
        self.beforeSwitchBackupWrite = beforeSwitchBackupWrite
    }
}

/// `<save>-backups/` bidirectional backup and 10-copy pruning helper aligned with `save_sync.c` / `CloudSaveArchive` / `CloudSaveSyncCheck`.
/// - CODE-06: Stages unpack, verification, and metadata in a hidden same-volume temp dir and publishes atomically via `renamex_np(..., RENAME_EXCL)`.
///   Disk write failures for a verified archive always abort and never fall back to copying a raw `save.dmsync`.
///   Corrupt cloud originals go into a distinct `<stamp> <side>-rescue` directory excluded from one-click restore lists.
/// - CODE-13: Same-second backups sort numerically by `(timestamp, suffixInt)` so `2 < 10`.
public enum SwitchSaveBackup {
    public static let keepBackups = 10
    private static let saveFolders = ["save", "save_device"]

    /// Unpacks a `DMSYNC1` archive and atomically publishes it to `<backupsRoot>/<YYYY-MM-DD HH.MM.SS> <side>[ <n>]`.
    /// - `allowCorruptRescue`: When the source archive itself is corrupt, saves raw bytes under `<stamp> <side>-rescue` for manual recovery.
    @discardableResult
    public static func backupArchive(
        at archiveURL: URL,
        toBackupsRoot backupsRoot: URL,
        side: String,
        now: Date = Date(),
        prune: Bool = false,
        protectedNames: Set<String> = [],
        metadata: SwitchBackupMetadata? = nil,
        allowCorruptRescue: Bool = true,
        extractIntoStaging: ((URL, URL) throws -> DMSyncArchiveResult)? = nil,
        fileManager fm: FileManager = .default
    ) throws -> URL {
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        let staging = backupsRoot.appendingPathComponent(".backup-stage-\(UUID().uuidString)", isDirectory: true)
        var published = false
        defer {
            if !published {
                try? fm.removeItem(at: staging)
            }
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let targetSide: String
        var finalMeta = metadata ?? SwitchBackupMetadata(side: side, savedAt: now, isRescueCopy: false)
        finalMeta.side = side
        if finalMeta.savedAt == nil { finalMeta.savedAt = now }

        do {
            let extracted: DMSyncArchiveResult
            if let extractIntoStaging {
                extracted = try extractIntoStaging(archiveURL, staging)
            } else {
                extracted = try DMSyncArchive.extractVerifiedArchive(at: archiveURL, into: staging, fileManager: fm)
            }
            guard backupDirectoryHasSavePayload(staging, fileManager: fm) else {
                throw SwitchSyncError.ioFailed("Extracted backup contained no save payload.")
            }
            finalMeta.archiveHash = extracted.snapshot.hash
            finalMeta.isRescueCopy = false
            targetSide = side
        } catch DMSyncArchiveExtractError.corruptArchive(let reason) {
            guard allowCorruptRescue else {
                throw SwitchSyncError.corruptArchive(reason)
            }
            // Only write a rescue copy under `<stamp> <side>-rescue` when the source archive itself is confirmed corrupt.
            try fm.copyItem(at: archiveURL, to: staging.appendingPathComponent("save.dmsync", isDirectory: false))
            finalMeta.isRescueCopy = true
            targetSide = "\(side)-rescue"
        } catch DMSyncArchiveExtractError.ioFailed(let reason) {
            // CODE-06: Any unpack write failure for a verified healthy archive must throw and abort the overwrite instead of copying a raw archive.
            throw SwitchSyncError.ioFailed("Failed to extract verified save backup: \(reason)")
        }

        // Write hidden metadata so restore lists can identify the device and player slot without changing directory naming.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let metaData = try? encoder.encode(finalMeta) {
            try metaData.write(to: staging.appendingPathComponent(SwitchBackupMetadata.fileName, isDirectory: false), options: .atomic)
        }

        let backupDir = try publishDirectoryAtomically(
            staging: staging,
            into: backupsRoot,
            side: targetSide,
            now: now
        )
        published = true

        if prune && !finalMeta.isRescueCopy {
            var keep = protectedNames
            keep.insert(backupDir.lastPathComponent)
            pruneBackups(in: backupsRoot, side: side, keep: keepBackups, protectedNames: keep, fileManager: fm)
        }
        return backupDir
    }

    /// Atomically and exclusively publishes the prepared same-volume staging directory to `<root>/<stamp> <side>[ <n>]` (CODE-06).
    /// Uses `renamex_np(..., RENAME_EXCL)` and increments the numeric suffix on `EEXIST` so partial directories are never visible.
    public static func publishDirectoryAtomically(
        staging: URL,
        into root: URL,
        side: String,
        now: Date
    ) throws -> URL {
        let stamp = backupTimestamp(now)
        var suffix = 1
        while suffix <= 10_000 {
            let candidateName = suffix == 1 ? "\(stamp) \(side)" : "\(stamp) \(side) \(suffix)"
            let destination = root.appendingPathComponent(candidateName, isDirectory: true)
            let rc = renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL))
            if rc == 0 {
                return destination
            }
            let err = errno
            if err == EEXIST || err == ENOTEMPTY {
                suffix += 1
                continue
            }
            throw SwitchSyncError.ioFailed("Atomic backup publish failed (errno=\(err)).")
        }
        throw SwitchSyncError.ioFailed("Too many backup directory collisions in the same second.")
    }

    /// Reads hidden metadata inside a backup directory (returns nil when absent or from legacy backups).
    public static func loadMetadata(in backupDir: URL) -> SwitchBackupMetadata? {
        let url = backupDir.appendingPathComponent(SwitchBackupMetadata.fileName, isDirectory: false)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SwitchBackupMetadata.self, from: data)
    }

    /// Verifies that a backup directory contains at least one non-empty `save/` or `save_device/` payload (returns false for raw rescue copies).
    public static func backupDirectoryHasSavePayload(_ dir: URL, fileManager fm: FileManager = .default) -> Bool {
        for folder in saveFolders {
            let sub = dir.appendingPathComponent(folder, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if let entries = try? fm.contentsOfDirectory(atPath: sub.path),
               entries.contains(where: { !DMSyncArchive.isIgnoredSaveName($0) }) {
                return true
            }
        }
        return false
    }

    /// Prunes the oldest backups beyond `keep` (default 10) for the given `side` (`"cloud"` or `"switch"`) only,
    /// sorted numerically by `(timestamp, suffixInt)` (`2 < 10`) without touching other sides or protected directories (CODE-13).
    public static func pruneBackups(
        in backupsRoot: URL,
        side: String,
        keep: Int = keepBackups,
        protectedNames: Set<String> = [],
        fileManager fm: FileManager = .default
    ) {
        guard let rawNames = directoryEntryNames(backupsRoot.path) else { return }
        let allSide = rawNames
            .filter { isAutoBackupName($0, side: side) }
            .sorted(by: compareBackupNames)
        let protectedCount = allSide.filter { protectedNames.contains($0) }.count
        let candidates = allSide.filter { !protectedNames.contains($0) }
        let limit = max(0, keep - protectedCount)
        guard candidates.count > limit else { return }
        let removeCount = candidates.count - limit
        for name in candidates.prefix(removeCount) {
            try? fm.removeItem(at: backupsRoot.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// Parses auto-backup directory names: `"YYYY-MM-DD HH.MM.SS <side>"` (suffix=1) or `"YYYY-MM-DD HH.MM.SS <side> <k>"` (suffix=k).
    public static func parseAutoBackupName(_ name: String) -> (timestamp: String, side: String, suffix: Int)? {
        let pattern = Array("0000-00-00 00.00.00 ".utf8)
        let bytes = Array(name.utf8)
        guard bytes.count > pattern.count else { return nil }
        for (i, p) in pattern.enumerated() {
            if p == UInt8(ascii: "0") {
                guard bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") else { return nil }
            } else {
                guard bytes[i] == p else { return nil }
            }
        }
        let stamp = String(decoding: bytes.prefix(19), as: UTF8.self)
        let rest = String(decoding: bytes.dropFirst(pattern.count), as: UTF8.self)
        guard !rest.isEmpty else { return nil }
        if let lastSpace = rest.lastIndex(of: " ") {
            let tail = rest[rest.index(after: lastSpace)...]
            if !tail.isEmpty && tail.allSatisfy({ $0.isASCII && $0.isNumber }), let num = Int(tail), num >= 1 {
                let sidePart = String(rest[..<lastSpace])
                guard !sidePart.isEmpty else { return nil }
                return (stamp, sidePart, num)
            }
        }
        return (stamp, rest, 1)
    }

    /// Compares two backup directory names chronologically (CODE-13: numeric same-second suffix sorting so `2 < 10`).
    public static func compareBackupNames(_ a: String, _ b: String) -> Bool {
        switch (parseAutoBackupName(a), parseAutoBackupName(b)) {
        case let (pa?, pb?):
            if pa.timestamp != pb.timestamp {
                return pa.timestamp < pb.timestamp
            }
            if pa.side != pb.side {
                return pa.side < pb.side
            }
            if pa.suffix != pb.suffix {
                return pa.suffix < pb.suffix
            }
            return a.utf8.lexicographicallyPrecedes(b.utf8)
        default:
            return a.utf8.lexicographicallyPrecedes(b.utf8)
        }
    }

    /// Matches the `save_sync.c` auto-backup naming rule: `"YYYY-MM-DD HH.MM.SS <side>"` or `"YYYY-MM-DD HH.MM.SS <side> <k>"`.
    public static func isAutoBackupName(_ name: String, side: String) -> Bool {
        guard let parsed = parseAutoBackupName(name) else { return false }
        return parsed.side == side
    }

    public static func backupTimestamp(_ date: Date) -> String {
        var sec = time_t(date.timeIntervalSince1970)
        var tmVal = tm()
        localtime_r(&sec, &tmVal)
        var buf = [CChar](repeating: 0, count: 32)
        let n = strftime(&buf, buf.count, "%Y-%m-%d %H.%M.%S", &tmVal)
        guard n > 0 else { return "1970-01-01 00.00.00" }
        return String(decoding: buf.prefix(n).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func directoryEntryNames(_ dir: String) -> [String]? {
        guard let d = opendir(dir) else { return nil }
        defer { closedir(d) }
        var out: [String] = []
        while let e = readdir(d) {
            let bytes = withUnsafeBytes(of: e.pointee.d_name) { raw in
                Array(raw.prefix(Int(e.pointee.d_namlen)))
            }
            if bytes == [46] || bytes == [46, 46] { continue }
            out.append(String(decoding: bytes, as: UTF8.self))
        }
        return out
    }
}
