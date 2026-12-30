import SwiftUI

extension LibraryView {
    /// `actions` for the views that change settings or data themselves (a switch, a row, a button in the settings): the
    /// system's echo of a controller button changes nothing through them.
    var guardedActions: ShellActions {
        let gate = gate
        func echo() -> Bool { gate.isSystemEcho }
        var a = actions
        let o = actions
        a.onSelect = { if !echo() { o.onSelect($0) } }
        a.onPlay = { if !echo() { o.onPlay($0) } }
        a.onChange = { if !echo() { o.onChange($0, $1, $2) } }
        a.onPickGameData = { if !echo() { o.onPickGameData($0) } }
        a.onUseAppData = { if !echo() { o.onUseAppData($0) } }
        a.onPickCloudSaves = { if !echo() { o.onPickCloudSaves($0) } }
        a.onDisableCloudSaves = { if !echo() { o.onDisableCloudSaves($0) } }
        a.onResetDefaults = { if !echo() { o.onResetDefaults($0) } }
        a.onShowLog = { if !echo() { o.onShowLog($0) } }
        a.onAppUpdate = { if !echo() { o.onAppUpdate() } }
        a.onPickShellData = { if !echo() { o.onPickShellData() } }
        a.onPickShellCloud = { if !echo() { o.onPickShellCloud() } }
        a.onUseShellCloud = { if !echo() { o.onUseShellCloud($0) } }
        a.onClearShellData = { if !echo() { o.onClearShellData() } }
        a.onClearShellCloud = { if !echo() { o.onClearShellCloud() } }
        a.onGlobalPadMapChange = { if !echo() { o.onGlobalPadMapChange($0, $1) } }
        a.onGlobalPadMapReset = { if !echo() { o.onGlobalPadMapReset() } }
        a.onGlobalKeyMapChange = { if !echo() { o.onGlobalKeyMapChange($0, $1) } }
        a.onGlobalKeyMapReset = { if !echo() { o.onGlobalKeyMapReset() } }
        a.onSelectPlayer = { if !echo() { o.onSelectPlayer($0) } }
        a.onCreatePlayer = { name in echo() ? false : o.onCreatePlayer(name) }
        a.onRenamePlayer = { slot, name in echo() ? false : o.onRenamePlayer(slot, name) }
        a.onRemovePlayer = { if !echo() { o.onRemovePlayer($0) } }
        a.onPadMergeChange = { if !echo() { o.onPadMergeChange($0) } }
        a.onSigningExpiryReminderChange = o.onSigningExpiryReminderChange.map { change in
            { if !echo() { change($0) } }
        }
        a.onRestoreSaveBackup = { if !echo() { o.onRestoreSaveBackup($0) } }
        a.onDeleteGame = { if !echo() { o.onDeleteGame($0, $1) } }
        a.onOpenHomeButtonSettings = { if !echo() { o.onOpenHomeButtonSettings() } }
        a.onCopyShortcutURL = o.onCopyShortcutURL.map { copy in
            { if !echo() { copy($0) } }
        }
        if let add = o.onAddToHomeScreen {
            a.onAddToHomeScreen = { @MainActor id in
                guard !gate.isSystemEcho else { return false }
                return await add(id)
            }
        }
        if let addWithGuide = o.onAddToHomeScreenWithGuide {
            a.onAddToHomeScreenWithGuide = { @MainActor id, floatingGuide in
                guard !gate.isSystemEcho else { return false }
                return await addWithGuide(id, floatingGuide)
            }
        }
        a.onSaveCustomCover = o.onSaveCustomCover.map { save in
            { id, data in if !echo() { save(id, data) } }
        }
        a.onResetCustomCover = o.onResetCustomCover.map { reset in
            { id in if !echo() { reset(id) } }
        }
        if let pickCert = o.onPickSideloadCertificateFile {
            a.onPickSideloadCertificateFile = { @MainActor in
                guard !gate.isSystemEcho else { return .cancelled }
                return await pickCert()
            }
        }
        if let confirmCert = o.onConfirmSideloadCertificatePassword {
            a.onConfirmSideloadCertificatePassword = { @MainActor password in
                guard !gate.isSystemEcho else { return nil }
                return await confirmCert(password)
            }
        }
        if let cancelCert = o.onCancelSideloadCertificateImport {
            a.onCancelSideloadCertificateImport = { @MainActor in
                if !gate.isSystemEcho { cancelCert() }
            }
        }
        if let removeCert = o.onRemoveSideloadCertificate {
            a.onRemoveSideloadCertificate = { @MainActor in
                if !gate.isSystemEcho { removeCert() }
            }
        }
        if let loadCheats = o.onLoadCheatsAsync {
            a.onLoadCheatsAsync = { @MainActor id in
                await loadCheats(id)
            }
        }
        if let importCheat = o.onImportCheatFile {
            a.onImportCheatFile = { @MainActor id in
                guard !gate.isSystemEcho else { return .cancelled }
                return await importCheat(id)
            }
        }
        a.onToggleCheatMaster = o.onToggleCheatMaster.map { toggle in
            { id, on in echo() ? (o.onLoadCheats?(id) ?? GameCheatsSnapshot(gameID: id, gameTitle: "")) : toggle(id, on) }
        }
        if let toggleMasterAsync = o.onToggleCheatMasterAsync {
            a.onToggleCheatMasterAsync = { @MainActor id, on in
                if gate.isSystemEcho {
                    if let load = o.onLoadCheatsAsync { return await load(id) }
                    return GameCheatsSnapshot(gameID: id, gameTitle: "")
                }
                return await toggleMasterAsync(id, on)
            }
        }
        a.onToggleCheatEntry = o.onToggleCheatEntry.map { toggle in
            { id, key, on in echo() ? (o.onLoadCheats?(id) ?? GameCheatsSnapshot(gameID: id, gameTitle: "")) : toggle(id, key, on) }
        }
        if let toggleEntryAsync = o.onToggleCheatEntryAsync {
            a.onToggleCheatEntryAsync = { @MainActor id, key, on in
                if gate.isSystemEcho {
                    if let load = o.onLoadCheatsAsync { return await load(id) }
                    return GameCheatsSnapshot(gameID: id, gameTitle: "")
                }
                return await toggleEntryAsync(id, key, on)
            }
        }
        a.onConfirmMismatchCheatImport = o.onConfirmMismatchCheatImport.map { confirm in
            { id, token in echo() ? .cancelled : confirm(id, token) }
        }
        if let confirmAsync = o.onConfirmMismatchCheatImportAsync {
            a.onConfirmMismatchCheatImportAsync = { @MainActor id, token in
                guard !gate.isSystemEcho else { return .cancelled }
                return await confirmAsync(id, token)
            }
        }
        a.onCancelMismatchCheatImport = o.onCancelMismatchCheatImport.map { cancel in
            { id in if !echo() { cancel(id) } }
        }
        a.onDismissCheatFuseAlert = o.onDismissCheatFuseAlert.map { dismiss in
            { id in echo() ? (o.onLoadCheats?(id) ?? GameCheatsSnapshot(gameID: id, gameTitle: "")) : dismiss(id) }
        }
        if let dismissAsync = o.onDismissCheatFuseAlertAsync {
            a.onDismissCheatFuseAlertAsync = { @MainActor id in
                if gate.isSystemEcho {
                    if let load = o.onLoadCheatsAsync { return await load(id) }
                    return GameCheatsSnapshot(gameID: id, gameTitle: "")
                }
                return await dismissAsync(id)
            }
        }
        if let fetchCheats = o.onFetchCheats {
            a.onFetchCheats = { @MainActor id in
                guard !gate.isSystemEcho else { return .failed("") }
                return await fetchCheats(id)
            }
        }
        if let mergeCheats = o.onMergeOnlineCheats {
            a.onMergeOnlineCheats = { @MainActor id, preview in
                guard !gate.isSystemEcho else { return .failed("") }
                return await mergeCheats(id, preview)
            }
        }
        if let replaceCheats = o.onReplaceOnlineCheats {
            a.onReplaceOnlineCheats = { @MainActor id, preview in
                guard !gate.isSystemEcho else { return .failed("") }
                return await replaceCheats(id, preview)
            }
        }
        a.onDeleteCheatFile = o.onDeleteCheatFile.map { remove in
            { id in echo() ? (o.onLoadCheats?(id) ?? GameCheatsSnapshot(gameID: id, gameTitle: "")) : remove(id) }
        }
        if let deleteAsync = o.onDeleteCheatFileAsync {
            a.onDeleteCheatFileAsync = { @MainActor id in
                if gate.isSystemEcho {
                    if let load = o.onLoadCheatsAsync { return await load(id) }
                    return GameCheatsSnapshot(gameID: id, gameTitle: "")
                }
                return await deleteAsync(id)
            }
        }
        if let pickSave = o.onPickSaveImport {
            a.onPickSaveImport = { @MainActor id in
                guard !gate.isSystemEcho else { return .cancelled }
                return await pickSave(id)
            }
        }
        if let confirmSave = o.onConfirmSaveImport {
            a.onConfirmSaveImport = { @MainActor id, token, mode in
                guard !gate.isSystemEcho else { return .cancelled }
                return await confirmSave(id, token, mode)
            }
        }
        a.onCancelSaveImport = o.onCancelSaveImport.map { cancel in
            { id, token in if !echo() { cancel(id, token) } }
        }
        if let exportSave = o.onExportSave {
            a.onExportSave = { @MainActor id in
                guard !gate.isSystemEcho else { return .cancelled }
                return await exportSave(id)
            }
        }
        return a
    }
}
