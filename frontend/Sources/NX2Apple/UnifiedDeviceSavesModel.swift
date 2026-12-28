import Foundation
import NXCore
import NXLauncher
import NXModel
import SwitchSaveSync

/// PLAN-06: "Fix in Settings" navigation request passed from `SavesView` / `LaunchOptionsView` to `LauncherView` (`Settings > Library`).
struct SwitchRepairRequest: Equatable, Identifiable, Sendable {
    let deviceID: String
    let reason: SwitchAuthFailureReason

    var id: String { deviceID.lowercased() }
}

/// Semantic tone for the status pill on the right of each unified device row.
enum DeviceStatusTone: Equatable {
    case neutral
    case ready
    case info
    case warning
    case error
}

/// Dropdown action item on the right of each unified device row.
struct DeviceActionMenuItem: Identifiable, Equatable {
    let value: String
    let label: String
    let disabled: Bool
    let destructive: Bool
    let dividerBefore: Bool

    var id: String { value }
}

/// Inline issue banner beneath a row (strictly two types, auth failure above conflict).
enum DeviceInlineException: Equatable {
    case authFailed(deviceID: String, reason: SwitchAuthFailureReason, message: String)
    case conflict(
        deviceID: String,
        switchTimeText: String,
        cloudTimeText: String,
        canUseSwitch: Bool,
        canUseCloud: Bool
    )
}

/// Global latest-save baseline compared directly by every device row to display intuitive status pills.
struct LatestSaveReference: Equatable {
    let hash: String?
    let savedAt: Date?

    func matches(hash candidate: String?) -> Bool {
        guard let latest = hash, !latest.isEmpty,
              let candidate, !candidate.isEmpty else { return false }
        return latest.caseInsensitiveCompare(candidate) == .orderedSame
    }

