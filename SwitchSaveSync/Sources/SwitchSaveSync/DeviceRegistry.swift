import CryptoKit
import Darwin
import Foundation

/// Isolated local registry record for a single Switch console.
public struct SwitchDeviceRecord: Codable, Equatable, Sendable, Identifiable {
    public var id: String { deviceID }
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var linkKeyHex: String
    public var lastHost: String?
    public var lastPort: UInt16
    public var lastSeen: Date?
    public var lastGeneration: UInt64
    public var preferredUserUID: String?
    public var preferredUserName: String?
    public var updatedAt: Date?

    public init(
        deviceID: String,
        deviceName: String,
        model: String,
        linkKeyHex: String,
        lastHost: String? = nil,
        lastPort: UInt16 = NXSyncConstants.defaultTCPPort,
        lastSeen: Date? = nil,
        lastGeneration: UInt64 = 0,
        preferredUserUID: String? = nil,
        preferredUserName: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.deviceID = deviceID.lowercased()
        self.deviceName = deviceName
        self.model = model
        self.linkKeyHex = linkKeyHex.lowercased()
        self.lastHost = lastHost
        self.lastPort = lastPort
        self.lastSeen = lastSeen
        self.lastGeneration = lastGeneration
        self.preferredUserUID = preferredUserUID
        self.preferredUserName = preferredUserName
        self.updatedAt = updatedAt
    }

    public func displayName(discoveredName: String?) -> String {
        if !deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return deviceName }
        return discoveredName ?? deviceName
    }

    public var linkKey: LinkKey? {
        LinkKey(hex: linkKeyHex)
    }

    /// Masked sync key display keeping only the last 4 characters by default.
    public var maskedLinkKey: String {
        let trimmed = linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return "•••• ••••" }
        return "•••• •••• \(trimmed.suffix(4).uppercased())"
    }
}

/// Full scope key isolating sync metadata and relay staging directories (CR-10):
/// Segregates by device, Switch user UID, TitleID, player slot, container scope (includeDevice), and cloud path.
public struct SwitchSyncScope: Equatable, Hashable, Sendable, Codable {
    public var deviceID: String
    public var titleID: String
    public var userUID: String
    public var slot: Int
    public var includeDevice: Bool
    public var cloudTargetPath: String?

    public init(
        deviceID: String,
        titleID: String,
        userUID: String = "",
        slot: Int = 1,
        includeDevice: Bool = true,
        cloudTargetPath: String? = nil
    ) {
        self.deviceID = deviceID.lowercased()
        self.titleID = titleID.uppercased()
        self.userUID = userUID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.slot = max(1, slot)
        self.includeDevice = includeDevice
        if let raw = cloudTargetPath, !raw.isEmpty {
            self.cloudTargetPath = URL(fileURLWithPath: raw).standardizedFileURL.path
        } else {
            self.cloudTargetPath = nil
        }
    }

    public init(
        deviceID: String,
        titleID: String,
        userUID: String = "",
        slot: Int = 1,
        includeDevice: Bool = true,
        cloudFileURL: URL?
    ) {
        self.init(
            deviceID: deviceID,
            titleID: titleID,
            userUID: userUID,
            slot: slot,
            includeDevice: includeDevice,
            cloudTargetPath: cloudFileURL?.standardizedFileURL.path
        )
    }

    public var scopeKey: String {
        let uidToken: String = {
            let clean = userUID.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            return clean.isEmpty ? "default" : String(clean.prefix(32))
        }()
        let devToken = includeDevice ? "d1" : "d0"
        let targetToken: String = {
            guard let path = cloudTargetPath, !path.isEmpty else { return "local" }
            let digest = SHA256.hash(data: Data(path.utf8))
            let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
            return "c-\(hex)"
        }()
        return "u-\(uidToken)_s\(slot)_\(devToken)_\(targetToken)"
    }
}

