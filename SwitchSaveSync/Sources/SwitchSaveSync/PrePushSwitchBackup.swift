import Foundation

/// Backup of the existing Switch save before overwriting: reuses a verified local copy with matching hash when available.
/// Routine pushes may skip wireless pull-back on a cache miss; force and conflict overwrites always fall back to pulling.
public enum PrePushSwitchBackup {
    public enum Source: String {
        case reusedLocal = "reused_local"
        case pulledFromSwitch = "pulled_from_switch"
        case skippedRoutinePull = "skipped_routine_pull"
    }

    public enum MissPolicy {
        /// Pull the old save wirelessly on a local miss and abort the overwrite if the pull fails.
        case pullFromSwitch
        /// Skip the purpose=backup pull on a local miss and proceed directly to pushing.
        case skipWirelessPull
    }

    public struct Outcome {
        public var backupDirectory: URL
        public var source: Source
        public var acquireMs: Int
        public var unpackMs: Int
    }

    private static let reusableBackupSides = ["switch", "start", "local", "cloud"]

    public static func acquire(
        expectedSwitchHash: String,
        includeDevice: Bool,
        titleID: String,
        backupsRoot: URL,
        cloudFile: URL?,
        relayArchive: URL?,
        pullBackup: (URL) throws -> String,
        backupMeta: SwitchBackupMetadata,
        now: Date,
        beforeWrite: (@Sendable (URL) throws -> Void)?,
        missPolicy: MissPolicy = .pullFromSwitch,
        fileManager fm: FileManager
    ) throws -> Outcome? {
        let tAcquire = Date()
        if let reused = try reuseLocalCopyIfVerified(
            expectedSwitchHash: expectedSwitchHash,
            includeDevice: includeDevice,
            titleID: titleID,
            backupsRoot: backupsRoot,
            cloudFile: cloudFile,
            relayArchive: relayArchive,
            backupMeta: backupMeta,
            now: now,
            beforeWrite: beforeWrite,
            fileManager: fm
        ) {
            let acquireMs = Int((Date().timeIntervalSince(tAcquire) * 1000).rounded())
            return Outcome(
                backupDirectory: reused.directory,
                source: .reusedLocal,
                acquireMs: acquireMs,
                unpackMs: reused.unpackMs
            )
        }

        if missPolicy == .skipWirelessPull {
            return nil
        }

        let prePushArchiveURL = backupsRoot.appendingPathComponent("prepush-switch-\(UUID().uuidString).dmsync", isDirectory: false)
        defer { try? fm.removeItem(at: prePushArchiveURL) }
        let pulledHash = try pullBackup(prePushArchiveURL)
        let acquireMs = Int((Date().timeIntervalSince(tAcquire) * 1000).rounded())
        if pulledHash != expectedSwitchHash {
            throw SwitchSyncError.hashMismatch(
                currentHash: pulledHash,
                message: "Switch save changed before pre-push backup."
            )
        }
        try beforeWrite?(prePushArchiveURL)
        let tUnpack = Date()
        let created = try SwitchSaveBackup.backupArchive(
            at: prePushArchiveURL,
            toBackupsRoot: backupsRoot,
            side: "switch",
            now: now,
            prune: false,
            metadata: backupMeta,
            allowCorruptRescue: false,
            fileManager: fm
        )
        let unpackMs = Int((Date().timeIntervalSince(tUnpack) * 1000).rounded())
        try verifyBackupDirectory(created, expectedHash: expectedSwitchHash, includeDevice: includeDevice)
        return Outcome(
            backupDirectory: created,
            source: .pulledFromSwitch,
            acquireMs: acquireMs,
            unpackMs: unpackMs
        )
    }

    /// Registers the archive just pushed to the Switch as a reusable local copy. Failures do not affect the completed push.
    @discardableResult
    public static func rememberPushedArchive(
        at archiveURL: URL,
        relayArchive: URL,
        expectedHash: String,
        titleID: String,
        includeDevice: Bool,
        fileManager fm: FileManager = .default
    ) -> Bool {
        guard !expectedHash.isEmpty,
              let verified = DMSyncArchive.readArchive(at: archiveURL, into: nil, fileManager: fm) else {
            return false
        }
        let snapshotHash = verified.snapshot.hash ?? ""
        let canonical = verified.canonicalNativeHash ?? snapshotHash
        guard snapshotHash == expectedHash || canonical == expectedHash else {
            return false
        }
        guard DMSyncArchive.publishVerifiedArchive(
            from: archiveURL,
            to: relayArchive,
            expectedTitleID: titleID,
            fileManager: fm
        ) != nil else {
            return false
        }
        guard let published = DMSyncArchive.readArchive(at: relayArchive, into: nil, fileManager: fm) else {
            return false
        }
        let publishedSnapshot = published.snapshot.hash ?? ""
        let publishedCanonical = published.canonicalNativeHash ?? publishedSnapshot
        return publishedSnapshot == expectedHash || publishedCanonical == expectedHash
    }

