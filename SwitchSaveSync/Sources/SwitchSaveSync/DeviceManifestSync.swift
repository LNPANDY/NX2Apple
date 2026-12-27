import CryptoKit
import Darwin
import Foundation

/// Shared identity and key config for a single Switch (must never include local runtime fields such as `lastHost` or `lastSeen`).
public struct SwitchSyncedDeviceEntry: Codable, Equatable, Sendable {
    public var deviceID: String
    public var name: String
    public var model: String
    public var linkKeyHex: String
    public var selectedUserID: String?
    public var selectedUserName: String?
    public var updatedAt: Date

    public init(
        deviceID: String,
        name: String,
        model: String = "Switch",
        linkKeyHex: String,
        selectedUserID: String? = nil,
        selectedUserName: String? = nil,
        updatedAt: Date
    ) {
        self.deviceID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.name = name
        self.model = model
        self.linkKeyHex = linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanUID = selectedUserID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.selectedUserID = (cleanUID?.isEmpty == false) ? cleanUID : nil
        let cleanUName = selectedUserName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.selectedUserName = (cleanUName?.isEmpty == false) ? cleanUName : nil
        self.updatedAt = updatedAt
    }

    public var isValid: Bool {
        deviceID.count == 16
            && DMSyncArchive.isLowerHexString(deviceID)
            && LinkKey(hex: linkKeyHex) != nil
    }
}

/// Cross-device deletion tombstone (prevents older clients from resurrecting removed devices).
public struct SwitchSyncedDeviceTombstone: Codable, Equatable, Sendable {
    public var deviceID: String
    public var deletedAt: Date

    public init(deviceID: String, deletedAt: Date) {
        self.deviceID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.deletedAt = deletedAt
    }

    public var isValid: Bool {
        deviceID.count == 16 && DMSyncArchive.isLowerHexString(deviceID)
    }
}

/// Versioned Switch pairing manifest shared between iCloud sync and Mac-to-iOS install seeding.
public struct SwitchSyncedDeviceManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    /// Device manifest in the cloud saves folder. The legacy name is read during migration.
    public static let cloudFileName = "nxsync-devices.json"
    public static let legacyCloudFileName = ".nxsync-devices.json"
    /// Seed file pushed by Mac into the iOS app container `Documents/` during install/update, never touching `Documents/games/`.
    public static let iosSeedFileName = ".nxsync-seed.json"
    public static let iosSeedRelativePath = "Documents/.nxsync-seed.json"

    public var schemaVersion: Int
    public var devices: [SwitchSyncedDeviceEntry]
    public var tombstones: [SwitchSyncedDeviceTombstone]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        devices: [SwitchSyncedDeviceEntry] = [],
        tombstones: [SwitchSyncedDeviceTombstone] = []
    ) {
        self.schemaVersion = schemaVersion
        self.devices = devices.sorted { $0.deviceID < $1.deviceID }
        self.tombstones = tombstones.sorted { $0.deviceID < $1.deviceID }
    }

    public var isEmpty: Bool {
        devices.isEmpty && tombstones.isEmpty
    }

    public static func cloudFileURL(in cloudFolder: URL) -> URL {
        cloudFolder.appendingPathComponent(cloudFileName, isDirectory: false)
    }

    public static func legacyCloudFileURL(in cloudFolder: URL) -> URL {
        cloudFolder.appendingPathComponent(legacyCloudFileName, isDirectory: false)
    }

    public static func iosSeedURL(in documentsRoot: URL) -> URL {
        documentsRoot.appendingPathComponent(iosSeedFileName, isDirectory: false)
    }
}

/// Deterministic bidirectional LWW + tombstone merge result.
public struct SwitchDeviceManifestMergeOutcome: Equatable, Sendable {
    public var mergedRecords: [SwitchDeviceRecord]
    public var mergedTombstones: [String: Date]
    public var mergedManifest: SwitchSyncedDeviceManifest
    public var localChanged: Bool
    public var remoteNeedsWrite: Bool
    public var addedDeviceIDs: [String]
    public var removedDeviceIDs: [String]
    public var updatedDeviceIDs: [String]
    public var credentialOrUserChanged: Bool

    public init(
        mergedRecords: [SwitchDeviceRecord],
        mergedTombstones: [String: Date],
        mergedManifest: SwitchSyncedDeviceManifest,
        localChanged: Bool,
        remoteNeedsWrite: Bool,
        addedDeviceIDs: [String],
        removedDeviceIDs: [String],
        updatedDeviceIDs: [String],
        credentialOrUserChanged: Bool
    ) {
        self.mergedRecords = mergedRecords
        self.mergedTombstones = mergedTombstones
        self.mergedManifest = mergedManifest
        self.localChanged = localChanged
        self.remoteNeedsWrite = remoteNeedsWrite
        self.addedDeviceIDs = addedDeviceIDs
        self.removedDeviceIDs = removedDeviceIDs
        self.updatedDeviceIDs = updatedDeviceIDs
        self.credentialOrUserChanged = credentialOrUserChanged
    }
}

