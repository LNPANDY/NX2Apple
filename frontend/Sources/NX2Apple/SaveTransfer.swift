import AppKit
import Darwin
import SwiftUI
import NXCore
import NXModel
import NXLauncher
import SwitchSaveSync

/// A game's save on this Mac and in its app on a paired iPhone or iPad (#66), copied either way over the route the install
/// takes (devicectl and the app's data container). The save that is replaced is backed up on the Mac
/// first, so a copy in the wrong direction loses nothing.
///
/// CODE-10: Integrates Mac local replacement with the shared `<save>.lock`, `.pull` journal check, same-volume staging, atomic backup, and step-wise rollback.
/// Clears the cloud baseline and prunes backups only after commit succeeds; partial `devicectl` failures report completed scope and backup path.
struct SaveTransfer {
    static let folders = ["save", "save_device"]

    let titleID: String
    let macSave: URL      // the Mac app's DM_SAVE (or <DM_SAVE>_user<N> for non-default DmSaveEngine player)
    var legacySave: URL?  // the ~/Library save the Mac app copies into macSave on its next start, while macSave is empty
    let device: String    // the device's UDID
    let bundle: String    // the installed app's bundle ID: its data container
    let devicectl: DeviceControl
    var userSlot: Int = 1 // 1-based user slot (1 -> save + save_device, 2...8 -> save_user<slot>)
    var scratch = FileManager.default.temporaryDirectory
    var now: () -> Date = Date.init

    /// Committed folders transferred for `userSlot`: user 1 syncs account + device saves; users 2...8 sync `save_user<N>` only.
    var activeFolders: [String] {
        (2...AccountUsersRegistry.maxUsers).contains(userSlot) ? ["save_user\(userSlot)"] : Self.folders
    }

    enum Failure: Error, Equatable {
        case noMacSave, noDeviceSave
        case gameRunning
        case pendingPullJournal
        case saveLocked
        case authorizationStale
        case device(String)   // devicectl's last line
        case timeout          // a command ran out of time (DeviceControl.timedOut)
        case partialDeviceWrite(copied: [String], failedFolder: String, backup: URL?, detail: String)
    }

    /// R2-01: Structured per-file manifest item for Apple devices used to detect edits to older files before and after confirmation.
    struct FileManifestEntry: Equatable, Hashable, Sendable {
        var path: String
        var size: UInt64?
        var modified: Date?
    }

    /// What the device holds: the save folders with files in them, the newest file's date,
    /// plus R2-01 resolved container base and per-file manifest.
    struct Contents: Equatable {
        var folders: [String] = []
        var newest: Date?
        var resolvedBase: String = ""
        var manifest: [FileManifestEntry] = []

        static func == (lhs: Contents, rhs: Contents) -> Bool {
            lhs.folders == rhs.folders && lhs.newest == rhs.newest
        }
    }

    static func legacyMacSave(titleID: String,
                              support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) -> URL {
        support.appendingPathComponent("nxnative").appendingPathComponent(titleID).appendingPathComponent("save")
    }