    public static func recomputedHash(ofSaveRoot saveRoot: URL, includeDevice: Bool) -> String? {
        DMSyncArchive.scanLocal(save: saveRoot, includeDevice: includeDevice)?.snapshot.hash
    }

    public static func recomputedHash(
        ofBackupDirectory dir: URL,
        includeDevice: Bool,
        fileManager fm: FileManager = .default
    ) -> String? {
        let nested = dir.appendingPathComponent("save", isDirectory: true)
        if fm.fileExists(atPath: nested.path) {
            return recomputedHash(ofSaveRoot: nested, includeDevice: includeDevice)
        }
        return recomputedHash(ofSaveRoot: dir, includeDevice: includeDevice)
    }

    public static func recomputedHash(ofArchive url: URL, includeDevice: Bool, fileManager fm: FileManager) -> String? {
        guard let verified = DMSyncArchive.readArchive(at: url, into: nil, fileManager: fm),
              let archiveHash = verified.snapshot.hash, !archiveHash.isEmpty else {
            return nil
        }
        let staging = fm.temporaryDirectory.appendingPathComponent("nx-rehash-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let extracted = try DMSyncArchive.extractVerifiedArchive(at: url, into: staging, fileManager: fm)
            guard let rescanned = recomputedHash(ofBackupDirectory: staging, includeDevice: includeDevice, fileManager: fm),
                  rescanned == archiveHash,
                  extracted.snapshot.hash == archiveHash else {
                return nil
            }
            return rescanned
        } catch {
            return nil
        }
    }

    private static func reuseLocalCopyIfVerified(
        expectedSwitchHash: String,
        includeDevice: Bool,
        titleID: String,
        backupsRoot: URL,
        cloudFile: URL?,
        relayArchive: URL?,
        backupMeta: SwitchBackupMetadata,
        now: Date,
        beforeWrite: (@Sendable (URL) throws -> Void)?,
        fileManager fm: FileManager
    ) throws -> (directory: URL, unpackMs: Int)? {
        guard !expectedSwitchHash.isEmpty else { return nil }

        if let existing = matchingVerifiedBackup(
            expectedSwitchHash: expectedSwitchHash,
            includeDevice: includeDevice,
            backupsRoot: backupsRoot,
            fileManager: fm
        ) {
            try beforeWrite?(existing)
            try verifyBackupDirectory(existing, expectedHash: expectedSwitchHash, includeDevice: includeDevice)
            if SwitchSaveBackup.isAutoBackupName(existing.lastPathComponent, side: "switch") {
                return (existing, 0)
            }
            let nested = existing.appendingPathComponent("save", isDirectory: true)
            let sourceRoot = fm.fileExists(atPath: nested.path) ? nested : existing
            try beforeWrite?(sourceRoot)
            let tUnpack = Date()
            let packed = backupsRoot.appendingPathComponent("prepush-reuse-\(UUID().uuidString).dmsync", isDirectory: false)
            defer { try? fm.removeItem(at: packed) }
            guard DMSyncArchive.packSave(
                save: sourceRoot,
                titleID: titleID,
                device: "Mac",
                to: packed,
                includeDevice: includeDevice,
                fileManager: fm
            ) != nil else {
                throw SwitchSyncError.ioFailed("Failed to pack a verified local Switch backup copy.")
            }
            let created = try SwitchSaveBackup.backupArchive(
                at: packed,
                toBackupsRoot: backupsRoot,
                side: "switch",
                now: now,
                prune: false,
                metadata: backupMeta,
                allowCorruptRescue: false,
                fileManager: fm
            )
            try verifyBackupDirectory(created, expectedHash: expectedSwitchHash, includeDevice: includeDevice)
            let unpackMs = Int((Date().timeIntervalSince(tUnpack) * 1000).rounded())
            return (created, unpackMs)
        }

        guard let source = matchingExternalCopy(
            expectedSwitchHash: expectedSwitchHash,
            includeDevice: includeDevice,
            backupsRoot: backupsRoot,
            cloudFile: cloudFile,
            relayArchive: relayArchive,
            fileManager: fm
        ) else {
            return nil
        }

        try beforeWrite?(source.url)
        let tUnpack = Date()
        let created: URL
        switch source.kind {
        case .archive:
            created = try SwitchSaveBackup.backupArchive(
                at: source.url,
                toBackupsRoot: backupsRoot,
                side: "switch",
                now: now,
                prune: false,
                metadata: backupMeta,
                allowCorruptRescue: false,
                fileManager: fm
            )
        case .saveRoot:
            let packed = backupsRoot.appendingPathComponent("prepush-reuse-\(UUID().uuidString).dmsync", isDirectory: false)
            defer { try? fm.removeItem(at: packed) }
            guard DMSyncArchive.packSave(
                save: source.url,
                titleID: titleID,
                device: "Mac",
                to: packed,
                includeDevice: includeDevice,
                fileManager: fm
            ) != nil else {
                throw SwitchSyncError.ioFailed("Failed to pack a verified local Switch backup copy.")
            }
            created = try SwitchSaveBackup.backupArchive(
                at: packed,
                toBackupsRoot: backupsRoot,
                side: "switch",
                now: now,
                prune: false,
                metadata: backupMeta,
                allowCorruptRescue: false,
                fileManager: fm
            )
        }
        try verifyBackupDirectory(created, expectedHash: expectedSwitchHash, includeDevice: includeDevice)
        let unpackMs = Int((Date().timeIntervalSince(tUnpack) * 1000).rounded())
        return (created, unpackMs)
    }