public struct SwitchDeviceCloudManifestObservation: Equatable, Sendable {
    public let currentSHA256: String?
    public let legacySHA256: String?
}

/// Result of reconciling a local registry with a cloud folder.
public enum SwitchDeviceCloudSyncResult: Equatable, Sendable {
    case synced(outcome: SwitchDeviceManifestMergeOutcome, writtenCloudSHA256: String?, observed: SwitchDeviceCloudManifestObservation)
    case deferredPlaceholder(reason: String)
    case corruptRemote(reason: String)
    case unreadable(reason: String)
}

/// Result of importing the seed file pushed by Mac into the iOS container.
public enum SwitchDeviceSeedImportResult: Equatable, Sendable {
    case absent
    case imported(outcome: SwitchDeviceManifestMergeOutcome)
    case corrupt(reason: String)
    case unreadable(reason: String)
}

/// Deterministic merge and coordinated I/O engine for cross-device Switch pairing manifests.
public enum SwitchDeviceManifestSync {
    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    /// Truncates to whole seconds to match ISO-8601 encoding and avoid millisecond drift causing redundant writes.
    public static func normalizeTimestamp(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
    }

    /// Encodes the manifest canonically and computes its SHA-256 digest for echo suppression without logging plaintext keys.
    public static func encodeManifest(_ manifest: SwitchSyncedDeviceManifest) throws -> (data: Data, sha256: String) {
        let normalized = SwitchSyncedDeviceManifest(
            schemaVersion: manifest.schemaVersion,
            devices: manifest.devices.filter(\.isValid).map { entry in
                var copy = entry
                copy.updatedAt = normalizeTimestamp(entry.updatedAt)
                return copy
            },
            tombstones: manifest.tombstones.filter(\.isValid).map { tomb in
                SwitchSyncedDeviceTombstone(deviceID: tomb.deviceID, deletedAt: normalizeTimestamp(tomb.deletedAt))
            }
        )
        let data = try makeEncoder().encode(normalized)
        return (data, sha256Hex(of: data))
    }

