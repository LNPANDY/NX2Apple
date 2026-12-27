import Foundation

/// Summary of a paired Switch device displayed on iOS.
public struct SwitchDeviceSummary: Identifiable, Equatable, Sendable {
    public var id: String { deviceID }
    public var deviceID: String
    public var name: String
    public var model: String
    public var host: String?
    public var port: UInt16
    public var isOnline: Bool
    public var isPaused: Bool
    public var runningTitle: String
    public var linkKeyHex: String

    public init(
        deviceID: String,
        name: String,
        model: String,
        host: String?,
        port: UInt16 = 45872,
        isOnline: Bool,
        isPaused: Bool = false,
        runningTitle: String = "",
        linkKeyHex: String = ""
    ) {
        self.deviceID = deviceID
        self.name = name
        self.model = model
        self.host = host
        self.port = port
        self.isOnline = isOnline
        self.isPaused = isPaused
        self.runningTitle = runningTitle
        self.linkKeyHex = linkKeyHex
    }

    public var shortID: String {
        String(deviceID.suffix(4)).uppercased()
    }

    /// Masked sync key display keeping only the last 4 characters by default.
    public var maskedLinkKey: String {
        let trimmed = linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return "" }
        return "•••• •••• \(trimmed.suffix(4).uppercased())"
    }
}

/// Summary of an unpaired Switch discovered nearby on iOS.
public struct SwitchNearbySummary: Identifiable, Equatable, Sendable {
    public var id: String { deviceID }
    public var deviceID: String
    public var name: String
    public var model: String
    public var host: String
    public var port: UInt16

    public init(deviceID: String, name: String, model: String, host: String, port: UInt16 = 45872) {
        self.deviceID = deviceID
        self.name = name
        self.model = model
        self.host = host
        self.port = port
    }

    public var shortID: String {
        String(deviceID.suffix(4)).uppercased()
    }
}

/// Result of starting a WarpPoint v2 pairing request.
public enum SwitchPairingStartResult: Equatable, Sendable {
    case pending(requestID: String, pinCode: String, expiresInSec: UInt64 = 90)
    case busy
    case failed(String)
}

/// Result of polling WarpPoint pairing status.
public enum SwitchPairingPollResult: Equatable, Sendable {
    case pending
    case approved(deviceName: String)
    case rejected
    case expired
    case busy
    case failed(String)
}

/// Consistency label comparing a Switch save with local or iCloud saves.
public enum SwitchSaveConsistencyTag: String, Equatable, Sendable {
    case synced
    case switchNewer
    case localOrCloudNewer
    case conflict
    case noSave

    public var localizedLabel: String {
        switch self {
        case .synced: return ShellStrings.text("Latest")
        case .switchNewer: return ShellStrings.text("Latest")
        case .localOrCloudNewer: return ShellStrings.text("Older save")
        case .conflict: return ShellStrings.text("Conflict")
        case .noSave: return ShellStrings.text("No save")
        }
    }
}

/// Per-device Switch save status row shown on the game detail screen.
public struct SwitchGameRowState: Identifiable, Equatable, Sendable {
    public var id: String { deviceID }
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var isOnline: Bool
    public var isBusy: Bool
    public var isPaused: Bool
    public var runningTitle: String
    public var hasSwitchSave: Bool
    public var hasCloudSave: Bool
    public var switchHash: String?
    public var cloudHash: String?
    public var savedLabel: String?
    public var sizeLabel: String?
    public var consistency: SwitchSaveConsistencyTag
    public var hasCloudRelay: Bool
    public var cloudConfigInvalid: Bool
    public var cloudCorrupt: Bool
    public var isFromOfflineCache: Bool
    public var isFreshQuery: Bool
    public var authFailed: Bool
    public var errorMessage: String?
    /// R2-02: Used to freeze the full authorization snapshot before showing the confirmation sheet so lock verification never re-reads rows or disk.
    public var resolvedUID: String?
    public var slot: Int
    public var includeDevice: Bool
    public var localSavePath: String?
    public var localHash: String?
    public var cloudFilePath: String?
    public var cloudCorruptRawSHA256: String?
    public var backupsRootPath: String?

