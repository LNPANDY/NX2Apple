import Foundation
import NXCore
import NXModel
import SwitchSaveSync

/// PLAN-05: Switch row presentation and inline issue banner computation (strictly two types: auth failure > conflict).
extension UnifiedDeviceSavesPresentation {
    /// B11: Links displayed Switch timestamp by content hash. When Switch matches Mac/iCloud content hash exactly,
    /// prefers the reliable logical save time over the HOS container commit timestamp.
    static func effectiveSwitchDisplayDate(
        row: SwitchGameDeviceStatus,
        localHashOverride: String? = nil,
        localSavedOverride: Date? = nil,
        cloudSavedOverride: Date? = nil
    ) -> Date? {
        func validDate(_ date: Date?) -> Date? {
            guard let date, date.timeIntervalSince1970 > 0 else { return nil }
            return date
        }
        if let swHash = row.switchHash, !swHash.isEmpty {
            var reliableLogical: [Date] = []
            let localHash = localHashOverride ?? row.localHash
            if let localHash, !localHash.isEmpty,
               localHash.caseInsensitiveCompare(swHash) == .orderedSame,
               let dt = validDate(localSavedOverride ?? row.localSaved) {
                reliableLogical.append(dt)
            }
            if let cloudHash = row.cloudCanonicalHash, !cloudHash.isEmpty,
               cloudHash.caseInsensitiveCompare(swHash) == .orderedSame,
               let dt = validDate(cloudSavedOverride ?? row.cloudSaved) {
                reliableLogical.append(dt)
            }
            if let chosen = reliableLogical.min() {
                return chosen
            }
        }
        return validDate(row.switchSaved)
    }

    /// B02: Allows the single live hash-recheck shortcut only when the Switch row is fresh, online, idle, unpaused, error-free, and shares a non-empty hash with local.
    /// Otherwise retains the full confirmation sheet, locking, and backup flow.
    static func canAttemptDirectSameHashShortCircuit(
        row: SwitchGameDeviceStatus,
        localHash: String?
    ) -> Bool {
        let rowReliable = row.isOnline
            && row.isFreshQuery
            && !row.isFromOfflineCache
            && !row.authFailed
            && !row.isGameBusy
            && !row.isPaused
            && (row.errorMessage ?? "").isEmpty
        guard rowReliable,
              let swHash = row.switchHash, !swHash.isEmpty,
              let localHash, !localHash.isEmpty else {
            return false
        }
        return swHash.caseInsensitiveCompare(localHash) == .orderedSame
    }