/// Baseline and offline cache metadata for a single isolated scope in the local relay directory.
public struct RelayTitleMetadata: Codable, Equatable, Sendable {
    public var deviceID: String
    public var titleID: String
    /// Scope key owning this metadata (prevents legacy unscoped baselines from being misapplied).
    public var scopeKey: String?
    /// Three-way baseline hash for Switch <-> iCloud relay sync (must not be overwritten by direct local pulls/pushes).
    public var lastSyncedHash: String?
    /// Three-way baseline hash for direct Switch <-> local pulls/pushes (decoupled from the iCloud baseline).
    public var lastLocalSyncedHash: String?
    public var lastSwitchHash: String?
    public var lastCloudHash: String?
    public var lastSyncDate: Date?
    public var switchSaved: Date?
    public var files: Int
    public var bytes: UInt64
    public var hasDeviceSave: Bool
    public var hasSizeRecord: Bool

    public init(
        deviceID: String,
        titleID: String,
        scopeKey: String? = nil,
        lastSyncedHash: String? = nil,
        lastLocalSyncedHash: String? = nil,
        lastSwitchHash: String? = nil,
        lastCloudHash: String? = nil,
        lastSyncDate: Date? = nil,
        switchSaved: Date? = nil,
        files: Int = 0,
        bytes: UInt64 = 0,
        hasDeviceSave: Bool = false,
        hasSizeRecord: Bool = false
    ) {
        self.deviceID = deviceID.lowercased()
        self.titleID = titleID.uppercased()
        self.scopeKey = scopeKey
        self.lastSyncedHash = lastSyncedHash
        self.lastLocalSyncedHash = lastLocalSyncedHash
        self.lastSwitchHash = lastSwitchHash
        self.lastCloudHash = lastCloudHash
        self.lastSyncDate = lastSyncDate
        self.switchSaved = switchSaved
        self.files = files
        self.bytes = bytes
        self.hasDeviceSave = hasDeviceSave
        self.hasSizeRecord = hasSizeRecord
    }
}

/// Multi-device isolated Switch registry with a process-wide shared lock and atomic transactional writes (CR-10 and CR-17).
///
/// Isolation rules:
/// - All keys, baselines, offline metadata, and relay archives live under local
///   `switch-saves/<device_id>/<TitleID>/scopes/<scopeKey>/`.
/// - iCloud Drive stores only the final single archive `<CloudSaves>/<TitleID>/save.dmsync` (or `save_user<N>.dmsync`).
public final class SwitchDeviceRegistry: @unchecked Sendable {
    public let rootDirectory: URL
    private let fileManager: FileManager
    private let sharedLock: NSRecursiveLock
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let onPreferredUserChange: @Sendable () -> Void
    private var devices: [String: SwitchDeviceRecord] = [:]
    private var tombstones: [String: Date] = [:]

    private final class RootLockTable: @unchecked Sendable {
        static let shared = RootLockTable()
        private let guardLock = NSLock()
        private var locksByRoot: [String: NSRecursiveLock] = [:]

        func lock(for rootDirectory: URL) -> NSRecursiveLock {
            let key = rootDirectory.standardizedFileURL.path
            guardLock.lock()
            defer { guardLock.unlock() }
            if let existing = locksByRoot[key] {
                return existing
            }
            let created = NSRecursiveLock()
            locksByRoot[key] = created
            return created
        }
    }

    private static func sharedLock(for rootDirectory: URL) -> NSRecursiveLock {
        RootLockTable.shared.lock(for: rootDirectory)
    }

    private struct RegistryFile: Codable {
        var version: Int
        var devices: [SwitchDeviceRecord]
        var tombstones: [String: Date]?
    }

    public init(
        rootDirectory: URL,
        fileManager: FileManager = .default,
        onPreferredUserChange: @escaping @Sendable () -> Void = {}
    ) throws {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.fileManager = fileManager
        self.sharedLock = Self.sharedLock(for: self.rootDirectory)
        self.onPreferredUserChange = onPreferredUserChange
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601

        try fileManager.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
        try load()
    }

    public var registryFileURL: URL {
        rootDirectory.appendingPathComponent("registry.json", isDirectory: false)
    }