    static func compute(
        macHash: String?,
        macSaved: Date?,
        cloudState: SwitchCloudState,
        switchRows: [SwitchGameDeviceStatus],
        macCloudRelation: MacCloudRelation? = nil
    ) -> LatestSaveReference {
        struct Candidate {
            let hash: String
            let savedAt: Date?
            let isCloud: Bool
            let isMac: Bool
        }

        var candidates: [Candidate] = []
        if let macHash, !macHash.isEmpty {
            let effectiveMacHash: String = {
                if case .valid(let raw, let canonical, _, _, _, _) = cloudState,
                   raw.caseInsensitiveCompare(macHash) == .orderedSame {
                    return canonical
                }
                return macHash
            }()
            candidates.append(Candidate(hash: effectiveMacHash, savedAt: macSaved, isCloud: false, isMac: true))
        }
        if case .valid(_, let canonical, let saved, _, _, _) = cloudState, !canonical.isEmpty {
            candidates.append(Candidate(hash: canonical, savedAt: saved, isCloud: true, isMac: false))
        }
        for row in switchRows where row.isOnline && row.isFreshQuery && !row.authFailed && !row.isFromOfflineCache {
            if let sh = row.switchHash, !sh.isEmpty {
                candidates.append(Candidate(hash: sh, savedAt: row.switchSaved, isCloud: false, isMac: false))
            }
        }

        guard let first = candidates.first else {
            return LatestSaveReference(hash: nil, savedAt: nil)
        }

        let uniqueHashes = Set(candidates.map { $0.hash.lowercased() })
        func validDate(_ date: Date?) -> Date? {
            guard let date, date.timeIntervalSince1970 > 0 else { return nil }
            return date
        }
        if uniqueHashes.count == 1 {
            // B11: When content hashes match, prefer a non-zero logical save time from Mac/Cloud
            // so the Switch container commit timestamp does not make identical iPhone saves look older.
            let reliableDates = candidates.filter { $0.isMac || $0.isCloud }.compactMap { validDate($0.savedAt) }
            let chosenDate = reliableDates.min() ?? candidates.compactMap { validDate($0.savedAt) }.min()
            return LatestSaveReference(hash: first.hash, savedAt: chosenDate)
        }

        // 1. Prefer the newer hash when a clear single-side newer relation exists (Switch HOS saves may lack POSIX mtime).
        if let swNewer = switchRows.first(where: { $0.isOnline && $0.isFreshQuery && !$0.authFailed && $0.consistency == .switchNewer }),
           let sh = swNewer.switchHash, !sh.isEmpty {
            let reliableForHash = candidates.filter { $0.hash.lowercased() == sh.lowercased() && ($0.isMac || $0.isCloud) }.compactMap { validDate($0.savedAt) }.min()
            return LatestSaveReference(hash: sh, savedAt: reliableForHash ?? validDate(swNewer.switchSaved))
        }
        if macCloudRelation == .macNewer, let mac = candidates.first(where: \.isMac) {
            return LatestSaveReference(hash: mac.hash, savedAt: validDate(mac.savedAt))
        }
        if macCloudRelation == .cloudNewer, let cloud = candidates.first(where: \.isCloud) {
            return LatestSaveReference(hash: cloud.hash, savedAt: validDate(cloud.savedAt))
        }
        if let localNewer = switchRows.first(where: { $0.isOnline && $0.isFreshQuery && !$0.authFailed && $0.consistency == .localNewer }) {
            if let cloud = candidates.first(where: \.isCloud), localNewer.hasCloudSave {
                return LatestSaveReference(hash: cloud.hash, savedAt: validDate(cloud.savedAt))
            }
            if let mac = candidates.first(where: \.isMac) {
                return LatestSaveReference(hash: mac.hash, savedAt: validDate(mac.savedAt))
            }
        }

        // 2. Otherwise compare timestamps only when every candidate has a valid non-zero timestamp;
        // never auto-pick when any candidate time is unknown (<= 1970-01-01 or nil).
        let hasUnknownTime = candidates.contains { validDate($0.savedAt) == nil }
        if hasUnknownTime {
            return LatestSaveReference(hash: nil, savedAt: nil)
        }
        if let newest = candidates.compactMap({ c -> (Candidate, Date)? in
            guard let dt = validDate(c.savedAt) else { return nil }
            return (c, dt)
        }).max(by: { $0.1 < $1.1 }) {
            return LatestSaveReference(hash: newest.0.hash, savedAt: newest.1)
        }

        return LatestSaveReference(hash: nil, savedAt: nil)
    }
}

/// PLAN-02: Display model for the read-only Row 1 baseline "This Mac" (no action menu).
struct MacBaselinePresentation: Equatable {
    let title: String
    let subtitle: String
    let pillText: String
    let pillTone: DeviceStatusTone
    let dotTone: DeviceStatusTone
    let hasUnresolvedMacCloudConflict: Bool
}

/// Row display model for a single Apple device.
struct AppleDeviceRowPresentation: Equatable {
    let deviceID: String
    let title: String
    let subtitle: String
    let symbolName: String
    let dotTone: DeviceStatusTone
    let isReading: Bool
    let pillText: String
    let pillTone: DeviceStatusTone
    let menuItems: [DeviceActionMenuItem]
    let accessibilitySummary: String
}

/// Row display model for a single Nintendo Switch.
struct SwitchDeviceRowPresentation: Equatable {
    let deviceID: String
    let title: String
    let subtitle: String
    let dotTone: DeviceStatusTone
    let isBusy: Bool
    let pillText: String
    let pillTone: DeviceStatusTone
    let menuItems: [DeviceActionMenuItem]
    let inlineException: DeviceInlineException?
    let accessibilitySummary: String
}

