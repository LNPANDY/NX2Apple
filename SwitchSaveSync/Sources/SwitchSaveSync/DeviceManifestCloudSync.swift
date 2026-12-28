import Darwin
import Foundation

extension SwitchDeviceManifestSync {
    private enum CloudManifestError: Error { case downloading, corrupt, unreadable }

    static func manifestTemporaryURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(getpid()).\(UUID().uuidString).nosync",
            isDirectory: false
        )
    }

    /// Publishes a complete manifest through a private file on the same volume.
    @discardableResult
    public static func writeManifestFile(
        _ manifest: SwitchSyncedDeviceManifest,
        to destination: URL,
        fileManager fm: FileManager = .default
    ) throws -> String {
        let encoded = try encodeManifest(manifest)
        try writeManifestData(encoded.data, to: destination, fileManager: fm)
        return encoded.sha256
    }

    private static func writeManifestData(_ data: Data, to destination: URL, fileManager fm: FileManager) throws {
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = manifestTemporaryURL(for: destination)
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func waitForCloudFile(
        at file: URL,
        timeout: TimeInterval,
        fileManager fm: FileManager,
        downloadStatus: (URL) throws -> URLUbiquitousItemDownloadingStatus?
    ) throws {
        guard try CloudFileAccess.cloudFileState(at: file, fileManager: fm, downloadStatus: downloadStatus) == .downloading else { return }
        CloudFileAccess.requestDownload(at: file, fileManager: fm)
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: min(0.05, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
            if try CloudFileAccess.cloudFileState(at: file, fileManager: fm, downloadStatus: downloadStatus) == .available { return }
        }
        throw CloudManifestError.downloading
    }

    private static func readAvailableCloudData(
        at file: URL,
        fileManager fm: FileManager,
        downloadStatus: (URL) throws -> URLUbiquitousItemDownloadingStatus?
    ) throws -> Data? {
        switch try CloudFileAccess.cloudFileState(at: file, fileManager: fm, downloadStatus: downloadStatus) {
        case .absent: return nil
        case .downloading:
            CloudFileAccess.requestDownload(at: file, fileManager: fm)
            throw CloudManifestError.downloading
        case .available: break
        }
        let data = try Data(contentsOf: file)
        if data.isEmpty, try CloudFileAccess.cloudFileState(at: file, fileManager: fm, downloadStatus: downloadStatus) == .downloading {
            CloudFileAccess.requestDownload(at: file, fileManager: fm)
            throw CloudManifestError.downloading
        }
        return data
    }

    private static func coordinatedCloudRead(
        at file: URL,
        fileManager fm: FileManager,
        downloadStatus: (URL) throws -> URLUbiquitousItemDownloadingStatus?
    ) throws -> Data? {
        var result: Result<Data?, Error>?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: file, options: [], error: &coordinationError) { url in
            result = Result { try readAvailableCloudData(at: url, fileManager: fm, downloadStatus: downloadStatus) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CloudManifestError.unreadable }
        return try result.get()
    }

    /// Filters watcher echoes using the same download checks as a sync. Legacy files remain eligible for migration.
    public static func cloudManifestMayHaveChanged(in folder: URL, lastObserved: SwitchDeviceCloudManifestObservation?) -> Bool {
        let fm = FileManager.default
        let observedFiles = [
            (SwitchSyncedDeviceManifest.cloudFileURL(in: folder), lastObserved?.currentSHA256),
            (SwitchSyncedDeviceManifest.legacyCloudFileURL(in: folder), lastObserved?.legacySHA256)
        ]
        do {
            return try observedFiles.contains { file, expectedSHA in
                switch try CloudFileAccess.cloudFileState(at: file, fileManager: fm, downloadStatus: CloudFileAccess.ubiquitousDownloadStatus) {
                case .absent: return expectedSHA != nil
                case .downloading: return true
                case .available:
                    let data = try coordinatedCloudRead(at: file, fileManager: fm, downloadStatus: CloudFileAccess.ubiquitousDownloadStatus)
                    return data.map(sha256Hex) != expectedSHA
                }
            }
        } catch {
            return true
        }
    }

    private static func decodeCloudManifest(_ data: Data) throws -> SwitchSyncedDeviceManifest {
        guard let manifest = try? decodeManifest(data) else { throw CloudManifestError.corrupt }
        return manifest
    }

    /// Coordinates the latest cloud read and any replacement as one operation. The legacy manifest is a read-only merge source.
    public static func syncWithCloudFolder(
        _ cloudFolder: URL,
        registry: SwitchDeviceRegistry,
        downloadTimeout: TimeInterval = 1.5,
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) -> SwitchDeviceCloudSyncResult {
        syncWithCloudFolder(cloudFolder, registry: registry, downloadTimeout: downloadTimeout, now: now,
                            fileManager: fm, downloadStatus: CloudFileAccess.ubiquitousDownloadStatus)
    }

    static func syncWithCloudFolder(
        _ cloudFolder: URL,
        registry: SwitchDeviceRegistry,
        downloadTimeout: TimeInterval,
        now: Date = Date(),
        fileManager fm: FileManager,
        downloadStatus: (URL) throws -> URLUbiquitousItemDownloadingStatus?
    ) -> SwitchDeviceCloudSyncResult {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cloudFolder.path, isDirectory: &isDir), isDir.boolValue,
              access(cloudFolder.path, R_OK | X_OK) == 0 else {
            return .unreadable(reason: "Cloud folder is unavailable.")
        }

        let current = SwitchSyncedDeviceManifest.cloudFileURL(in: cloudFolder)
        let legacy = SwitchSyncedDeviceManifest.legacyCloudFileURL(in: cloudFolder)
        do {
            try waitForCloudFile(at: current, timeout: downloadTimeout, fileManager: fm, downloadStatus: downloadStatus)
            try waitForCloudFile(at: legacy, timeout: downloadTimeout, fileManager: fm, downloadStatus: downloadStatus)
            let legacyData = try coordinatedCloudRead(at: legacy, fileManager: fm, downloadStatus: downloadStatus)
            let legacyManifest = try legacyData.map(decodeCloudManifest)
            let legacySHA = legacyData.map(sha256Hex)

            // The common case is a watcher echo or an unchanged foreground refresh.
            // Preview without applying anything. Any mutation re-reads both sides under the write lock.
            let snapshot = try coordinatedCloudRead(at: current, fileManager: fm, downloadStatus: downloadStatus)
            let remote = try snapshot.map(decodeCloudManifest)
            let preview = try registry.applyCloudManifests(current: remote, legacy: legacyManifest, now: now, preview: true)
            if !preview.localChanged, preview.mergedManifest == (remote ?? SwitchSyncedDeviceManifest()) {
                var unchanged = preview
                unchanged.remoteNeedsWrite = false
                let observed = SwitchDeviceCloudManifestObservation(currentSHA256: snapshot.map(sha256Hex), legacySHA256: legacySHA)
                return .synced(outcome: unchanged, writtenCloudSHA256: nil, observed: observed)
            }

            var result: Result<SwitchDeviceCloudSyncResult, Error>?
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: current, options: .forReplacing,
                                                             error: &coordinationError) { url in
                result = Result {
                    let data = try readAvailableCloudData(at: url, fileManager: fm, downloadStatus: downloadStatus)
                    let manifest = try data.map(decodeCloudManifest)
                    var outcome = try registry.applyCloudManifests(current: manifest, legacy: legacyManifest, now: now)
                    let observed = SwitchDeviceCloudManifestObservation(currentSHA256: data.map(sha256Hex), legacySHA256: legacySHA)
                    guard outcome.remoteNeedsWrite || legacyManifest != nil else {
                        return .synced(outcome: outcome, writtenCloudSHA256: nil, observed: observed)
                    }

                    let encoded = try encodeManifest(outcome.mergedManifest)
                    let canonicalCurrent = try manifest.map { try encodeManifest($0).sha256 }
                    outcome.remoteNeedsWrite = encoded.sha256 != canonicalCurrent
                    guard outcome.remoteNeedsWrite else {
                        return .synced(outcome: outcome, writtenCloudSHA256: nil, observed: observed)
                    }
                    try writeManifestData(encoded.data, to: url, fileManager: fm)
                    let published = SwitchDeviceCloudManifestObservation(currentSHA256: encoded.sha256, legacySHA256: legacySHA)
                    return .synced(outcome: outcome, writtenCloudSHA256: encoded.sha256, observed: published)
                }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw CloudManifestError.unreadable }
            return try result.get()
        } catch CloudManifestError.downloading {
            return .deferredPlaceholder(reason: "The cloud Switch device manifest is still downloading.")
        } catch CloudManifestError.corrupt {
            return .corruptRemote(reason: "Cloud Switch device manifest JSON is corrupted or unsupported.")
        } catch {
            return .unreadable(reason: "Could not read or write the cloud Switch device manifest.")
        }
    }
}