    public static func decodeManifest(_ data: Data) throws -> SwitchSyncedDeviceManifest {
        let decoded = try makeDecoder().decode(SwitchSyncedDeviceManifest.self, from: data)
        guard decoded.schemaVersion == SwitchSyncedDeviceManifest.currentSchemaVersion else {
            throw SwitchSyncError.protocolError("Unsupported Switch device manifest schemaVersion \(decoded.schemaVersion).")
        }
        guard decoded.devices.allSatisfy(\.isValid), decoded.tombstones.allSatisfy(\.isValid) else {
            throw SwitchSyncError.protocolError("Invalid device or tombstone in Switch manifest.")
        }
        return decoded
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Converts a local record into a redacted cross-device entry containing identity, name, model, key, selected user, and updatedAt (no IP/port/online state).
    public static func syncedEntry(from record: SwitchDeviceRecord) -> SwitchSyncedDeviceEntry {
        SwitchSyncedDeviceEntry(
            deviceID: record.deviceID,
            name: record.deviceName,
            model: record.model,
            linkKeyHex: record.linkKeyHex,
            selectedUserID: record.preferredUserUID,
            selectedUserName: record.preferredUserName,
            // Observations and repeated exports can leave a legacy record on disk for years.
            updatedAt: normalizeTimestamp(record.updatedAt ?? Date(timeIntervalSince1970: 1))
        )
    }

    static func cloudMergeSource(
        current: SwitchSyncedDeviceManifest?,
        legacy: SwitchSyncedDeviceManifest?,
        localTombstones: [String: Date]
    ) -> SwitchSyncedDeviceManifest? {
        guard let legacy else { return current }

        // A legacy update can migrate a device only if the authoritative state has no deletion for it.
        let deletedIDs = Set(localTombstones.keys.map { $0.lowercased() }).union(
            (current?.tombstones ?? []).filter(\.isValid).map { $0.deviceID.lowercased() }
        )
        return SwitchSyncedDeviceManifest(
            devices: (current?.devices ?? []) + legacy.devices.filter { !deletedIDs.contains($0.deviceID.lowercased()) },
            tombstones: (current?.tombstones ?? []) + legacy.tombstones
        )
    }

    private static func isNewer(_ candidate: SwitchSyncedDeviceEntry, than other: SwitchSyncedDeviceEntry) -> Bool {
        if candidate.updatedAt != other.updatedAt { return candidate.updatedAt > other.updatedAt }
        let candidateScore = (candidate.selectedUserID != nil ? 2 : 0) + (candidate.selectedUserName != nil ? 1 : 0)
        let otherScore = (other.selectedUserID != nil ? 2 : 0) + (other.selectedUserName != nil ? 1 : 0)
        if candidateScore != otherScore { return candidateScore > otherScore }
        return (candidate.linkKeyHex, candidate.name, candidate.model, candidate.selectedUserID ?? "", candidate.selectedUserName ?? "")
            > (other.linkKeyHex, other.name, other.model, other.selectedUserID ?? "", other.selectedUserName ?? "")
    }

    /// Deterministic per-device bidirectional merge (LWW + tombstone):
    /// - Merges per `deviceID` instead of blindly overwriting the whole manifest.
    /// - Preserves local runtime fields (`lastHost`, `lastPort`, `lastSeen`, `lastGeneration`) from remote overwrites.
    /// - Legacy records without `updatedAt` share the same historical timestamp across merges and exports.
    public static func merge(
        localRecords: [SwitchDeviceRecord],
        localTombstones: [String: Date],
        remote: SwitchSyncedDeviceManifest?,
        now _: Date = Date()
    ) -> SwitchDeviceManifestMergeOutcome {
        var localByID: [String: SwitchDeviceRecord] = [:]
        for rec in localRecords {
            localByID[rec.deviceID.lowercased()] = rec
        }
        var localTombs: [String: Date] = [:]
        for (id, date) in localTombstones {
            let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard lower.count == 16, DMSyncArchive.isLowerHexString(lower) else { continue }
            localTombs[lower] = normalizeTimestamp(date)
        }

        var remoteByID: [String: SwitchSyncedDeviceEntry] = [:]
        var remoteTombs: [String: Date] = [:]
        if let remote {
            for entry in remote.devices where entry.isValid {
                let lower = entry.deviceID.lowercased()
                var copy = entry
                copy.updatedAt = normalizeTimestamp(entry.updatedAt)
                if let existing = remoteByID[lower], !isNewer(copy, than: existing) { continue }
                remoteByID[lower] = copy
            }
            for tomb in remote.tombstones where tomb.isValid {
                let lower = tomb.deviceID.lowercased()
                let ts = normalizeTimestamp(tomb.deletedAt)
                if let existing = remoteTombs[lower], existing >= ts { continue }
                remoteTombs[lower] = ts
            }
        }

        var allIDs = Set<String>()
        allIDs.formUnion(localByID.keys)
        allIDs.formUnion(localTombs.keys)
        allIDs.formUnion(remoteByID.keys)
        allIDs.formUnion(remoteTombs.keys)

        var mergedRecords: [SwitchDeviceRecord] = []
        var mergedTombstones: [String: Date] = [:]
        var mergedManifestDevices: [SwitchSyncedDeviceEntry] = []
        var addedIDs: [String] = []
        var removedIDs: [String] = []
        var updatedIDs: [String] = []
        var localChanged = false
        var credentialOrUserChanged = false

        for id in allIDs.sorted() {
            let localRec = localByID[id]
            let remoteEntry = remoteByID[id]
            let localTomb = localTombs[id]
            let remoteTomb = remoteTombs[id]

            let effectiveDeletedAt: Date? = {
                switch (localTomb, remoteTomb) {
                case (let l?, let r?): return max(l, r)
                case (let l?, nil): return l
                case (nil, let r?): return r
                case (nil, nil): return nil
                }
            }()

            let winningEntry: SwitchSyncedDeviceEntry? = {
                switch (localRec.map { syncedEntry(from: $0) }, remoteEntry) {
                case (let l?, let r?):
                    return isNewer(r, than: l) ? r : l
                case (let local, let remote):
                    return local ?? remote
                }
            }()

            // Tombstone wins when its timestamp is >= the live entry updatedAt
            if let deletedAt = effectiveDeletedAt,
               winningEntry == nil || deletedAt >= winningEntry!.updatedAt {
                mergedTombstones[id] = deletedAt
                if localRec != nil {
                    removedIDs.append(id)
                    localChanged = true
                    credentialOrUserChanged = true
                }
                if localTomb != deletedAt {
                    localChanged = true
                }
                continue
            }

            guard let chosen = winningEntry, chosen.isValid else { continue }
            mergedManifestDevices.append(chosen)

            if let existingLocal = localRec {
                // Keep local runtime fields (lastHost / lastPort / lastSeen / lastGeneration) intact
                var updated = existingLocal
                let keyChanged = updated.linkKeyHex.lowercased() != chosen.linkKeyHex.lowercased()
                let uidChanged = (updated.preferredUserUID?.lowercased() ?? "") != (chosen.selectedUserID?.lowercased() ?? "")
                let fieldsChanged = keyChanged
                    || uidChanged
                    || updated.deviceName != chosen.name
                    || updated.model != chosen.model
                    || updated.preferredUserName != chosen.selectedUserName
                    || normalizeTimestamp(updated.updatedAt ?? Date(timeIntervalSince1970: 0)) != chosen.updatedAt
                    || existingLocal.updatedAt == nil

                updated.deviceName = chosen.name
                updated.model = chosen.model
                updated.linkKeyHex = chosen.linkKeyHex
                updated.preferredUserUID = chosen.selectedUserID
                updated.preferredUserName = chosen.selectedUserName
                updated.updatedAt = chosen.updatedAt
                mergedRecords.append(updated)

                if fieldsChanged || localTomb != nil {
                    localChanged = true
                    if keyChanged || uidChanged {
                        credentialOrUserChanged = true
                    }
                    if fieldsChanged {
                        updatedIDs.append(id)
                    }
                }
            } else {
                let imported = SwitchDeviceRecord(
                    deviceID: chosen.deviceID,
                    deviceName: chosen.name,
                    model: chosen.model,
                    linkKeyHex: chosen.linkKeyHex,
                    lastHost: nil,
                    lastPort: NXSyncConstants.defaultTCPPort,
                    lastSeen: nil,
                    lastGeneration: 0,
                    preferredUserUID: chosen.selectedUserID,
                    preferredUserName: chosen.selectedUserName,
                    updatedAt: chosen.updatedAt
                )
                mergedRecords.append(imported)
                addedIDs.append(id)
                localChanged = true
            }
        }

        let mergedManifest = SwitchSyncedDeviceManifest(
            schemaVersion: SwitchSyncedDeviceManifest.currentSchemaVersion,
            devices: mergedManifestDevices,
            tombstones: mergedTombstones.map { SwitchSyncedDeviceTombstone(deviceID: $0.key, deletedAt: $0.value) }
        )

        let normalizedRemote = remote.map {
            SwitchSyncedDeviceManifest(
                schemaVersion: $0.schemaVersion,
                devices: $0.devices.filter(\.isValid).map { e in
                    var c = e
                    c.updatedAt = normalizeTimestamp(e.updatedAt)
                    return c
                },
                tombstones: $0.tombstones.filter(\.isValid).map { t in
                    SwitchSyncedDeviceTombstone(deviceID: t.deviceID, deletedAt: normalizeTimestamp(t.deletedAt))
                }
            )
        }
        let remoteNeedsWrite: Bool = {
            if mergedManifest.isEmpty && normalizedRemote == nil {
                return false
            }
            return normalizedRemote != mergedManifest
        }()

        return SwitchDeviceManifestMergeOutcome(
            mergedRecords: mergedRecords.sorted { $0.deviceID < $1.deviceID },
            mergedTombstones: mergedTombstones,
            mergedManifest: mergedManifest,
            localChanged: localChanged,
            remoteNeedsWrite: remoteNeedsWrite,
            addedDeviceIDs: addedIDs,
            removedDeviceIDs: removedIDs,
            updatedDeviceIDs: updatedIDs,
            credentialOrUserChanged: credentialOrUserChanged
        )
    }

    /// Consumes `Documents/.nxsync-seed.json` pushed during Mac-to-iOS install/update using the same LWW + tombstone merge.
    public static func importSeedFile(
        at seedURL: URL,
        into registry: SwitchDeviceRegistry,
        removeOnSuccess: Bool = true,
        now: Date = Date(),
        fileManager fm: FileManager = .default
    ) -> SwitchDeviceSeedImportResult {
        guard fm.fileExists(atPath: seedURL.path) else { return .absent }
        let data: Data
        do {
            data = try Data(contentsOf: seedURL)
        } catch {
            return .unreadable(reason: "Could not read Switch seed file: \(error.localizedDescription)")
        }
        guard !data.isEmpty else {
            return .corrupt(reason: "Switch seed file is empty.")
        }
        let manifest: SwitchSyncedDeviceManifest
        do {
            manifest = try decodeManifest(data)
        } catch {
            return .corrupt(reason: "Switch seed file JSON is corrupted or unsupported.")
        }

        do {
            let outcome = try registry.applySyncedManifest(manifest, now: now)
            if removeOnSuccess {
                try? fm.removeItem(at: seedURL)
            }
            return .imported(outcome: outcome)
        } catch {
            return .unreadable(reason: "Could not apply Switch seed file to local registry: \(error.localizedDescription)")
        }
    }
}