    static func switchRowPresentation(
        row: SwitchGameDeviceStatus,
        hasCloudFolder: Bool,
        macHasSave: Bool,
        rowBusy: Bool,
        hasBackups: Bool,
        latestReference: LatestSaveReference? = nil,
        loc: Localizer,
        dateText: (Date) -> String
    ) -> SwitchDeviceRowPresentation {
        let title = "\(row.deviceName) #\(row.shortDeviceID)"
        let displaySwitchDate = effectiveSwitchDisplayDate(row: row)
        let savedPart: String = {
            if !row.hasSwitchSave { return loc.t("saves.none") }
            if let date = displaySwitchDate { return String(format: loc.t("saves.saved"), dateText(date)) }
            return loc.t("switchSync.hasSave")
        }()

        // 1) Auth failure: highest priority, disables all writes/conflicts and shows only the auth repair banner.
        if row.authFailed {
            let reason = row.authFailureReason ?? .keyMismatch
            let reasonGuide: String = {
                switch reason {
                case .deviceIDMismatch: return loc.t("switchSync.repairGuide.deviceMismatch")
                case .missingLinkKey: return loc.t("switchSync.repairGuide.missingKey")
                case .keyMismatch, .serverProofMismatch: return loc.t("switchSync.repairGuide.keyMismatch")
                }
            }()
            var items: [DeviceActionMenuItem] = [
                DeviceActionMenuItem(
                    value: "repair",
                    label: loc.t("switchSync.goFixSettings"),
                    disabled: false,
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
            return SwitchDeviceRowPresentation(
                deviceID: row.deviceID,
                title: title,
                subtitle: loc.t("switchSync.authFailedCache"),
                dotTone: .error,
                isBusy: rowBusy,
                pillText: loc.t("switchSync.authFailedTag"),
                pillTone: .error,
                menuItems: items,
                inlineException: .authFailed(deviceID: row.deviceID, reason: reason, message: reasonGuide),
                accessibilitySummary: "\(title), \(loc.t("switchSync.authFailedTag")), \(reasonGuide)"
            )
        }

        // 2) Check whether the row is writable (offline, cached, non-fresh, busy, paused, syncing, or error disables writes).
        let hasQueryErr = !(row.errorMessage ?? "").isEmpty
        let canWrite = row.isOnline && row.isFreshQuery && !row.isFromOfflineCache && !row.isGameBusy && !row.isPaused && !rowBusy && !hasQueryErr

        let dotTone: DeviceStatusTone = {
            if row.isGameBusy || row.isPaused || hasQueryErr { return .warning }
            return row.isOnline ? .ready : .neutral
        }()

        let subtitle: String = {
            if row.isGameBusy { return loc.t("switchSync.gameRunning") }
            if row.isPaused { return loc.t("switchSync.paused") }
            if hasQueryErr {
                return row.hasSwitchSave
                    ? "\(row.errorMessage ?? loc.t("saves.status.queryFailed")) · \(loc.t("switchSync.cachedHint")) · \(savedPart)"
                    : (row.errorMessage ?? loc.t("saves.status.queryFailed"))
            }
            if !row.isOnline {
                return row.hasSwitchSave
                    ? "\(loc.t("switchSync.offlineShort")) · \(loc.t("switchSync.cachedShort")) · \(savedPart)"
                    : "\(loc.t("switchSync.offlineShort")) · \(savedPart)"
            }
            if row.isFromOfflineCache || !row.isFreshQuery {
                return row.hasSwitchSave
                    ? "\(loc.t("switchSync.cachedHint")) · \(savedPart)"
                    : "\(loc.t("saves.status.reading")) · \(savedPart)"
            }
            return "\(loc.t("switchSync.online")) · \(savedPart)"
        }()

        let effectiveLatest = latestReference ?? LatestSaveReference.compute(
            macHash: row.localHash,
            macSaved: row.localSaved,
            cloudState: row.cloudState,
            switchRows: [row]
        )
        let matchesLatest = row.hasSwitchSave && (effectiveLatest.matches(hash: row.switchHash) || row.consistency == .synced)

        var pillText: String
        var pillTone: DeviceStatusTone = .neutral
        var inlineException: DeviceInlineException? = nil
        var items: [DeviceActionMenuItem] = []

        if !row.isOnline {
            pillText = loc.t("switchSync.offlineShort")
            pillTone = .neutral
        } else if row.isGameBusy {
            pillText = loc.t("switchSync.gameRunning")
            pillTone = .warning
        } else if row.isPaused {
            pillText = loc.t("switchSync.paused")
            pillTone = .warning
        } else if hasQueryErr {
            pillText = loc.t("saves.status.queryFailed")
            pillTone = .warning
        } else if row.isFromOfflineCache || !row.isFreshQuery {
            pillText = row.hasSwitchSave ? loc.t("switchSync.cachedShort") : loc.t("saves.status.reading")
            pillTone = row.hasSwitchSave ? .warning : .neutral
        } else if hasCloudFolder {
            switch row.cloudState {
            case .placeholder:
                pillText = loc.t("saves.status.downloading")
                pillTone = .info
            case .unreadable:
                pillText = loc.t("saves.status.unreadable")
                pillTone = .error
            case .configInvalid:
                pillText = loc.t("saves.status.configInvalid")
                pillTone = .warning
            case .corrupt:
                pillText = loc.t("saves.tag.conflict")
                pillTone = .error
                let swTime = displaySwitchDate.map(dateText) ?? loc.t("cloudCheck.unknownTime")
                inlineException = .conflict(
                    deviceID: row.deviceID,
                    switchTimeText: swTime,
                    cloudTimeText: loc.t("saves.status.corrupt"),
                    canUseSwitch: canWrite && row.hasSwitchSave,
                    canUseCloud: false
                )
            case .disabled, .absent, .valid:
                switch row.consistency {
                case .synced:
                    pillText = loc.t("saves.tag.latest")
                    pillTone = .ready
                case .noSave:
                    pillText = loc.t("saves.none")
                    pillTone = .neutral
                case .switchNewer:
                    pillText = matchesLatest ? loc.t("saves.tag.latest") : loc.t("saves.tag.older")
                    pillTone = matchesLatest ? .ready : .warning
                    items.append(DeviceActionMenuItem(
                        value: "relaySwitchToCloud",
                        label: loc.t("switchSync.action.uploadToCloud"),
                        disabled: !canWrite || !row.hasSwitchSave,
                        destructive: false,
                        dividerBefore: false
                    ))
                case .localNewer:
                    pillText = !row.hasSwitchSave ? loc.t("saves.none") : (matchesLatest ? loc.t("saves.tag.latest") : loc.t("saves.tag.older"))
                    pillTone = !row.hasSwitchSave ? .neutral : (matchesLatest ? .ready : .warning)
                    items.append(DeviceActionMenuItem(
                        value: "relayCloudToSwitch",
                        label: loc.t("switchSync.action.downloadFromCloud"),
                        disabled: !canWrite || !row.hasCloudSave,
                        destructive: false,
                        dividerBefore: false
                    ))
                case .conflict:
                    pillText = loc.t("saves.tag.conflict")
                    pillTone = .warning
                    let swTime = displaySwitchDate.map(dateText) ?? loc.t("cloudCheck.unknownTime")
                    let clTime = row.cloudSaved.map(dateText) ?? loc.t("cloudCheck.unknownTime")
                    inlineException = .conflict(
                        deviceID: row.deviceID,
                        switchTimeText: swTime,
                        cloudTimeText: clTime,
                        canUseSwitch: canWrite && row.hasSwitchSave,
                        canUseCloud: canWrite && row.hasCloudSave
                    )
                    items.append(DeviceActionMenuItem(
                        value: "conflictUseSwitch",
                        label: loc.t("switchSync.useSwitch"),
                        disabled: !canWrite || !row.hasSwitchSave,
                        destructive: false,
                        dividerBefore: false
                    ))
                    items.append(DeviceActionMenuItem(
                        value: "conflictUseCloud",
                        label: loc.t("switchSync.useCloud"),
                        disabled: !canWrite || !row.hasCloudSave,
                        destructive: false,
                        dividerBefore: false
                    ))
                }
            }

            let hasLeading = !items.isEmpty
            items.append(DeviceActionMenuItem(
                value: "directPush",
                label: String(format: loc.t("saves.toDevice"), row.deviceName),
                disabled: !canWrite || !macHasSave,
                destructive: false,
                dividerBefore: hasLeading
            ))
            items.append(DeviceActionMenuItem(
                value: "directPull",
                label: String(format: loc.t("saves.toMac"), row.deviceName),
                disabled: !canWrite || !row.hasSwitchSave,
                destructive: false,
                dividerBefore: false
            ))
        } else {
            switch row.consistency {
            case .synced:
                pillText = loc.t("saves.tag.latest")
                pillTone = .ready
            case .noSave:
                pillText = loc.t("saves.none")
                pillTone = .neutral
            case .switchNewer, .localNewer:
                if !row.hasSwitchSave {
                    pillText = loc.t("saves.none")
                    pillTone = .neutral
                } else {
                    pillText = matchesLatest ? loc.t("saves.tag.latest") : loc.t("saves.tag.older")
                    pillTone = matchesLatest ? .ready : .warning
                }
            case .conflict:
                pillText = loc.t("saves.tag.conflict")
                pillTone = .warning
            }
            items.append(DeviceActionMenuItem(
                value: "directPush",
                label: String(format: loc.t("saves.toDevice"), row.deviceName),
                disabled: !canWrite || !macHasSave,
                destructive: false,
                dividerBefore: false
            ))
            items.append(DeviceActionMenuItem(
                value: "directPull",
                label: String(format: loc.t("saves.toMac"), row.deviceName),
                disabled: !canWrite || !row.hasSwitchSave,
                destructive: false,
                dividerBefore: false
            ))
        }

        if items.isEmpty {
            items.append(DeviceActionMenuItem(
                value: "directPush",
                label: String(format: loc.t("saves.toDevice"), row.deviceName),
                disabled: true,
                destructive: false,
                dividerBefore: false
            ))
            items.append(DeviceActionMenuItem(
                value: "directPull",
                label: String(format: loc.t("saves.toMac"), row.deviceName),
                disabled: true,
                destructive: false,
                dividerBefore: false
            ))
        }

        if hasBackups {
            items.append(DeviceActionMenuItem(
                value: "backups",
                label: loc.t("saves.backups"),
                disabled: false,
                destructive: false,
                dividerBefore: true
            ))
        }

        return SwitchDeviceRowPresentation(
            deviceID: row.deviceID,
            title: title,
            subtitle: subtitle,
            dotTone: dotTone,
            isBusy: rowBusy,
            pillText: pillText,
            pillTone: pillTone,
            menuItems: items,
            inlineException: inlineException,
            accessibilitySummary: "\(title), \(pillText), \(subtitle)"
        )
    }
}