    static func macSave(titleID: String, appPath: String,
                        support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                        engine: (any SaveEngine)? = nil) -> (save: URL, legacy: URL?) {
        let engine = engine ?? SaveEngines.forApp(appPath, titleID: titleID)
        let legacy = engine.defaultSave(titleID: titleID, support: support)
        guard !appPath.isEmpty, engine.savesInLibraryFolder else { return (legacy, nil) }
        let folder = URL(fileURLWithPath: appPath).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(GameLog.marker).path) else { return (legacy, nil) }
        return (folder.appendingPathComponent("save").appendingPathComponent(titleID), legacy)
    }

    static func macSave(titleID: String, appPath: String,
                        global: SaveGlobalSettings, game: SaveGameOverride,
                        support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                        engine: (any SaveEngine)? = nil) -> (save: URL, legacy: URL?) {
        let resolvedEngine = engine ?? SaveEngines.forApp(appPath, titleID: titleID)
        let effective = SaveLocations.effectiveSave(
            titleID: titleID,
            appPath: appPath,
            global: global,
            game: game,
            support: support,
            engine: resolvedEngine
        )
        let legacy = effective.source == .libraryFolder ? resolvedEngine.defaultSave(titleID: titleID, support: support) : nil
        return (effective.path, legacy)
    }

    static func macPath(_ folder: String, save: URL) -> URL {
        folder == "save_device" ? URL(fileURLWithPath: save.path + "_device") : save
    }

    func macSource(_ folder: String) -> URL? {
        let current = Self.macPath(folder, save: macSave)
        if Self.hasSaveFiles(in: current) { return current }
        if let legacySave, userSlot == 1, !Self.hasSaveFiles(in: Self.macPath("save", save: macSave)), !Self.hasSaveFiles(in: Self.macPath("save_device", save: macSave)) {
            let old = Self.macPath(folder, save: legacySave)
            if Self.hasSaveFiles(in: old) { return old }
        }
        return nil
    }

    /// R2-01: Resolves the effective local source save root (matching `macSource`/`readMac` so empty `macSave` never mismatches `legacySave`).
    func effectiveMacSourceRoot() -> URL {
        if let legacySave, userSlot == 1,
           !Self.hasSaveFiles(in: Self.macPath("save", save: macSave)),
           !Self.hasSaveFiles(in: Self.macPath("save_device", save: macSave)),
           (Self.hasSaveFiles(in: Self.macPath("save", save: legacySave))
            || Self.hasSaveFiles(in: Self.macPath("save_device", save: legacySave))) {
            return legacySave
        }
        return macSave
    }

    var deviceFolder: String { "Documents/games/\(titleID)" }
    var backups: URL { macSave.deletingLastPathComponent().appendingPathComponent(macSave.lastPathComponent + "-backups") }

    // ---- reading ----

    enum MacLocation: Equatable {
        case library(URL)
        case standard(URL)
        case pending(URL)
    }

    func macLocation() -> MacLocation {
        guard legacySave != nil else { return .standard(macSave) }
        for f in activeFolders {
            if let source = macSource(f), Self.macPath(f, save: macSave) != source { return .pending(Self.macPath("save", save: legacySave!)) }
        }
        return .library(macSave)
    }

    func readMac() -> Contents {
        activeFolders.reduce(into: Contents()) { c, f in
            guard let source = macSource(f), Self.hasSaveFiles(in: source) else { return }
            c.folders.append(f)
            if let date = Self.newest(in: source) {
                c.newest = max(c.newest ?? date, date)
            }
        }
    }

    func readDevice() throws -> Contents { try resolveDevice().contents }

    private enum ListFailure: Error {
        case commandFailed(rawOutput: String, jsonOutput: Data?, failure: Failure)
    }

    func resolveDevice() throws -> (base: String, contents: Contents) {
        let documents = try list("Documents", recurse: false)
        guard let docNames = Self.namesChecked(documents) else {
            throw Failure.device("Invalid devicectl listing for Documents")
        }
        let hasGames = docNames.contains("games")
        let games: Contents
        var gameRootFiles: Set<String> = []
        if hasGames {
            do {
                let rawGameDir = try listPreservingRawError(deviceFolder, recurse: false)
                guard let parsedNames = Self.namesChecked(rawGameDir) else {
                    throw Failure.device("Invalid devicectl listing for \(deviceFolder)")
                }
                gameRootFiles = parsedNames
                games = try readDevice(at: deviceFolder, knownParentEntries: gameRootFiles)
            } catch ListFailure.commandFailed(let rawOutput, let jsonOutput, let failure) {
                guard Self.isMissingSubdirectoryError(rawOutput, requestedPath: deviceFolder, jsonOutput: jsonOutput) else {
                    throw failure
                }
                gameRootFiles = []
                games = Contents(resolvedBase: deviceFolder)
            }
        } else {
            games = Contents(resolvedBase: deviceFolder)
        }
        // B08: Skip redundant probes when Documents already lists games and lacks the flat folder for the current slot.
        let hasFlatSaveEntries = activeFolders.contains { docNames.contains($0.lowercased()) }
        let plain = (hasGames && !hasFlatSaveEntries)
            ? Contents(resolvedBase: "Documents")
            : try readDevice(at: "Documents", knownParentEntries: docNames)
        switch (games.folders.isEmpty, plain.folders.isEmpty) {
        case (false, true): return (deviceFolder, games)
        case (true, false): return ("Documents", plain)
        default:
            let perGame = !gameRootFiles.isDisjoint(with: ["romfs.img", "romfs"])
            return perGame ? (deviceFolder, games) : ("Documents", plain)
        }
    }

    private func readDevice(at base: String, knownParentEntries: Set<String>) throws -> Contents {
        var c = Contents(resolvedBase: base)
        for f in activeFolders {
            let subPath = base + "/" + f
            // B08: Skip directly when the parent listing confirms this subdirectory is absent, avoiding redundant ListFiles timeouts.
            guard knownParentEntries.contains(f.lowercased()) else { continue }
            let data: Data
            do { data = try listPreservingRawError(subPath, recurse: true) }
            catch ListFailure.commandFailed(_, _, let failure) { throw failure }
            guard let entries = Self.parseListingDetailed(data, folderPrefix: f) else {
                throw Failure.device("Invalid devicectl file listing for \(subPath)")
            }
            guard entries.files > 0 else { continue }
            c.folders.append(f)
            c.manifest.append(contentsOf: entries.manifest)
            if let date = entries.newest { c.newest = max(c.newest ?? date, date) }
        }
        c.manifest.sort { ($0.path, $0.size ?? 0, $0.modified?.timeIntervalSince1970 ?? 0) < ($1.path, $1.size ?? 0, $1.modified?.timeIntervalSince1970 ?? 0) }
        return c
    }

    private func list(_ subdirectory: String, recurse: Bool) throws -> Data {
        do {
            return try listPreservingRawError(subdirectory, recurse: recurse)
        } catch ListFailure.commandFailed(_, _, let failure) {
            throw failure
        }
    }

    /// R4-01: Keeps full `devicectl` output and `--json-output` errors for precise classification before throwing `Failure`.
    private func listPreservingRawError(_ subdirectory: String, recurse: Bool) throws -> Data {
        let json = scratch.appendingPathComponent("nxnative-files-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: json) }
        let r = devicectl.run(Self.listCommand(device: device, bundle: bundle, subdirectory: subdirectory, recurse: recurse, json: json.path))
        let jsonData = try? Data(contentsOf: json)
        guard r.ok, let data = jsonData else {
            throw ListFailure.commandFailed(rawOutput: r.output, jsonOutput: jsonData, failure: Self.failure(r.output))
        }
        return data
    }

    static func namesChecked(_ data: Data) -> Set<String>? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let files = result["files"] as? [[String: Any]] else { return nil }
        return Set(files.compactMap { ($0["name"] as? String).map { ($0 as NSString).lastPathComponent.lowercased() } })
    }

    static func names(_ data: Data) -> Set<String> {
        namesChecked(data) ?? []
    }

    static func failure(_ output: String) -> Failure {
        output.contains(DeviceControl.timedOut) || output.lowercased().contains("timed out") ? .timeout : .device(lastLine(output))
    }

    // ---- copying (CODE-10: shared save.lock, journal guard, staging, atomic backup, reverse rollback) ----

    /// The device's save replaces the Mac's.
    /// CODE-10: acquires `<save>.lock`, verifies game not running and no `.pull` journal, validates expected snapshot,
    /// downloads into hidden staging, atomically backs up existing Mac save, swaps with full reverse rollback on any failure,
    /// and clears the cloud base only after replacement succeeds.
    func deviceToMac(
        isRunning: () -> Bool = { false },
        expectedMacSourcePath: String? = nil,
        expectedMacHash: String?? = nil,
        expectedDeviceBase: String? = nil,
        expectedDeviceManifest: [FileManifestEntry]? = nil,
        expectedDeviceNewest: Date?? = nil,
        expectedDeviceFolders: [String]? = nil,
        expectedDeviceContentDigest: String?? = nil,
        faultHook: ((String) throws -> Void)? = nil
    ) throws -> URL? {
        guard !isRunning() else { throw Failure.gameRunning }
        let fm = FileManager.default
        guard !CloudSaveCheck.hasPendingPullJournal(save: macSave, fm: fm) else {
            throw Failure.pendingPullJournal
        }
        guard let lock = SaveStoreLockHandle.acquire(save: macSave) else {
            throw Failure.saveLocked
        }
        defer { lock.release() }

        let includeDevice = (userSlot == 1)
        let activeMacRoot = effectiveMacSourceRoot()
        if let expectedMacSourcePath,
           activeMacRoot.standardizedFileURL.path != URL(fileURLWithPath: expectedMacSourcePath).standardizedFileURL.path {
            throw Failure.authorizationStale
        }
        if let expectedMac = expectedMacHash {
            let currentMacHash = CloudSaveCheck.localSave(save: activeMacRoot, includeDevice: includeDevice)?.hash
            guard currentMacHash == expectedMac else { throw Failure.authorizationStale }
        }

        let (folder, there) = try resolveDevice()
        guard !there.folders.isEmpty else { throw Failure.noDeviceSave }
        if let expectedDeviceBase, !expectedDeviceBase.isEmpty, folder != expectedDeviceBase {
            throw Failure.authorizationStale
        }
        if let expectedFolders = expectedDeviceFolders, Set(expectedFolders) != Set(there.folders) {
            throw Failure.authorizationStale
        }
        if let expectedDeviceManifest, expectedDeviceManifest != there.manifest {
            throw Failure.authorizationStale
        }
        if let expectedNewest = expectedDeviceNewest, expectedNewest != there.newest {
            throw Failure.authorizationStale
        }

        let incoming = macSave.deletingLastPathComponent().appendingPathComponent(".save-incoming-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: incoming) }
        var stagedPairs: [(logical: String, staged: String)] = []
        for f in there.folders {
            let stagedName = (f == "save_device") ? "save_device" : "save"
            try copyFrom(folder + "/" + f, to: incoming.appendingPathComponent(stagedName, isDirectory: true))
            stagedPairs.append((logical: f, staged: stagedName))
        }
        // R3-03: Strictly verify read-back files by path and size, plus SHA-256 when provided, to catch same-size/same-mtime edits.
        guard let stagedInfo = Self.inspectStagedDeviceDirectory(in: incoming, folderPairs: stagedPairs) else {
            throw Failure.authorizationStale
        }
        if !there.manifest.isEmpty {
            guard Self.verifyStagedMatchesManifest(stagedSizes: stagedInfo.fileSizes, expectedManifest: there.manifest) else {
                throw Failure.authorizationStale
            }
        }
        if let expectedDigest = expectedDeviceContentDigest {
            guard stagedInfo.sha256 == expectedDigest else {
                throw Failure.authorizationStale
            }
        }

        guard !isRunning() else { throw Failure.gameRunning }
        if let expectedMac = expectedMacHash {
            let recheckMacHash = CloudSaveCheck.localSave(save: effectiveMacSourceRoot(), includeDevice: includeDevice)?.hash
            guard recheckMacHash == expectedMac else { throw Failure.authorizationStale }
        }

        // Atomically back up the existing Mac save without pruning yet (skip if macSave is currently empty).
        var backup: URL?
        let existingLocalFolders = there.folders.filter { fm.fileExists(atPath: Self.macPath($0, save: macSave).path) }
        if !existingLocalFolders.isEmpty {
            backup = try atomicBackupMacFolders(existingLocalFolders, side: "mac", fileManager: fm)
        }

        // Move entries step by step with full reverse rollback if the second move fails.
        let rollbackRoot = macSave.deletingLastPathComponent().appendingPathComponent(".save-rollback-\(UUID().uuidString)", isDirectory: true)
        var movedOld: [(backup: URL, target: URL, label: String)] = []
        var installedNew: [URL] = []
        var swappedOK = false
        defer {
            if swappedOK { try? fm.removeItem(at: rollbackRoot) }
        }

        do {
            try fm.createDirectory(at: rollbackRoot, withIntermediateDirectories: true)
            for f in there.folders {
                let target = Self.macPath(f, save: macSave)
                if fm.fileExists(atPath: target.path) {
                    try faultHook?("beforeMoveOld:\(f)")
                    let savedOld = rollbackRoot.appendingPathComponent(f, isDirectory: true)
                    try fm.moveItem(at: target, to: savedOld)
                    movedOld.append((backup: savedOld, target: target, label: f))
                }
            }
            for f in there.folders {
                let stagedName = (f == "save_device") ? "save_device" : "save"
                let src = incoming.appendingPathComponent(stagedName, isDirectory: true)
                let target = Self.macPath(f, save: macSave)
                try faultHook?("beforeMoveIncoming:\(f)")
                try fm.moveItem(at: src, to: target)
                installedNew.append(target)
            }
            swappedOK = true
        } catch {
            var restoredAll = true
            for installed in installedNew.reversed() {
                if fm.fileExists(atPath: installed.path) {
                    do { try fm.removeItem(at: installed) } catch { restoredAll = false }
                }
            }
            for item in movedOld.reversed() {
                do { try fm.moveItem(at: item.backup, to: item.target) } catch { restoredAll = false }
            }
            if restoredAll {
                try? fm.removeItem(at: rollbackRoot)
            }
            throw error
        }

        // Clear the cloud baseline only after replacement commits cleanly (CODE-10).
        CloudSaveCheck.clearBase(save: macSave)
        return backup
    }

    /// The Mac's save replaces the device's.
    /// CODE-10: acquires `<save>.lock`, freezes local source snapshot before copying, backs up device save atomically first,
    /// and reports partial device write scope + backup path clearly if a later folder fails.
    func macToDevice(
        isRunning: () -> Bool = { false },
        expectedMacSourcePath: String? = nil,
        expectedMacHash: String?? = nil,
        expectedDeviceBase: String? = nil,
        expectedDeviceManifest: [FileManifestEntry]? = nil,
        expectedDeviceNewest: Date?? = nil,
        expectedDeviceFolders: [String]? = nil,
        expectedDeviceContentDigest: String?? = nil
    ) throws -> URL? {
        guard !isRunning() else { throw Failure.gameRunning }
        let fm = FileManager.default
        guard !CloudSaveCheck.hasPendingPullJournal(save: macSave, fm: fm) else {
            throw Failure.pendingPullJournal
        }
        guard let lock = SaveStoreLockHandle.acquire(save: macSave) else {
            throw Failure.saveLocked
        }
        defer { lock.release() }

        let includeDevice = (userSlot == 1)
        let activeMacRoot = effectiveMacSourceRoot()
        if let expectedMacSourcePath,
           activeMacRoot.standardizedFileURL.path != URL(fileURLWithPath: expectedMacSourcePath).standardizedFileURL.path {
            throw Failure.authorizationStale
        }
        if let expectedMac = expectedMacHash {
            let currentMacHash = CloudSaveCheck.localSave(save: activeMacRoot, includeDevice: includeDevice)?.hash
            guard currentMacHash == expectedMac else { throw Failure.authorizationStale }
        }

        let here = readMac()
        guard !here.folders.isEmpty else { throw Failure.noMacSave }

        // Freeze the local source copy and matching sibling .size files (R3-02),
        // then re-hash the frozen copy with CloudSaveCheck.localSave to avoid false authorizationStale on saves with .size.
        let frozenSource = macSave.deletingLastPathComponent().appendingPathComponent(".save-frozen-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: frozenSource, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: frozenSource) }
        for f in here.folders {
            let src = Self.macPath(f, save: activeMacRoot)
            guard fm.fileExists(atPath: src.path) else { throw Failure.authorizationStale }
            let frozenName = (f == "save_device") ? "save_device" : f
            try fm.copyItem(at: src, to: frozenSource.appendingPathComponent(frozenName, isDirectory: true))
        }
        let frozenPrimaryName = here.folders.first(where: { $0 != "save_device" }) ?? (userSlot > 1 ? "save_user\(userSlot)" : "save")
        let frozenPrimary = frozenSource.appendingPathComponent(frozenPrimaryName, isDirectory: true)
        try Self.copyValidSizeRecords(from: activeMacRoot, to: frozenPrimary, includeDevice: includeDevice, fileManager: fm)
        if let expectedMac = expectedMacHash {
            let frozenHash = CloudSaveCheck.localSave(save: frozenPrimary, includeDevice: includeDevice)?.hash
            guard frozenHash == expectedMac else { throw Failure.authorizationStale }
        }

        let (folder, there) = try resolveDevice()
        if let expectedDeviceBase, !expectedDeviceBase.isEmpty, folder != expectedDeviceBase {
            throw Failure.authorizationStale
        }
        if let expectedFolders = expectedDeviceFolders, Set(expectedFolders) != Set(there.folders) {
            throw Failure.authorizationStale
        }
        if let expectedDeviceManifest, expectedDeviceManifest != there.manifest {
            throw Failure.authorizationStale
        }
        if let expectedNewest = expectedDeviceNewest, expectedNewest != there.newest {
            throw Failure.authorizationStale
        }

        var backup: URL?
        if !there.folders.isEmpty {
            try fm.createDirectory(at: backups, withIntermediateDirectories: true)
            let backupStage = backups.appendingPathComponent(".backup-stage-\(UUID().uuidString)", isDirectory: true)
            var published = false
            defer { if !published { try? fm.removeItem(at: backupStage) } }
            try fm.createDirectory(at: backupStage, withIntermediateDirectories: true)
            var stagedPairs: [(logical: String, staged: String)] = []
            for f in there.folders {
                try copyFrom(folder + "/" + f, to: backupStage.appendingPathComponent(f, isDirectory: true))
                stagedPairs.append((logical: f, staged: f))
            }
            // R3-03: Verify the read-back device save by path, size, and content digest; abort with 0 copyTo on any drift.
            guard let backedInfo = Self.inspectStagedDeviceDirectory(in: backupStage, folderPairs: stagedPairs) else {
                throw Failure.authorizationStale
            }
            if !there.manifest.isEmpty {
                guard Self.verifyStagedMatchesManifest(stagedSizes: backedInfo.fileSizes, expectedManifest: there.manifest) else {
                    throw Failure.authorizationStale
                }
            }
            if let expectedDigest = expectedDeviceContentDigest {
                guard backedInfo.sha256 == expectedDigest else {
                    throw Failure.authorizationStale
                }
            }
            backup = try SwitchSaveBackup.publishDirectoryAtomically(staging: backupStage, into: backups, side: "device", now: now())
            published = true
        } else if let expectedDigest = expectedDeviceContentDigest, expectedDigest != nil {
            throw Failure.authorizationStale
        }

        guard !isRunning() else { throw Failure.gameRunning }

        var copiedFolders: [String] = []
        for f in here.folders {
            let frozenDir = frozenSource.appendingPathComponent(f, isDirectory: true)
            let r = devicectl.run(Self.copyToCommand(device: device, bundle: bundle, source: frozenDir.path, destination: folder + "/" + f))
            guard r.ok else {
                let failure = Self.failure(r.output)
                if !copiedFolders.isEmpty {
                    let detail: String = {
                        if case .device(let line) = failure { return line }
                        if case .timeout = failure { return DeviceControl.timedOut }
                        return r.output
                    }()
                    throw Failure.partialDeviceWrite(copied: copiedFolders, failedFolder: f, backup: backup, detail: detail)
                }
                throw failure
            }
            copiedFolders.append(f)
        }
        return backup
    }

    private func atomicBackupMacFolders(_ folders: [String], side: String, fileManager fm: FileManager) throws -> URL {
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        let staging = backups.appendingPathComponent(".backup-stage-\(UUID().uuidString)", isDirectory: true)
        var published = false
        defer { if !published { try? fm.removeItem(at: staging) } }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        for f in folders {
            let src = Self.macPath(f, save: macSave)
            if fm.fileExists(atPath: src.path) {
                try fm.copyItem(at: src, to: staging.appendingPathComponent(f, isDirectory: true))
            }
        }
        let publishedDir = try SwitchSaveBackup.publishDirectoryAtomically(staging: staging, into: backups, side: side, now: now())
        published = true
        return publishedDir
    }

    func copyFrom(_ source: String, to local: URL) throws {
        let r = devicectl.run(Self.copyFromCommand(device: device, bundle: bundle, source: source, destination: local.path))
        guard r.ok else { throw Self.failure(r.output) }
        Self.hoist(local)
        guard Self.hasSaveFiles(in: local) else { throw Failure.device(source) }
    }

    // ---- devicectl's command lines ----

    static func listCommand(device: String, bundle: String, subdirectory: String, recurse: Bool, json: String) -> [String] {
        ["device", "info", "files", "--device", device, "--domain-type", "appDataContainer", "--domain-identifier", bundle,
         "--subdirectory", subdirectory, recurse ? "--recurse" : "--no-recurse", "--json-output", json]
    }

    static func copyFromCommand(device: String, bundle: String, source: String, destination: String) -> [String] {
        ["device", "copy", "from", "--device", device, "--source", source, "--destination", destination,
         "--domain-type", "appDataContainer", "--domain-identifier", bundle]
    }

    static func copyToCommand(device: String, bundle: String, source: String, destination: String) -> [String] {
        ["device", "copy", "to", "--device", device, "--source", source, "--destination", destination,
         "--domain-type", "appDataContainer", "--domain-identifier", bundle]
    }

    // ---- pure helpers ----

    static func hasSaveFiles(in folder: URL) -> Bool {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
        return walk.contains { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile } == true }
    }

    static func newest(in folder: URL) -> Date? {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) else { return nil }
        var newest: Date?
        for case let url as URL in walk {
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), v.isRegularFile == true,
                  let date = v.contentModificationDate,
                  date.timeIntervalSince1970 > 0 else { continue }
            newest = max(newest ?? date, date)
        }
        return newest
    }

    static func countRegularFiles(in folder: URL) -> Int {
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return 0 }
        var count = 0
        for case let url as URL in walk {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                count += 1
            }
        }
        return count
    }

    static func parseListing(_ data: Data) -> (files: Int, newest: Date?)? {
        guard let detailed = parseListingDetailed(data, folderPrefix: "") else { return nil }
        return (detailed.files, detailed.newest)
    }

    static func date(_ raw: Any) -> Date? {
        if let n = raw as? Double { return n > 1_000_000_000 ? Date(timeIntervalSince1970: n) : Date(timeIntervalSinceReferenceDate: n) }
        guard let s = raw as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func hoist(_ local: URL) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard let items = try? fm.contentsOfDirectory(atPath: local.path), items == [local.lastPathComponent],
              fm.fileExists(atPath: local.appendingPathComponent(items[0]).path, isDirectory: &isDir), isDir.boolValue else { return }
        let aside = local.deletingLastPathComponent().appendingPathComponent(".hoist-\(UUID().uuidString)")
        guard (try? fm.moveItem(at: local.appendingPathComponent(items[0]), to: aside)) != nil else { return }
        try? fm.removeItem(at: local)
        try? fm.moveItem(at: aside, to: local)
    }

    static func lastLine(_ output: String) -> String {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.last(where: { $0.lowercased().contains("error") }) ?? lines.last ?? "devicectl"
    }

    enum Side { case mac, device }

    static func newer(mac: Date?, device: Date?) -> Side? {
        switch (mac, device) {
        case (nil, nil): return nil
        case (_, nil): return .mac
        case (nil, _): return .device
        case let (m?, d?): return abs(m.timeIntervalSince(d)) < 3 ? nil : (m > d ? .mac : .device)
        }
    }

    static func running(titleID: String, apps: [URL]) -> Bool {
        apps.contains { app in
            (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["DMTitleID"] as? String)?.uppercased() == titleID.uppercased()
        }
    }

    static func runningOnMac(titleID: String) -> Bool {
        running(titleID: titleID, apps: NSWorkspace.shared.runningApplications.compactMap(\.bundleURL))
    }
}