    public init(
        deviceID: String,
        deviceName: String,
        model: String,
        isOnline: Bool,
        isBusy: Bool,
        isPaused: Bool = false,
        runningTitle: String = "",
        hasSwitchSave: Bool,
        hasCloudSave: Bool = false,
        switchHash: String? = nil,
        cloudHash: String? = nil,
        savedLabel: String? = nil,
        sizeLabel: String? = nil,
        consistency: SwitchSaveConsistencyTag,
        hasCloudRelay: Bool,
        cloudConfigInvalid: Bool = false,
        cloudCorrupt: Bool = false,
        isFromOfflineCache: Bool = false,
        isFreshQuery: Bool? = nil,
        authFailed: Bool = false,
        errorMessage: String? = nil,
        resolvedUID: String? = nil,
        slot: Int = 1,
        includeDevice: Bool = true,
        localSavePath: String? = nil,
        localHash: String? = nil,
        cloudFilePath: String? = nil,
        cloudCorruptRawSHA256: String? = nil,
        backupsRootPath: String? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.isOnline = isOnline
        self.isBusy = isBusy
        self.isPaused = isPaused
        self.runningTitle = runningTitle
        self.hasSwitchSave = hasSwitchSave
        self.hasCloudSave = hasCloudSave
        self.switchHash = switchHash
        self.cloudHash = cloudHash
        self.savedLabel = savedLabel
        self.sizeLabel = sizeLabel
        self.consistency = consistency
        self.hasCloudRelay = hasCloudRelay
        self.cloudConfigInvalid = cloudConfigInvalid
        self.cloudCorrupt = cloudCorrupt
        self.isFromOfflineCache = isFromOfflineCache
        self.isFreshQuery = isFreshQuery ?? (isOnline && !isFromOfflineCache && !authFailed)
        self.authFailed = authFailed
        self.errorMessage = errorMessage
        self.resolvedUID = resolvedUID
        self.slot = max(1, slot)
        self.includeDevice = includeDevice
        self.localSavePath = localSavePath
        self.localHash = localHash
        self.cloudFilePath = cloudFilePath
        self.cloudCorruptRawSHA256 = cloudCorruptRawSHA256
        self.backupsRootPath = backupsRootPath
    }

    public var shortID: String {
        String(deviceID.suffix(4)).uppercased()
    }
}

/// R2-02: Immutable manual action request frozen before showing the iOS confirmation sheet and verified inside the save lock.
public struct SwitchManualActionRequest: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case directPullFromSwitch
        case directPushToSwitch
        case relaySwitchToCloud
        case relayCloudToSwitch
    }

    public var kind: Kind
    public var deviceID: String
    public var deviceName: String
    public var resolvedUID: String?
    public var slot: Int
    public var includeDevice: Bool
    public var localSavePath: String?
    public var cloudFilePath: String?
    public var backupsRootPath: String?
    public var expectedSwitchHash: String?
    public var expectedCloudHash: String?
    public var expectedCloudCorruptRawSHA256: String?
    public var expectedLocalHash: String?
    public var cloudWasCorrupt: Bool

    public init(
        kind: Kind,
        deviceID: String,
        deviceName: String,
        resolvedUID: String? = nil,
        slot: Int = 1,
        includeDevice: Bool = true,
        localSavePath: String? = nil,
        cloudFilePath: String? = nil,
        backupsRootPath: String? = nil,
        expectedSwitchHash: String? = nil,
        expectedCloudHash: String? = nil,
        expectedCloudCorruptRawSHA256: String? = nil,
        expectedLocalHash: String? = nil,
        cloudWasCorrupt: Bool = false
    ) {
        self.kind = kind
        self.deviceID = deviceID.lowercased()
        self.deviceName = deviceName
        self.resolvedUID = resolvedUID?.lowercased()
        self.slot = max(1, slot)
        self.includeDevice = includeDevice
        self.localSavePath = localSavePath
        self.cloudFilePath = cloudFilePath
        self.backupsRootPath = backupsRootPath
        self.expectedSwitchHash = expectedSwitchHash
        self.expectedCloudHash = expectedCloudHash
        self.expectedCloudCorruptRawSHA256 = expectedCloudCorruptRawSHA256
        self.expectedLocalHash = expectedLocalHash
        self.cloudWasCorrupt = cloudWasCorrupt
    }

    public static func freeze(kind: Kind, from row: SwitchGameRowState) -> SwitchManualActionRequest {
        SwitchManualActionRequest(
            kind: kind,
            deviceID: row.deviceID,
            deviceName: row.deviceName,
            resolvedUID: row.resolvedUID,
            slot: row.slot,
            includeDevice: row.includeDevice,
            localSavePath: row.localSavePath,
            cloudFilePath: row.cloudFilePath,
            backupsRootPath: row.backupsRootPath,
            expectedSwitchHash: row.switchHash,
            expectedCloudHash: row.cloudHash,
            expectedCloudCorruptRawSHA256: row.cloudCorruptRawSHA256,
            expectedLocalHash: row.localHash,
            cloudWasCorrupt: row.cloudCorrupt
        )
    }
}

/// Result of a Switch sync operation on iOS.
public enum SwitchSyncActionOutcome: Equatable, Sendable {
    case succeeded(String)
    case conflict(cloudHash: String?, switchHash: String?)
    case failed(String)
}