/// PLAN-04 + CODE-01: Immutable pre-overwrite confirmation object mounted on the stable root of `SavesView` / `LaunchOptionsView`.
struct DeviceSavePendingConfirmation: Identifiable, Equatable {
    enum Kind: Equatable {
        case appleToMac(
            deviceID: String,
            deviceName: String,
            bundleID: String,
            macSavePath: String,
            macSourcePath: String,
            expectedMacHash: String?,
            expectedDeviceBase: String,
            expectedDeviceManifest: [SaveTransfer.FileManifestEntry],
            expectedDeviceNewest: Date?,
            expectedDeviceFolders: [String],
            expectedDeviceContentDigest: String?
        )
        case macToApple(
            deviceID: String,
            deviceName: String,
            bundleID: String,
            macSavePath: String,
            macSourcePath: String,
            expectedMacHash: String?,
            expectedDeviceBase: String,
            expectedDeviceManifest: [SaveTransfer.FileManifestEntry],
            expectedDeviceNewest: Date?,
            expectedDeviceFolders: [String],
            expectedDeviceContentDigest: String?
        )
        case switchDirectPull(
            deviceName: String,
            localSave: URL,
            cloudFile: URL?,
            authorization: SwitchManualWriteAuthorization
        )
        case switchDirectPush(
            deviceName: String,
            localSave: URL,
            cloudFile: URL?,
            authorization: SwitchManualWriteAuthorization
        )
        case switchRelay(
            deviceName: String,
            localSave: URL,
            cloudFolder: URL,
            resolution: SwitchSyncConflictResolution?,
            authorization: SwitchManualWriteAuthorization
        )
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let sourceLabel: String
    let sourceTimeText: String
    let targetLabel: String
    let targetTimeText: String
    let backupPathText: String
    let extraNotice: String?
    let confirmTitle: String
    let destructive: Bool
}

/// Pure view model and state decision hub for the unified fixed-height device list.
enum UnifiedDeviceSavesPresentation {
    enum SwitchPrimaryAction: Equatable {
        case none
        case authFailed
        case synced
        case noSave
        case syncWithCloud
        case conflict(hasSwitchSave: Bool, hasCloudSave: Bool)
        case directTransfer(canPull: Bool, canPush: Bool)
    }

    enum DeviceRowItem: Identifiable, Equatable {
        case apple(SavesModel.AppleRowState)
        case nintendoSwitch(SwitchGameDeviceStatus)

        var id: String {
            switch self {
            case .apple(let row): return "apple:\(row.device.id)"
            case .nintendoSwitch(let row): return "switch:\(row.deviceID.lowercased())"
            }
        }
    }

    static func mergeRows(
        appleRows: [SavesModel.AppleRowState],
        switchRows: [SwitchGameDeviceStatus]
    ) -> [DeviceRowItem] {
        appleRows.map(DeviceRowItem.apple) + switchRows.map(DeviceRowItem.nintendoSwitch)
    }

    /// Compatibility helper for legacy callers and tests.
    static func mergeRows(
        appleDevices: [AppleDevice],
        switchRows: [SwitchGameDeviceStatus]
    ) -> [DeviceRowItem] {
        let rows = appleDevices.map {
            SavesModel.AppleRowState(
                device: $0,
                status: $0.reachable ? .queued : .offline
            )
        }
        return mergeRows(appleRows: rows, switchRows: switchRows)
    }

    /// PLAN-01 empty-state guarantee: always shows the Devices card (with "This Mac" and global refresh) even with zero external devices.
    static func shouldDisplayCard(
        appleDevices: [AppleDevice],
        switchRows: [SwitchGameDeviceStatus],
        isReadingApple: Bool,
        showWhenEmpty: Bool
    ) -> Bool {
        true
    }

    static func appleSymbol(for model: String) -> String {
        model.lowercased().contains("ipad") ? "ipad" : "iphone"
    }

    /// Legacy helper distinguishing auth failures, cloud on/off, and dual-change rules.
    static func switchAction(for row: SwitchGameDeviceStatus, hasCloudFolder: Bool) -> SwitchPrimaryAction {
        if row.authFailed {
            return .authFailed
        }
        let canTalk = row.isOnline && row.isFreshQuery && !row.isFromOfflineCache && !row.isGameBusy && !row.isPaused && (row.errorMessage ?? "").isEmpty
        if hasCloudFolder {
            switch row.cloudState {
            case .corrupt:
                return .conflict(hasSwitchSave: row.hasSwitchSave, hasCloudSave: false)
            case .placeholder, .unreadable, .configInvalid:
                return .none
            case .disabled, .absent, .valid:
                break
            }
            switch row.consistency {
            case .conflict:
                return .conflict(hasSwitchSave: row.hasSwitchSave, hasCloudSave: row.hasCloudSave)
            case .switchNewer, .localNewer:
                return .syncWithCloud
            case .synced:
                return .synced
            case .noSave:
                return .noSave
            }
        }
        return .directTransfer(canPull: canTalk && row.hasSwitchSave, canPush: canTalk)
    }