/// PLAN-01 + PLAN-04: Unified saves sheet ordered (1) Devices -> (2) Local save -> (3) Cloud saves with the confirm sheet at the stable root.
struct SavesView: View {
    @ObservedObject var m: BuildStore
    @EnvironmentObject var loc: Localizer
    @ObservedObject var library: GameLibrary
    let gameID: UUID
    var support: URL? = nil
    @ObservedObject private var saveSettings: SaveSettingsStore
    @ObservedObject private var players: PlayerProfileStore
    private let switchSync: SwitchSyncStore?
    var onRepairSwitch: ((SwitchRepairRequest) -> Void)? = nil
    @StateObject private var model: SavesModel
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var focus: PadFocus
    @Environment(\.launcherDropdownHost) private var dropdowns

    @State private var pendingConfirmation: DeviceSavePendingConfirmation?
    @State private var confirmedAction: DeviceSavePendingConfirmation?
    @State private var busy = false
    private let galleryState: SavesModel.DeviceState?
    private let galleryCloudPreview: (check: CloudSaveSync.FolderCheck?, last: (state: CloudSaveSync.LogState?, date: Date?)?)?

    init(m: BuildStore, library: GameLibrary, gameID: UUID,
         saveSettings: SaveSettingsStore? = nil, players: PlayerProfileStore? = nil,
         switchSync: SwitchSyncStore? = nil,
         onRepairSwitch: ((SwitchRepairRequest) -> Void)? = nil,
         devicectl: DeviceControl? = nil, support: URL? = nil,
         listDevices: (() -> [AppleDevice])? = nil, timeout: TimeInterval = 30,
         galleryState: SavesModel.DeviceState? = nil,
         galleryCloudPreview: (check: CloudSaveSync.FolderCheck?, last: (state: CloudSaveSync.LogState?, date: Date?)?)? = nil) {
        self.galleryState = galleryState
        self.galleryCloudPreview = galleryCloudPreview
        self.m = m; self.library = library; self.gameID = gameID; self.support = support
        self.switchSync = switchSync
        self.onRepairSwitch = onRepairSwitch
        let resolvedSettings = saveSettings ?? SaveSettingsStore()
        let resolvedPlayers = players ?? PlayerProfileStore()
        self._saveSettings = ObservedObject(wrappedValue: resolvedSettings)
        self._players = ObservedObject(wrappedValue: resolvedPlayers)
        let game = library.games.first { $0.id == gameID } ?? LibraryGame(titleID: "", name: "")
        let override = resolvedSettings.game(game.titleID)
        let appEngine = SaveEngines.forApp(game.appPath, titleID: game.titleID)
        let mac = support.map {
            SaveTransfer.macSave(titleID: game.titleID, appPath: game.appPath, global: resolvedSettings.global, game: override, support: $0, engine: appEngine)
        } ?? SaveTransfer.macSave(titleID: game.titleID, appPath: game.appPath, global: resolvedSettings.global, game: override, engine: appEngine)
        let activePlayer = resolvedPlayers.active
        let isDm = appEngine is DmSaveEngine
        let slot = isDm ? activePlayer.effectiveSlot : 1
        let effectiveMacSave = isDm ? activePlayer.saveFolder(base: mac.save, engine: appEngine) : mac.save
        let effectiveLegacy = slot == 1 ? mac.legacy : nil
        let control = devicectl ?? .xcrun(m.devices.xcrun, runner: m.runner)
        let template = SaveTransfer(titleID: game.titleID, macSave: effectiveMacSave, legacySave: effectiveLegacy, device: "", bundle: "", devicectl: control, userSlot: slot)
        let known = m.devices.devices, xcrun = m.devices.xcrun, runner = m.runner
        let list: () -> [AppleDevice] = listDevices ?? (devicectl == nil ? { DeviceTools.devices(xcrun: xcrun, timeout: 10, runner: runner) } : { known })
        let key = "saveTransfer.device." + game.titleID
        _model = StateObject(wrappedValue: SavesModel(
            template: template, name: game.name,
            recordedBundle: NSDictionary(contentsOfFile: game.iosAppPath + "/Info.plist")?["CFBundleIdentifier"] as? String,
            recordedDevice: game.installedDevice, installTarget: m.devices.installDevice,
            remembered: UserDefaults.standard.string(forKey: key) ?? "",
            rememberChoice: { UserDefaults.standard.set($0, forKey: key) },
            listDevices: list, timeout: timeout))
    }