    /// Legacy root path for a device and title: `switch-saves/<device_id>/<TitleID>/`.
    public func relayDirectory(deviceID: String, titleID: String) -> URL {
        let safeDevice = Self.sanitizeID(deviceID, lowercased: true)
        let safeTitle = Self.sanitizeID(titleID, lowercased: false)
        return rootDirectory
            .appendingPathComponent("switch-saves", isDirectory: true)
            .appendingPathComponent(safeDevice, isDirectory: true)
            .appendingPathComponent(safeTitle, isDirectory: true)
    }

    /// Fallback backup directory isolated by full scope (device, title, UID, slot, container scope, cloud path) to avoid sharing quotas (CODE-13).
    public func relayBackupsRoot(scope: SwitchSyncScope) -> URL {
        relayDirectory(scope: scope)
            .appendingPathComponent("backups", isDirectory: true)
    }

    /// Legacy fallback backup directory scoped to the default scope.
    public func relayBackupsRoot(deviceID: String, titleID: String) -> URL {
        relayBackupsRoot(scope: SwitchSyncScope(deviceID: deviceID, titleID: titleID))
    }

    /// Relay directory isolated by full scope: `switch-saves/<device_id>/<TitleID>/scopes/<scopeKey>/`.
    public func relayDirectory(scope: SwitchSyncScope) -> URL {
        relayDirectory(deviceID: scope.deviceID, titleID: scope.titleID)
            .appendingPathComponent("scopes", isDirectory: true)
            .appendingPathComponent(scope.scopeKey, isDirectory: true)
    }

    /// Scope-isolated relay archive path: `.../scopes/<scopeKey>/relay.dmsync`.
    public func relayArchiveURL(scope: SwitchSyncScope) -> URL {
        relayDirectory(scope: scope)
            .appendingPathComponent("relay.dmsync", isDirectory: false)
    }

    /// Scope-isolated conflict copy path: `.../scopes/<scopeKey>/conflict-<tag>.dmsync`.
    public func conflictArchiveURL(scope: SwitchSyncScope, tag: String = UUID().uuidString) -> URL {
        let safeTag = Self.sanitizeID(tag, lowercased: true)
        return relayDirectory(scope: scope)
            .appendingPathComponent("conflict-\(safeTag).dmsync", isDirectory: false)
    }

    /// Scope-isolated offline cache and baseline metadata path: `.../scopes/<scopeKey>/meta.json`.
    public func relayMetadataURL(scope: SwitchSyncScope) -> URL {
        relayDirectory(scope: scope)
            .appendingPathComponent("meta.json", isDirectory: false)
    }

    /// Convenience overload (default slot=1, includeDevice=true, local scope).
    public func relayArchiveURL(deviceID: String, titleID: String) -> URL {
        relayArchiveURL(scope: SwitchSyncScope(deviceID: deviceID, titleID: titleID))
    }

    /// Convenience overload (default slot=1, includeDevice=true, local scope).
    public func relayMetadataURL(deviceID: String, titleID: String) -> URL {
        relayMetadataURL(scope: SwitchSyncScope(deviceID: deviceID, titleID: titleID))
    }