    // MARK: - PLAN-02 + R2-06: Row 1 "This Mac" baseline (shares SwitchSyncBridge.evaluateMacCloudRelation with auto-sync pause guard)

    static func macBaseline(
        localHash: String?,
        localSaved: Date?,
        baseHash: String?,
        cloudState: SwitchCloudState,
        hasPendingPullJournal: Bool,
        latestReference: LatestSaveReference? = nil,
        loc: Localizer,
        dateText: (Date) -> String
    ) -> MacBaselinePresentation {
        let localTime = localSaved.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }.map { String(format: loc.t("saves.saved"), dateText($0)) }
        let hasLocal = !(localHash ?? "").isEmpty
        let localPart = hasLocal ? (localTime ?? loc.t("switchSync.hasSave")) : loc.t("saves.none")

        let relation = SwitchSyncBridge.evaluateMacCloudRelation(
            localHash: localHash,
            baseHash: baseHash,
            cloudState: cloudState,
            hasPendingPullJournal: hasPendingPullJournal
        )
        let pauses = relation.pausesSwitchAutoWrite

        let canonicalLocalHash: String? = {
            guard let localHash, !localHash.isEmpty else { return nil }
            if case .valid(let raw, let canonical, _, _, _, _) = cloudState,
               raw.caseInsensitiveCompare(localHash) == .orderedSame {
                return canonical
            }
            return localHash
        }()
        let effectiveLatest = latestReference ?? LatestSaveReference.compute(
            macHash: localHash,
            macSaved: localSaved,
            cloudState: cloudState,
            switchRows: [],
            macCloudRelation: relation
        )
        let matchesLatest = hasLocal && effectiveLatest.matches(hash: canonicalLocalHash)