    private var game: LibraryGame? { library.games.first { $0.id == gameID } }

    var body: some View {
        DSScrollingSheet(width: 640, height: 700, title: loc.t("saves.title"), message: game?.displayName(loc.lang) ?? "") {
            // PLAN-01: Keep strict order (1) Devices -> (2) Local save -> (3) Cloud saves.
            SaveDeviceTransferSection(
                game: game,
                model: model,
                saveSettings: saveSettings,
                players: players,
                switchSync: switchSync,
                pendingConfirmation: $pendingConfirmation,
                confirmedAction: $confirmedAction,
                busy: $busy,
                support: support,
                padScope: "saves",
                showSectionHeader: true,
                shortPath: m.shortPath,
                onMacSaveChanged: { model.refreshMacOnly() },
                onRepairSwitch: { req in
                    dropdowns?.close()
                    pendingConfirmation = nil
                    onRepairSwitch?(req)
                }
            )
            if let game {
                GameSavesSection(
                    game: game,
                    settings: saveSettings,
                    players: players,
                    support: support,
                    padScope: "saves"
                )
                CloudSavesCard(
                    game: game,
                    overrides: saveSettings,
                    players: players,
                    switchSync: switchSync,
                    preview: galleryCloudPreview,
                    support: support,
                    padScope: "saves",
                    onCloudStateChanged: {
                        model.refreshMacOnly()
                        guard let switchSync else { return }
                        let engine = SaveEngines.forApp(game.appPath, titleID: game.titleID)
                        let eff = SaveLocations.effectiveSave(titleID: game.titleID, appPath: game.appPath, global: saveSettings.global, game: saveSettings.game(game.titleID), support: support ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0], engine: engine)
                        let slot = engine is DmSaveEngine ? players.active.effectiveSlot : 1
                        let local = players.active.saveFolder(base: eff.path, engine: engine)
                        let cloud = switchCloudFolder(for: game.titleID, appPath: game.appPath, saveSettings: saveSettings).map { URL(fileURLWithPath: CloudSaveSync.saveFile(folder: $0.path, titleID: game.titleID, slot: slot)) }
                        _ = switchSync.refreshTitle(game.titleID, localSave: local, cloudFile: cloud, slot: slot, includeDevice: slot == 1)
                    }
                )
            }
        } leading: {
            Text(loc.t("saves.noteUnified"))
                .font(DS.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        } buttons: {
            DSSheetPrimaryButton(loc.t("launch.done"), takesReturn: pendingConfirmation == nil) { dismiss() }
                .disabled(busy || pendingConfirmation != nil)
                .padTarget("saves.done", scope: "saves", focusColor: DS.Color.accentOn, enabled: !busy && pendingConfirmation == nil) {
                    if !busy && pendingConfirmation == nil { dismiss() }
                }
        }
        .padScope("saves", focus)
        .sheet(item: $pendingConfirmation) { item in
            DeviceSaveConfirmSheet(
                confirmation: item,
                cancel: {
                    pendingConfirmation = nil
                    focus.scope = "saves"
                },
                confirm: {
                    pendingConfirmation = nil
                    focus.scope = "saves"
                    confirmedAction = item
                }
            )
            .environmentObject(loc)
            .environmentObject(focus)
        }
        .onChange(of: pendingConfirmation?.id) { id in
            focus.scope = id != nil ? "saveconfirm" : "saves"
        }
        .onAppear { if let galleryState { model.showForGallery(galleryState) } else { model.begin() } }
        .onDisappear { model.invalidate() }
    }
}