    /// Final single iCloud archive path: `<cloudFolder>/<TitleID>/save.dmsync` (slot 1) or `save_user<slot>.dmsync`.
    public static func cloudArchiveURL(in cloudFolder: URL, titleID: String, slot: Int = 1) -> URL {
        let upper = titleID.uppercased()
        let fileName = slot <= 1 ? "save.dmsync" : "save_user\(slot).dmsync"
        if cloudFolder.lastPathComponent.caseInsensitiveCompare(upper) == .orderedSame {
            return cloudFolder.appendingPathComponent(fileName, isDirectory: false)
        }
        return cloudFolder
            .appendingPathComponent(upper, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    // MARK: - Device CRUD (synced with disk under shared lock)

    public func allDevices() -> [SwitchDeviceRecord] {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try? loadLocked()
        return devices.values.sorted { $0.deviceID < $1.deviceID }
    }

    public func device(id: String) -> SwitchDeviceRecord? {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try? loadLocked()
        return devices[id.lowercased()]
    }

    public func allTombstones() -> [String: Date] {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try? loadLocked()
        return tombstones
    }

    public func upsertDevice(_ record: SwitchDeviceRecord, now: Date = Date()) throws {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
        var normalized = record
        normalized.deviceID = record.deviceID.lowercased()
        normalized.linkKeyHex = record.linkKeyHex.lowercased()
        var stamp = SwitchDeviceManifestSync.normalizeTimestamp(record.updatedAt ?? now)
        // ISO-8601 timestamps have second precision. A local edit or explicit re-pair
        // must beat the previous version even when both happen in the same second.
        if record.updatedAt == nil, let previous = devices[normalized.deviceID]?.updatedAt {
            stamp = max(stamp, previous.addingTimeInterval(1))
        }
        if let tomb = tombstones[normalized.deviceID] {
            if record.updatedAt != nil && stamp <= tomb { return }
            stamp = max(stamp, tomb.addingTimeInterval(1))
            tombstones.removeValue(forKey: normalized.deviceID)
        }
        normalized.updatedAt = stamp
        devices[normalized.deviceID] = normalized
        try saveLocked()
    }

    public func updateFromDiscovery(_ discovered: DiscoveredSwitch) throws {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
        guard var existing = devices[discovered.deviceID.lowercased()] else { return }
        guard existing.lastHost != discovered.host || existing.lastPort != discovered.tcpPort
                || existing.lastGeneration != discovered.generation || existing.lastSeen == nil else { return }
        existing.lastHost = discovered.host
        existing.lastPort = discovered.tcpPort
        existing.lastSeen = discovered.discoveredAt
        existing.lastGeneration = discovered.generation
        // Never bump updatedAt for runtime discovery to avoid needless cloud manifest writes
        devices[existing.deviceID] = existing
        try saveLocked()
    }

    /// Atomically pins or updates the preferred user UID for a Switch (CR-10: verifies the record exists and persists under the same lock).
    public func updatePreferredUserUID(_ uid: String, userName: String? = nil, forDeviceID id: String, now: Date = Date()) throws {
        var didSave = false
        sharedLock.lock()
        defer {
            sharedLock.unlock()
            if didSave { onPreferredUserChange() }
        }
        try loadLocked()
        let key = id.lowercased()
        guard var existing = devices[key] else {
            throw SwitchSyncError.notFound("Switch device \(key) does not exist in registry.")
        }
        let normalized = uid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            throw SwitchSyncError.protocolError("Switch user UID must not be empty.")
        }
        let cleanName = userName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = (cleanName?.isEmpty == false) ? cleanName : existing.preferredUserName
        if existing.preferredUserUID?.lowercased() == normalized && existing.preferredUserName == effectiveName {
            return
        }
        existing.preferredUserUID = normalized
        existing.preferredUserName = effectiveName
        existing.updatedAt = max(SwitchDeviceManifestSync.normalizeTimestamp(now), existing.updatedAt?.addingTimeInterval(1) ?? .distantPast)
        devices[key] = existing
        try saveLocked()
        didSave = true
    }

    /// Atomically updates the pairing key of an existing Switch in place (CR-28):
    /// Preserves deviceName, model, lastHost, lastPort, lastSeen, lastGeneration, and preferredUserUID.
    /// Throws if the device is missing or was concurrently deleted so it is never resurrected.
    @discardableResult
    public func updateLinkKey(_ linkKeyHex: String, forDeviceID id: String, now: Date = Date()) throws -> SwitchDeviceRecord {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
        let key = id.lowercased()
        guard var existing = devices[key] else {
            throw SwitchSyncError.notFound("Switch device \(key) no longer exists in registry.")
        }
        let cleanKey = linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard LinkKey(hex: cleanKey) != nil else {
            throw SwitchSyncError.protocolError("Invalid link key format.")
        }
        existing.linkKeyHex = cleanKey
        existing.updatedAt = max(SwitchDeviceManifestSync.normalizeTimestamp(now), existing.updatedAt?.addingTimeInterval(1) ?? .distantPast)
        devices[key] = existing
        try saveLocked()
        return existing
    }

    /// Atomically renames a paired Switch and bumps updatedAt so the change syncs to other Apple devices.
    @discardableResult
    public func renameDevice(id: String, to newName: String, now: Date = Date()) throws -> SwitchDeviceRecord {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
        let key = id.lowercased()
        guard var existing = devices[key] else {
            throw SwitchSyncError.notFound("Switch device \(key) no longer exists in registry.")
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SwitchSyncError.protocolError("Device name must not be empty.")
        }
        existing.deviceName = trimmed
        existing.updatedAt = max(SwitchDeviceManifestSync.normalizeTimestamp(now), existing.updatedAt?.addingTimeInterval(1) ?? .distantPast)
        devices[key] = existing
        try saveLocked()
        return existing
    }

    public func removeDevice(id: String, purgeRelayData: Bool = false, now: Date = Date()) throws {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
        let key = id.lowercased()
        let existingUpdatedAt = devices[key]?.updatedAt
        devices.removeValue(forKey: key)
        if key.count == 16 && DMSyncArchive.isLowerHexString(key) {
            let deletedAt = SwitchDeviceManifestSync.normalizeTimestamp(
                max(now, (existingUpdatedAt ?? now))
            )
            if let old = tombstones[key] {
                tombstones[key] = max(old, deletedAt)
            } else {
                tombstones[key] = deletedAt
            }
        }
        try saveLocked()
        if purgeRelayData {
            let dir = rootDirectory
                .appendingPathComponent("switch-saves", isDirectory: true)
                .appendingPathComponent(Self.sanitizeID(key, lowercased: true), isDirectory: true)
            try? fileManager.removeItem(at: dir)
        }
    }

    /// Exports a redacted cross-device manifest excluding runtime fields (lastHost / lastSeen / lastGeneration).
    public func exportSyncedManifest(now _: Date = Date()) -> SwitchSyncedDeviceManifest {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try? loadLocked()
        let entries = devices.values.map {
            SwitchDeviceManifestSync.syncedEntry(from: $0)
        }
        let tombs = tombstones.map {
            SwitchSyncedDeviceTombstone(deviceID: $0.key, deletedAt: SwitchDeviceManifestSync.normalizeTimestamp($0.value))
        }
        return SwitchSyncedDeviceManifest(
            schemaVersion: SwitchSyncedDeviceManifest.currentSchemaVersion,
            devices: entries,
            tombstones: tombs
        )
    }

    /// Atomically merges a remote manifest via LWW + tombstone and persists under the process-wide lock.
    @discardableResult
    public func applySyncedManifest(
        _ remote: SwitchSyncedDeviceManifest?,
        now: Date = Date()
    ) throws -> SwitchDeviceManifestMergeOutcome {
        try applyCloudManifests(current: remote, legacy: nil, now: now)
    }

    func applyCloudManifests(
        current: SwitchSyncedDeviceManifest?,
        legacy: SwitchSyncedDeviceManifest?,
        now: Date,
        preview: Bool = false
    ) throws -> SwitchDeviceManifestMergeOutcome {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
        let outcome = SwitchDeviceManifestSync.merge(
            localRecords: Array(devices.values),
            localTombstones: tombstones,
            remote: SwitchDeviceManifestSync.cloudMergeSource(current: current, legacy: legacy, localTombstones: tombstones),
            now: now
        )
        if !preview && outcome.localChanged {
            var nextDevices: [String: SwitchDeviceRecord] = [:]
            for rec in outcome.mergedRecords {
                nextDevices[rec.deviceID.lowercased()] = rec
            }
            devices = nextDevices
            tombstones = outcome.mergedTombstones
            try saveLocked()
        }
        return outcome
    }

    // MARK: - Scope-isolated baseline and offline cache metadata (CR-10 + CR-17)

    /// Reads metadata for the given scope. Legacy unscoped `meta.json` files are treated as missing baseline per CR-10.
    public func loadRelayMetadata(scope: SwitchSyncScope) -> RelayTitleMetadata? {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        let url = relayMetadataURL(scope: scope)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(RelayTitleMetadata.self, from: data) else {
            return nil
        }
        // Validate scope key match to prevent cross-scope reads or tampering
        if let savedScope = decoded.scopeKey, savedScope != scope.scopeKey {
            return nil
        }
        return decoded
    }

    public func saveRelayMetadata(_ metadata: RelayTitleMetadata, scope: SwitchSyncScope) throws {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        var stamped = metadata
        stamped.deviceID = scope.deviceID
        stamped.titleID = scope.titleID
        stamped.scopeKey = scope.scopeKey
        let dir = relayDirectory(scope: scope)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try encoder.encode(stamped)
        try writeAtomic(data: data, to: relayMetadataURL(scope: scope))
    }

    /// Atomic read-modify-write transaction: loads latest `meta.json` under the shared lock, calls `mutate`, and persists.
    /// Observation updates touch only `lastSwitchHash`/`files`/`bytes`/`switchSaved` without clobbering `lastSyncedHash` or `lastLocalSyncedHash` (CR-17).
    @discardableResult
    public func updateRelayMetadata(
        scope: SwitchSyncScope,
        _ mutate: (inout RelayTitleMetadata) -> Void
    ) throws -> RelayTitleMetadata {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        let original = loadRelayMetadata(scope: scope)
        var current = original ?? RelayTitleMetadata(deviceID: scope.deviceID, titleID: scope.titleID, scopeKey: scope.scopeKey)
        mutate(&current)
        current.deviceID = scope.deviceID
        current.titleID = scope.titleID
        current.scopeKey = scope.scopeKey
        guard current != original else { return current }
        let dir = relayDirectory(scope: scope)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try encoder.encode(current)
        try writeAtomic(data: data, to: relayMetadataURL(scope: scope))
        return current
    }

    /// Convenience overload (default scope for single-slot direct sync or legacy callers).
    public func loadRelayMetadata(deviceID: String, titleID: String) -> RelayTitleMetadata? {
        loadRelayMetadata(scope: SwitchSyncScope(deviceID: deviceID, titleID: titleID))
    }

    /// Convenience overload (default scope).
    public func saveRelayMetadata(_ metadata: RelayTitleMetadata) throws {
        try saveRelayMetadata(metadata, scope: SwitchSyncScope(deviceID: metadata.deviceID, titleID: metadata.titleID))
    }

    // MARK: - Persistence

    private func load() throws {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        try loadLocked()
    }

    private func loadLocked() throws {
        guard fileManager.fileExists(atPath: registryFileURL.path) else {
            devices = [:]
            tombstones = [:]
            return
        }
        let data = try Data(contentsOf: registryFileURL)
        let decoded = try decoder.decode(RegistryFile.self, from: data)
        guard decoded.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
        var map: [String: SwitchDeviceRecord] = [:]
        for item in decoded.devices {
            map[item.deviceID.lowercased()] = item
        }
        devices = map
        var loadedTombs: [String: Date] = [:]
        if let rawTombs = decoded.tombstones {
            for (k, v) in rawTombs {
                loadedTombs[k.lowercased()] = SwitchDeviceManifestSync.normalizeTimestamp(v)
            }
        }
        tombstones = loadedTombs
    }

    private func saveLocked() throws {
        let sorted = devices.values.sorted { $0.deviceID < $1.deviceID }
        let file = RegistryFile(
            version: 1,
            devices: sorted,
            tombstones: tombstones.isEmpty ? nil : tombstones
        )
        let data = try encoder.encode(file)
        try writeAtomic(data: data, to: registryFileURL)
    }

    private func writeAtomic(data: Data, to destination: URL) throws {
        let tempURL = URL(fileURLWithPath: "\(destination.path).\(getpid()).\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlink(tempURL.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(tempURL.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func sanitizeID(_ raw: String, lowercased: Bool) -> String {
        let filtered = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        let value = filtered.isEmpty ? "unknown" : filtered
        return lowercased ? value.lowercased() : value.uppercased()
    }
}