        switch relation {
        case .pendingPullJournal:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: "\(localPart) · \(loc.t("cloud.sync.pendingPull"))",
                pillText: loc.t("saves.status.pending"),
                pillTone: .warning,
                dotTone: .warning,
                hasUnresolvedMacCloudConflict: pauses
            )
        case .disabled:
            let pill: String
            let tone: DeviceStatusTone
            if !hasLocal {
                pill = loc.t("saves.none"); tone = .neutral
            } else if matchesLatest {
                pill = loc.t("saves.tag.latest"); tone = .ready
            } else if effectiveLatest.hash == nil {
                pill = loc.t("saves.status.timeUnknown"); tone = .neutral
            } else {
                pill = loc.t("saves.tag.older"); tone = .warning
            }
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: "\(localPart) · \(loc.t("saves.macCloudOff"))",
                pillText: pill,
                pillTone: tone,
                dotTone: hasLocal ? .ready : .neutral,
                hasUnresolvedMacCloudConflict: false
            )
        case .configInvalid:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: "\(localPart) · \(loc.t("saves.macCloudInvalid"))",
                pillText: loc.t("saves.status.configInvalid"),
                pillTone: .warning,
                dotTone: .warning,
                hasUnresolvedMacCloudConflict: false
            )
        case .placeholder:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: "\(localPart) · \(loc.t("saves.macCloudPlaceholder"))",
                pillText: loc.t("saves.status.downloading"),
                pillTone: .info,
                dotTone: .warning,
                hasUnresolvedMacCloudConflict: false
            )
        case .unreadable:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: "\(localPart) · \(loc.t("saves.macCloudUnreadable"))",
                pillText: loc.t("saves.status.unreadable"),
                pillTone: .error,
                dotTone: .error,
                hasUnresolvedMacCloudConflict: false
            )
        case .corrupt:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: "\(localPart) · \(loc.t("saves.macCloudCorrupt"))",
                pillText: loc.t("saves.tag.conflict"),
                pillTone: .error,
                dotTone: .error,
                hasUnresolvedMacCloudConflict: pauses
            )
        case .bothEmpty:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: localPart,
                pillText: loc.t("saves.none"),
                pillTone: .neutral,
                dotTone: .neutral,
                hasUnresolvedMacCloudConflict: false
            )
        case .onlyLocal, .inStep, .macNewer, .cloudNewer:
            let pill: String
            let tone: DeviceStatusTone
            if !hasLocal {
                pill = loc.t("saves.none"); tone = .neutral
            } else if matchesLatest {
                pill = loc.t("saves.tag.latest"); tone = .ready
            } else if effectiveLatest.hash == nil {
                pill = loc.t("saves.status.timeUnknown"); tone = .neutral
            } else {
                pill = loc.t("saves.tag.older"); tone = .warning
            }
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: localPart,
                pillText: pill,
                pillTone: tone,
                dotTone: hasLocal ? .ready : .neutral,
                hasUnresolvedMacCloudConflict: false
            )
        case .onlyCloud:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: localPart,
                pillText: loc.t("saves.none"),
                pillTone: .neutral,
                dotTone: .neutral,
                hasUnresolvedMacCloudConflict: false
            )
        case .conflict:
            return MacBaselinePresentation(
                title: loc.t("saves.thisMac"),
                subtitle: localPart,
                pillText: loc.t("saves.tag.conflict"),
                pillTone: .warning,
                dotTone: .warning,
                hasUnresolvedMacCloudConflict: pauses
            )
        }
    }

    // MARK: - PLAN-03 + PLAN-05: Apple device row display

    static func appleRowPresentation(
        row: SavesModel.AppleRowState,
        macSave: SaveTransfer.Contents,
        latestSavedAt: Date? = nil,
        engineManaged: Bool,
        busy: Bool,
        hasBackups: Bool,
        duplicateName: Bool,
        loc: Localizer,
        dateText: (Date) -> String
    ) -> AppleDeviceRowPresentation {
        let dev = row.device
        let shortID = String(dev.id.suffix(4)).uppercased()
        let title = duplicateName ? "\(dev.name) #\(shortID)" : dev.name
        let symbol = appleSymbol(for: dev.model)
        let hasMacSave = !macSave.folders.isEmpty

        var subtitle: String
        var dotTone: DeviceStatusTone = dev.reachable ? .ready : .neutral
        var isReading = false
        var pillText: String
        var pillTone: DeviceStatusTone = .neutral
        var canSendToDevice = false
        var canPullToMac = false

        switch row.status {
        case .idle:
            dotTone = dev.reachable ? .ready : .neutral
            if let cached = row.cachedContents, let dt = cached.newest, dt.timeIntervalSince1970 > 0 {
                subtitle = String(format: loc.t("saves.saved"), dateText(dt))
            } else {
                subtitle = loc.t("saves.status.queuedDetail")
            }
            pillText = dev.reachable ? loc.t("saves.status.queued") : loc.t("switchSync.offlineShort")
            pillTone = .neutral
        case .queued:
            isReading = true
            subtitle = loc.t("saves.status.queuedDetail")
            pillText = loc.t("saves.status.queued")
            pillTone = .neutral
        case .reading:
            isReading = true
            subtitle = String(format: loc.t("saves.reading"), dev.name)
            pillText = loc.t("saves.status.reading")
            pillTone = .info
        case .offline:
            dotTone = .neutral
            if let cached = row.cachedContents, let dt = cached.newest, dt.timeIntervalSince1970 > 0 {
                subtitle = "\(loc.t("dev.notConnected")) · \(String(format: loc.t("saves.saved"), dateText(dt)))"
            } else {
                subtitle = loc.t("dev.notConnected")
            }
            pillText = loc.t("switchSync.offlineShort")
            pillTone = .neutral
        case .notInstalled:
            dotTone = .ready
            subtitle = String(format: loc.t("saves.notInstalled"), dev.name)
            pillText = loc.t("saves.status.notInstalled")
            pillTone = .neutral
        case .timedOut:
            dotTone = .warning
            if let cached = row.cachedContents, let dt = cached.newest, dt.timeIntervalSince1970 > 0 {
                subtitle = "\(String(format: loc.t("saves.timeout"), dev.name)) · \(String(format: loc.t("saves.saved"), dateText(dt)))"
            } else {
                subtitle = String(format: loc.t("saves.timeout"), dev.name)
            }
            pillText = loc.t("saves.status.queryFailed")
            pillTone = .warning
        case .failed(let why):
            dotTone = .warning
            let friendlyReason = why.lowercased().contains("timed out")
                ? String(format: loc.t("saves.timeout"), dev.name)
                : String(format: loc.t("saves.unreachable"), why)
            if let cached = row.cachedContents, let dt = cached.newest, dt.timeIntervalSince1970 > 0 {
                subtitle = "\(friendlyReason) · \(String(format: loc.t("saves.saved"), dateText(dt)))"
            } else {
                subtitle = friendlyReason
            }
            pillText = loc.t("saves.status.queryFailed")
            pillTone = .warning
        case .ready(let contents):
            dotTone = .ready
            let hasDeviceSave = !contents.folders.isEmpty
            let savedStr = contents.newest.flatMap({ $0.timeIntervalSince1970 > 0 ? $0 : nil }).map { String(format: loc.t("saves.saved"), dateText($0)) }
                ?? (hasDeviceSave ? loc.t("switchSync.hasSave") : loc.t("saves.none"))
            if row.isStaleCache {
                subtitle = "\(loc.t("switchSync.offlineShort")) · \(savedStr)"
                pillText = loc.t("switchSync.offlineShort")
                pillTone = .neutral
            } else {
                subtitle = "\(loc.t("switchSync.online")) · \(savedStr)"
                canSendToDevice = engineManaged && !busy && row.transfer != nil && hasMacSave
                canPullToMac = engineManaged && !busy && row.transfer != nil && hasDeviceSave
                let validLatest = latestSavedAt.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                let validMac = macSave.newest.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                let validDev = contents.newest.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                let hasMacWithUnknownTime = !macSave.folders.isEmpty && validMac == nil && validLatest == nil
                let refTime = hasMacWithUnknownTime ? nil : [validLatest, validMac].compactMap { $0 }.max()
                if !hasDeviceSave {
                    pillText = loc.t("saves.none")
                    pillTone = .neutral
                } else if let devDate = validDev, let refTime {
                    if devDate.addingTimeInterval(3) >= refTime {
                        pillText = loc.t("saves.tag.latest")
                        pillTone = .ready
                    } else {
                        pillText = loc.t("saves.tag.older")
                        pillTone = .warning
                    }
                } else {
                    pillText = loc.t("saves.status.timeUnknown")
                    pillTone = .neutral
                }
            }
        }

        var items: [DeviceActionMenuItem] = [
            DeviceActionMenuItem(
                value: "toDevice",
                label: String(format: loc.t("saves.toDevice"), dev.name),
                disabled: !canSendToDevice,
                destructive: false,
                dividerBefore: false
            ),
            DeviceActionMenuItem(
                value: "toMac",
                label: String(format: loc.t("saves.toMac"), dev.name),
                disabled: !canPullToMac,
                destructive: false,
                dividerBefore: false
            ),
        ]
        if hasBackups {
            items.append(DeviceActionMenuItem(
                value: "backups",
                label: loc.t("saves.backups"),
                disabled: false,
                destructive: false,
                dividerBefore: true
            ))
        }

        return AppleDeviceRowPresentation(
            deviceID: dev.id,
            title: title,
            subtitle: subtitle,
            symbolName: symbol,
            dotTone: dotTone,
            isReading: isReading,
            pillText: pillText,
            pillTone: pillTone,
            menuItems: items,
            accessibilitySummary: "\(title), \(pillText), \(subtitle)"
        )
    }
}