    private static func matchingVerifiedBackup(
        expectedSwitchHash: String,
        includeDevice: Bool,
        backupsRoot: URL,
        fileManager fm: FileManager
    ) -> URL? {
        guard let names = try? fm.contentsOfDirectory(atPath: backupsRoot.path) else { return nil }
        let candidates = names
            .filter { name in
                reusableBackupSides.contains { SwitchSaveBackup.isAutoBackupName(name, side: $0) }
            }
            .sorted(by: SwitchSaveBackup.compareBackupNames)
            .reversed()
        for name in candidates {
            let dir = backupsRoot.appendingPathComponent(name, isDirectory: true)
            guard SwitchSaveBackup.backupDirectoryHasSavePayload(dir, fileManager: fm) else { continue }
            if let meta = SwitchSaveBackup.loadMetadata(in: dir) {
                if meta.isRescueCopy { continue }
                if let recorded = meta.archiveHash, !recorded.isEmpty, recorded != expectedSwitchHash {
                    continue
                }
            }
            guard let hash = recomputedHash(ofBackupDirectory: dir, includeDevice: includeDevice),
                  hash == expectedSwitchHash else {
                continue
            }
            if let recorded = SwitchSaveBackup.loadMetadata(in: dir)?.archiveHash,
               !recorded.isEmpty,
               recorded != hash {
                continue
            }
            return dir
        }
        return nil
    }

    private enum ExternalKind { case archive, saveRoot }

    private static func matchingExternalCopy(
        expectedSwitchHash: String,
        includeDevice: Bool,
        backupsRoot: URL,
        cloudFile: URL?,
        relayArchive: URL?,
        fileManager fm: FileManager
    ) -> (url: URL, kind: ExternalKind)? {
        var archives: [URL] = []
        if let cloudFile { archives.append(cloudFile) }
        if let relayArchive { archives.append(relayArchive) }
        for url in archives where fm.fileExists(atPath: url.path) {
            if recomputedHash(ofArchive: url, includeDevice: includeDevice, fileManager: fm) == expectedSwitchHash {
                return (url, .archive)
            }
        }

        let backupsPath = backupsRoot.standardizedFileURL.path
        if backupsPath.hasSuffix("-backups") {
            let localSave = URL(fileURLWithPath: String(backupsPath.dropLast("-backups".count)), isDirectory: true)
            if fm.fileExists(atPath: localSave.path),
               recomputedHash(ofSaveRoot: localSave, includeDevice: includeDevice) == expectedSwitchHash {
                return (localSave, .saveRoot)
            }
        }
        return nil
    }

    private static func verifyBackupDirectory(_ dir: URL, expectedHash: String, includeDevice: Bool) throws {
        guard SwitchSaveBackup.backupDirectoryHasSavePayload(dir) else {
            throw SwitchSyncError.ioFailed("Pre-push Switch backup is missing save payload.")
        }
        guard let hash = recomputedHash(ofBackupDirectory: dir, includeDevice: includeDevice),
              hash == expectedHash else {
            throw SwitchSyncError.ioFailed("Pre-push Switch backup hash did not match the queried Switch save.")
        }
        if let recorded = SwitchSaveBackup.loadMetadata(in: dir)?.archiveHash,
           !recorded.isEmpty,
           recorded != hash {
            throw SwitchSyncError.ioFailed("Pre-push Switch backup metadata hash did not match the save payload.")
        }
    }
}
