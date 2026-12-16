import SwiftUI
#if canImport(PhotosUI)
import PhotosUI
#endif

/// The library's actions, panels opening and closing, and the focus rules.
extension LibraryView {
    // MARK: Actions and focus

    /// The system's echo of a controller button (see `SystemEchoWindow`), for the actions that close or go back: they
    /// do not change the touch mode, but the echo must not close the panel the button just opened.
    var fromSystemEcho: Bool { gate.isSystemEcho }
    /// An action that did not come from a controller or key came from touch: hints and focus ring step back. False when
    /// it came from neither but is the system's echo of a controller button (see `SystemEchoWindow`): the shell's own
    /// focus already took that button, so the press is not acted on.
    func noteTouch() -> Bool {
        guard !gate.handling else { return true }
        if gate.isSystemEcho { return false }
        if !touchMode { touchMode = true }
        if focus.visible { focus.visible = false }
        return true
    }
    /// A press on the library's own buttons that the shell may act on: from `handle`, or with nothing over the library.
    /// Under a dialog or a panel no finger reaches the library (it takes no hits there), so a press on its buttons is the
    /// system's echo of a controller button, whatever the window says: a finger that came down elsewhere just before the
    /// echo (a tap in the settings pane right after A) ends the window, and Play behind the pane started the game.
    var libraryPressAllowed: Bool { FocusLayer.libraryTakesPress(fromShell: gate.handling, under: topLayer) }
    func primary(_ detail: GameDetail, fromSettings: Bool = false) {
        guard (fromSettings && topLayer == .settings) || libraryPressAllowed, noteTouch() else { return }
        if detail.game.state.needsHelp { openHelp(detail.id); return }
        let targetActions = settingsOpen ? menuActions : actions
        switch detail.game.state {
        case .playable: targetActions.onPlay(detail.id)
        case .needsGameData, .needsDataUpdate: targetActions.onPickGameData(detail.id)
        case .joiningGameData: break
        case .needsAppUpdate: targetActions.onAppUpdate()
        case .broken: targetActions.onShowLog(detail.id)
        }
    }
    static func tileFocusID(for id: String) -> String { "lib.tile.\(id)" }
    static func selectionFocusID(for id: String, topLayer: FocusLayer?, currentFocusID: String?) -> String? {
        topLayer == nil ? tileFocusID(for: id) : currentFocusID
    }
    static func reconciledTouchReturnFocusID(topLayer: FocusLayer?, wasTouchMode: Bool, currentFocusID: String?, selectedID: String?) -> String? {
        guard topLayer == nil, wasTouchMode, let selectedID else { return currentFocusID }
        return tileFocusID(for: selectedID)
    }
    func select(_ id: String) {
        guard libraryPressAllowed, noteTouch() else { return }
        focus.id = Self.selectionFocusID(for: id, topLayer: topLayer, currentFocusID: focus.id)
        guard id != selectedID else { return }
        selectedID = id
        actions.onSelect(id)
        settingsHeroVisible = true
        settingsPosition.scrollTo(edge: .top)
    }
    func toggleLandscapeMode() {
        guard libraryPressAllowed, noteTouch() else { return }
        let next: ShellSettingsStore.LandscapeLibraryMode = landscapeMode == .coverFlow ? .grid : .coverFlow
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
            landscapeMode = next
        }
        ShellSettingsStore.current.storeLandscapeLibraryMode(next)
        focusRefresh &+= 1
    }
    func openSettings() {
        guard !shellSettingsOpen else { return }
        guard noteTouch() else { return }
        controllersOpen = false
        settingsOpen = true
        focus.id = "set.back"
    }
    func closeSettings() {
        guard !fromSystemEcho else { return }
        settingsOpen = false
        focus.id = "lib.settings"
    }
    func openControllers() { guard !shellSettingsOpen else { return }; guard noteTouch() else { return }; retention.reset(); controllersOpen = true; focus.id = "ctl.close" }
    func openShellSettings() { guard noteTouch() else { return }; retention.reset(); shellSettingsOpen = true; focus.id = "shs.close" }
    func closeShellSettings() { guard !fromSystemEcho else { return }; shellSettingsOpen = false; retention.closed(.shellSettings, sheetStaysOpen: menuPresented); focus.id = settingsOpen ? "set.back" : "lib.shellSettings" }
    func openActivityLog() { guard noteTouch() else { return }; retention.reset(); activityLogOpen = true; focus.id = "act.close" }
    func closeActivityLog() { guard !fromSystemEcho else { return }; activityLogOpen = false; retention.closed(.activityLog, sheetStaysOpen: menuPresented); focus.id = settingsOpen ? "set.back" : "lib.activityLog" }
    func openPlayers() {
        guard noteTouch() else { return }
        returnFocus = focus.id
        retention.reset()
        playersOpen = true
        focus.id = "ply.close"
    }
    func closePlayers() {
        guard !fromSystemEcho else { return }
        let pushed = playersPushedAsSecondary
        playersOpen = false
        if !pushed { retention.closed(.players, sheetStaysOpen: menuPresented) }
        focus.id = returnFocus ?? (shellSettingsOpen ? "shs.players" : settingsOpen ? "set.back" : "lib.players")
        focusRefresh &+= 1
    }
    func selectFromActivityLog(_ id: String) {
        guard !fromSystemEcho else { return }
        playersOpen = false
        activityLogOpen = false
        shellSettingsOpen = false
        controllersOpen = false
        settingsOpen = false
        retention.closed(.activityLog, sheetStaysOpen: false)
        selectedID = id
        actions.onSelect(id)
        focus.id = "lib.tile.\(id)"
    }
    /// Where the Options button opens the shell's settings: over the library and over a game's settings, never over another panel or dialog.
    static func optionsOpensShellSettings(under top: FocusLayer?) -> Bool { top == nil || top == .settings }
    static func touchLayoutReturnTarget(controllersOpen: Bool, currentFocus: String?) -> String {
        if controllersOpen {
            if let currentFocus, currentFocus.hasPrefix("ctl.touch") { return currentFocus }
            return "ctl.touchLayout"
        }
        if let currentFocus, currentFocus == "shs.arrange" || currentFocus.hasPrefix("shs.touchCard.") {
            return currentFocus
        }
        return "shs.arrange"
    }
    func openTouchLayout(_ window: CGSize, _ insets: EdgeInsets) {
        guard noteTouch() else { return }
        touchLayoutReturnFocus = Self.touchLayoutReturnTarget(controllersOpen: controllersOpen, currentFocus: focus.id)
        touchLayout = TouchLayoutEditorModel.forDevice(window: window, insets: insets)
        focus.id = "lay.done"
    }
    func closeTouchLayout() {
        guard !fromSystemEcho else { return }
        touchLayout = nil
        focus.id = touchLayoutReturnFocus ?? Self.touchLayoutReturnTarget(controllersOpen: controllersOpen, currentFocus: nil)
        touchLayoutReturnFocus = nil
        focusRefresh &+= 1
    }
    func confirmTouchLayout() {
        guard !fromSystemEcho, let touchLayout, !touchLayout.invalidPlacement else { return }
        touchLayout.commit()
        closeTouchLayout()
    }
    func openHelp(_ id: String) { guard !fromSystemEcho else { return }; returnFocus = focus.id; helpGameID = id; focus.id = "help.done" }
    func closeHelp() { guard !fromSystemEcho else { return }; helpGameID = nil; focus.id = returnFocus; focusRefresh &+= 1 }
    func openRestoreBackup(_ id: String, label: String) {
        guard noteTouch() else { return }
        returnFocus = focus.id
        restoreBackupLabel = label
        restoreBackupGameID = id
        focus.id = "rst.cancel"
    }
    func openSaveImport(_ prompt: SaveImportPrompt) {
        returnFocus = focus.id
        saveImportCommitting = false
        saveImportPrompt = prompt
        focus.id = "svi.cancel"
    }
    func closeSaveImport() {
        guard !fromSystemEcho, !saveImportCommitting else { return }
        if let prompt = saveImportPrompt {
            saveImportPrompt = nil
            actions.onCancelSaveImport?(prompt.gameID, prompt.token)
        }
        focus.id = returnFocus
        focusRefresh &+= 1
    }
    func confirmSaveImport(_ mode: SaveImportMode) {
        guard !fromSystemEcho, !saveImportCommitting, let prompt = saveImportPrompt else { return }
        guard let confirm = actions.onConfirmSaveImport else {
            saveImportPrompt = nil
            return
        }
        saveImportCommitting = true
        Task {
            let outcome = await confirm(prompt.gameID, prompt.token, mode)
            saveImportCommitting = false
            saveImportPrompt = nil
            focus.id = returnFocus
            focusRefresh &+= 1
            switch outcome {
            case .imported(let message), .failed(let message):
                saveFeedbackMessage = message
            case .cancelled:
                break
            }
        }
    }
    func showSaveFeedback(_ message: String) {
        saveFeedbackMessage = message
    }
    func closeRestoreBackup() {
        guard !fromSystemEcho else { return }
        restoreBackupGameID = nil
        focus.id = returnFocus
        focusRefresh &+= 1
    }
    func confirmRestoreBackup(_ id: String) {
        guard !fromSystemEcho else { return }
        restoreBackupGameID = nil
        menuActions.onRestoreSaveBackup(id)
    }
    func openHomeScreen(_ id: String) {
        guard noteTouch() else { return }
        returnFocus = focus.id
        homeScreenGameID = id
        focus.id = "hsc.save"
    }
    func closeHomeScreen() {
        guard !fromSystemEcho else { return }
        homeScreenGameID = nil
        focus.id = returnFocus
        focusRefresh &+= 1
    }
    func openCheats(_ id: String) {
        guard noteTouch(), actions.supportsCheats else { return }
        returnFocus = focus.id
        cheatsGameID = id
        focus.id = "cht.close"
    }
    func closeCheats() {
        guard !fromSystemEcho else { return }
        cheatsGameID = nil
        focus.id = returnFocus
        focusRefresh &+= 1
    }
    var activeCoverCrop: CoverCropSession? {
        coverCropInSheetSession ?? coverCropSession
    }
    func openCoverPicker(_ id: String) {
        guard noteTouch(), actions.supportsCustomCover else { return }
        coverPickerGameID = id
        coverPickerGeneration &+= 1
        if menuPresented {
            coverPickerInSheetPresented = true
        } else {
            coverPickerPresented = true
        }
    }
    func resetCustomCover(_ id: String) {
        guard noteTouch() else { return }
        actions.onResetCustomCover?(id)
    }
    func confirmCoverCrop(_ jpegData: Data, for gameID: String) {
        guard !fromSystemEcho else { return }
        coverCropSession = nil
        coverCropInSheetSession = nil
        focus.id = returnFocus
        focusRefresh &+= 1
        actions.onSaveCustomCover?(gameID, jpegData)
    }
    func closeCoverCrop() {
        guard !fromSystemEcho else { return }
        coverCropSession = nil
        coverCropInSheetSession = nil
        focus.id = returnFocus
        focusRefresh &+= 1
    }
    #if canImport(PhotosUI)
    func handlePickedCoverPhoto(_ item: PhotosPickerItem) {
        guard let gameID = coverPickerGameID else { return }
        let generation = coverPickerGeneration
        let inSheet = menuPresented
        Task {
            let rawData = try? await item.loadTransferable(type: Data.self)
            let decoded: CGImage?
            if let rawData {
                decoded = await Task.detached(priority: .userInitiated) {
                    CoverImageProcessor.decodeNormalizedImage(from: rawData)
                }.value
            } else {
                decoded = nil
            }
            guard coverPickerGeneration == generation, let decoded else { return }
            let title = games.first(where: { $0.id == gameID })?.game.title ?? ""
            let session = CoverCropSession(gameID: gameID, gameTitle: title, image: decoded)
            returnFocus = focus.id
            focus.id = "crp.done"
            if inSheet && menuPresented {
                coverCropInSheetSession = session
            } else {
                coverCropSession = session
            }
        }
    }
    #endif
    func coverCropModal(_ session: CoverCropSession) -> some View {
        CoverCropView(
            gameTitle: session.gameTitle,
            image: session.image,
            allowsPhotoRepick: true,
            onConfirm: { jpeg in confirmCoverCrop(jpeg, for: session.gameID) },
            onCancel: { closeCoverCrop() }
        )
        .coordinateSpace(name: "shell")
        .environment(\.shellFocus, focus)
        .environment(\.shellFocusRefresh, focusRefresh)
        .environment(\.shellIgnoresPress, { [gate] in gate.isSystemEcho })
        .onPreferenceChange(FocusTargets.self) { targets.values = visibleTargets($0) }
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .alert(
            Text(verbatim: noticeTitle),
            isPresented: Binding(
                get: { coverCropShowsNotice },
                set: { if !$0 { onDismissNotice() } }
            )
        ) {
            Button(noticeDismissTitle) { onDismissNotice() }
        } message: {
            Text(notice ?? "")
        }
        .modifier(ShellKeyboardNavigation(active: !coverCropShowsNotice) { handle($0, from: .keyboard) })
    }
    /// The question starts on Cancel, with the saves kept.
    func openDelete(_ id: String) { guard noteTouch() else { return }; returnFocus = focus.id; deleteSaves = false; deleteGameID = id; focus.id = "del.cancel" }
    func closeDelete() { guard !fromSystemEcho else { return }; deleteGameID = nil; focus.id = returnFocus; focusRefresh &+= 1 }
    func confirmDelete(_ id: String) {
        guard !fromSystemEcho else { return }
        let saves = deleteSaves
        handOffMenu { actions.onDeleteGame(id, saves) }
    }
    func openChoice(_ request: ChoiceRequest) {
        guard noteTouch() else { return }
        returnFocus = focus.id
        choice = request
        focus.id = "pick." + request.row.value
    }
    func closeChoice() {
        guard !fromSystemEcho else { return }
        guard let request = choice else { return }
        choice = nil
        let prefix = request.gameID == ShellSettingsRows.gameID ? ShellSettingsRows.targetPrefix : request.gameID == TouchLayoutEditorView.gameID ? "lay.row." : "set.row."
        focus.id = prefix + request.row.id
        focusRefresh &+= 1
    }
    func pickChoice(_ value: String) {
        guard noteTouch() else { return }
        guard let request = choice else { return }
        if value != request.row.value {
            if request.gameID == TouchLayoutEditorView.gameID { touchLayout?.apply(row: request.row.id, value: value) }
            else if request.gameID == ShellSettingsRows.gameID { ShellSettingsRows.apply(request.row.id, value: value, to: .current) }
            else { actions.onChange(request.gameID, request.row.id, value) }
        }
        closeChoice()
    }
    // The mapping card: the shell's map or a game's, a row's options in place of the rows once one is picked.
    func padMappingRows(_ id: String) -> [SettingRow] {
        if id == ControllersView.mappingID { return PadMappingRows.global(globalPadMap) }
        return games.first { $0.id == id }.map(PadMappingRows.game) ?? []
    }
    func padMappingTitle(_ id: String) -> String {
        if id == ControllersView.mappingID { return ShellStrings.text("All games") }
        return games.first { $0.id == id }?.game.title ?? ""
    }
    func openPadMapping(_ id: String) {
        guard noteTouch() else { return }
        returnFocus = focus.id
        padMapping = PadMappingState(gameID: id)
        focus.id = "map.close"
    }
    func closePadMapping() { guard !fromSystemEcho else { return }; padMapping = nil; focus.id = returnFocus; focusRefresh &+= 1 }
    func openPadRow(_ row: String) {
        guard noteTouch() else { return }
        padMapping?.row = row
        focus.id = "map.opt." + (padMappingRows(padMapping?.gameID ?? "").first { $0.id == row }?.value ?? "")
    }
    func closePadRow() {
        guard !fromSystemEcho else { return }
        guard let row = padMapping?.row else { return }
        padMapping?.row = nil
        focus.id = "map.row." + row
    }
    func pickPadValue(_ row: String, _ value: String) {
        guard noteTouch() else { return }
        guard let id = padMapping?.gameID else { return }
        if id == ControllersView.mappingID { actions.onGlobalPadMapChange(row, value) } else { actions.onChange(id, row, value) }
        closePadRow()
    }
    func resetPadMapping() {
        guard noteTouch() else { return }
        guard let id = padMapping?.gameID else { return }
        let global = id == ControllersView.mappingID
        if global { actions.onGlobalPadMapReset() } else { actions.onChange(id, PadMappingRows.resetID, "") }
        // Reset is disabled now: the focus goes to the swap, which is back at its default.
        focus.id = "map.swap.toggle"
    }
    func keyMappingRows(_ id: String) -> [SettingRow] {
        if id == ControllersView.mappingID { return KeyMappingRows.global(globalKeyMap) }
        return games.first { $0.id == id }.map(KeyMappingRows.game) ?? []
    }
    func keyMappingTitle(_ id: String) -> String {
        if id == ControllersView.mappingID { return ShellStrings.text("All games") }
        return games.first { $0.id == id }?.game.title ?? ""
    }
    func openKeyMapping(_ id: String) {
        guard noteTouch() else { return }
        returnFocus = focus.id
        keyMapping = KeyMappingState(gameID: id)
        focus.id = "kmap.close"
    }
    func closeKeyMapping() { guard !fromSystemEcho else { return }; keyMapping = nil; focus.id = returnFocus; focusRefresh &+= 1 }
    func openKeyRow(_ row: String) {
        guard noteTouch() else { return }
        keyMapping?.row = row
        focus.id = "kmap.opt." + (keyMappingRows(keyMapping?.gameID ?? "").first { $0.id == row }?.value ?? "")
    }
    func closeKeyRow() {
        guard !fromSystemEcho else { return }
        guard let row = keyMapping?.row else { return }
        keyMapping?.row = nil
        focus.id = "kmap.row." + row
    }
    func pickKeyValue(_ row: String, _ value: String) {
        guard noteTouch() else { return }
        guard let id = keyMapping?.gameID else { return }
        if id == ControllersView.mappingID { actions.onGlobalKeyMapChange(row, value) } else { actions.onChange(id, row, value) }
        closeKeyRow()
    }
    func resetKeyMapping() {
        guard noteTouch() else { return }
        guard let id = keyMapping?.gameID else { return }
        if id == ControllersView.mappingID { actions.onGlobalKeyMapReset() } else { actions.onChange(id, KeyMappingRows.resetID, "") }
        focus.id = "kmap.close"
    }
    func openButtonTest() { guard noteTouch() else { return }; buttonTestOpen = true; focus.id = "test.close"; actions.onButtonTest(true) }
    func closeButtonTest() {
        guard buttonTestOpen else { return }
        buttonTestOpen = false
        actions.onButtonTest(false)
        focus.id = "ctl.test"
        focusRefresh &+= 1
    }
    /// Unconditionally reconciles secondary route state when NavigationStack pops via edge swipe or system back,
    /// avoiding `fromSystemEcho` drops that would leave state desynced from the stack.
    func clearSecondaryMenuRouteFromNavigationPop() {
        if padMapping != nil {
            padMapping = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if keyMapping != nil {
            keyMapping = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if buttonTestOpen {
            buttonTestOpen = false
            actions.onButtonTest(false)
            focus.id = "ctl.test"
            focusRefresh &+= 1
        } else if playersPushedAsSecondary {
            playersOpen = false
            focus.id = returnFocus ?? (shellSettingsOpen ? "shs.players" : settingsOpen ? "set.back" : "lib.players")
            focusRefresh &+= 1
        } else if let request = choice {
            choice = nil
            let prefix = request.gameID == ShellSettingsRows.gameID ? ShellSettingsRows.targetPrefix : request.gameID == TouchLayoutEditorView.gameID ? "lay.row." : "set.row."
            focus.id = prefix + request.row.id
            focusRefresh &+= 1
        } else if helpGameID != nil {
            helpGameID = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if let prompt = saveImportPrompt {
            saveImportPrompt = nil
            saveImportCommitting = false
            actions.onCancelSaveImport?(prompt.gameID, prompt.token)
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if cheatsGameID != nil {
            cheatsGameID = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if restoreBackupGameID != nil {
            restoreBackupGameID = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if homeScreenGameID != nil {
            homeScreenGameID = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        } else if deleteGameID != nil {
            deleteGameID = nil
            focus.id = returnFocus
            focusRefresh &+= 1
        }
    }
    func back() {
        guard !fromSystemEcho else { return }
        if activeCoverCrop != nil { closeCoverCrop() }
        else if buttonTestOpen { closeButtonTest() }
        else if padMapping?.row != nil { closePadRow() }
        else if padMapping != nil { closePadMapping() }
        else if keyMapping?.row != nil { closeKeyRow() }
        else if keyMapping != nil { closeKeyMapping() }
        else if choice != nil { closeChoice() }
        else if let touchLayout {
            if touchLayout.held { touchLayout.putDown() }
            else if touchLayout.confirmingReset { touchLayout.cancelReset() }
            else if touchLayout.confirmingExit { touchLayout.confirmingExit = false }
            else if touchLayout.requestExit() { closeTouchLayout() }
        }
        else if helpGameID != nil { closeHelp() }
        else if saveImportPrompt != nil { closeSaveImport() }
        else if cheatsGameID != nil { closeCheats() }
        else if restoreBackupGameID != nil { closeRestoreBackup() }
        else if homeScreenGameID != nil { closeHomeScreen() }
        else if deleteGameID != nil { closeDelete() }
        else if playersOpen { closePlayers() }
        else if activityLogOpen { closeActivityLog() }
        else if controllersOpen { controllersOpen = false; retention.closed(.controllers, sheetStaysOpen: menuPresented); focus.id = settingsOpen ? "set.back" : "lib.controllers" }
        else if shellSettingsOpen { closeShellSettings() }
        else if settingsOpen { closeSettings() }
        else { actions.onBack() }
    }
    func handle(_ action: ShellInput.Action, from source: InputDevice) {
        gate.handling = true
        defer { gate.handling = false }
        if case .controller = source { gate.controller(action) }
        // Every controller button belongs to the button test while it is open: it closes on B held, touch or Escape.
        if buttonTestOpen, case .controller = source { return }
        let wasTouchMode = touchMode
        if device != source { device = source }
        if touchMode { touchMode = false }
        focus.visible = true
        if let synced = Self.reconciledTouchReturnFocusID(
            topLayer: topLayer,
            wasTouchMode: wasTouchMode,
            currentFocusID: focus.id,
            selectedID: selected?.id
        ) {
            focus.id = synced
        }
        // A control the editor holds: the D-pad (or the arrow keys) moves it, A or B puts it down.
        if let touchLayout, touchLayout.held, choice == nil {
            switch action {
            case .left, .right, .up, .down: touchLayout.nudge(action); return
            case .activate, .back: touchLayout.putDown(); return
            default: break
            }
        }
        let hadTileFocus = focus.id?.hasPrefix("lib.tile.") == true
        let settingsRowFocused = isKnownSettingsRowFocus(focus.id)
        if focus.id == nil || (!activeTargets.contains(where: { $0.id == focus.id }) && !settingsRowFocused) {
            focus.id = defaultFocus
            if !Self.shouldDispatchWhenFocusMissing(action: action, topLayer: topLayer, hadTileFocus: hadTileFocus, isCoverFlow: usesCoverFlowDeck, hasGames: !games.isEmpty) { return }
        }
        let tileFocused = focus.id == nil || focus.id?.hasPrefix("lib.tile.") == true
        switch action {
        case .activate:
            if let target = activeTargets.first(where: { $0.id == focus.id }) {
                target.activate()
            } else if topLayer == nil, let game = Self.fallbackActivatedGame(games: games, selected: selected, focusID: focus.id) {
                primary(game)
            }
        case .back: back()
        case .settings: openSettings()
        case .controllers: openControllers()
        case .shellSettings:   // Options: the gear's panel from the library or a game's settings, and Options again closes it
            if shellSettingsOpen { closeShellSettings() } else if Self.optionsOpensShellSettings(under: topLayer) { openShellSettings() }
        case .left, .right, .up, .down:
            if let nextID = Self.steppedLandscapeGridGameID(
                games: games,
                selectedID: selected?.id,
                focusID: focus.id,
                action: action,
                usesLandscapeGrid: usesLandscapeGrid,
                columns: landscapeGridColumns,
                topLayer: topLayer
            ) {
                select(nextID)
                focus.id = "lib.tile.\(nextID)"
                return
            }
            let hasTileTargets = activeTargets.contains { $0.id.hasPrefix("lib.tile.") }
            if tileFocused, let nextID = Self.fallbackSteppedGameID(games: games, selectedID: selected?.id, focusID: focus.id, action: action, isCoverFlow: usesCoverFlowDeck, topLayer: topLayer, hasTileTargets: hasTileTargets) {
                select(nextID)
                focus.id = "lib.tile.\(nextID)"
                return
            }
            move(action)
        }
    }
    static func shouldDispatchWhenFocusMissing(action: ShellInput.Action, topLayer: FocusLayer?, hadTileFocus: Bool, isCoverFlow: Bool, hasGames: Bool) -> Bool {
        if action == .activate || action == .back || action == .settings || action == .controllers || action == .shellSettings {
            return true
        }
        if action == .left || action == .right || action == .up || action == .down {
            return topLayer == nil && hasGames && (hadTileFocus || isCoverFlow)
        }
        return false
    }
    static func fallbackActivatedGame(games: [GameDetail], selected: GameDetail?, focusID: String?) -> GameDetail? {
        if let focusID {
            guard focusID.hasPrefix("lib.tile.") else { return nil }
            let id = String(focusID.dropFirst("lib.tile.".count))
            return games.first { $0.id == id } ?? selected
        }
        return selected
    }
    static func steppedLandscapeGridGameID(
        games: [GameDetail],
        selectedID: String?,
        focusID: String?,
        action: ShellInput.Action,
        usesLandscapeGrid: Bool,
        columns: Int,
        topLayer: FocusLayer?
    ) -> String? {
        guard topLayer == nil, usesLandscapeGrid, !games.isEmpty,
              let focusID, focusID.hasPrefix("lib.tile.") else {
            return nil
        }
        let tileID = String(focusID.dropFirst("lib.tile.".count))
        let current = games.firstIndex(where: { $0.id == tileID })
            ?? games.firstIndex(where: { $0.id == selectedID })
            ?? 0
        guard let next = LandscapeGridLayout.steppedGridIndex(
            current: current,
            count: games.count,
            columns: columns,
            action: action
        ) else {
            return nil
        }
        return games[next].id
    }
    static func fallbackSteppedGameID(games: [GameDetail], selectedID: String?, focusID: String?, action: ShellInput.Action, isCoverFlow: Bool, topLayer: FocusLayer?, hasTileTargets: Bool) -> String? {
        guard topLayer == nil, !games.isEmpty,
              let index = games.firstIndex(where: { $0.id == selectedID }) ?? (games.isEmpty ? nil : 0) else {
            return nil
        }
        if isCoverFlow, (action == .left || action == .right), focusID?.hasPrefix("lib.tile.") == true {
            let next = min(games.count - 1, max(0, index + (action == .left ? -1 : 1)))
            return games[next].id
        }
        if !hasTileTargets, (action == .left || action == .right || action == .up || action == .down),
           focusID == nil || focusID?.hasPrefix("lib.tile.") == true {
            let delta = (action == .left || action == .up) ? -1 : 1
            let next = min(games.count - 1, max(0, index + delta))
            return games[next].id
        }
        return nil
    }
    /// The dialog or panel on top, in the order of `FocusLayer`.
    var topLayer: FocusLayer? {
        if activeCoverCrop != nil { return .coverCrop }
        if buttonTestOpen { return .buttonTest }
        if padMapping != nil { return .padMapping }
        if keyMapping != nil { return .keyMapping }
        if choice != nil { return .choice }
        if touchLayout != nil { return .touchLayout }
        if cheatsGameID != nil { return .cheats }
        if playersOpen { return .players }
        if activityLogOpen { return .activityLog }
        if controllersOpen { return .controllers }
        if shellSettingsOpen { return .shellSettings }
        if helpGameID != nil { return .help }
        if saveImportPrompt != nil { return .saveImport }
        if restoreBackupGameID != nil { return .restoreBackup }
        if homeScreenGameID != nil { return .homeScreen }
        if deleteGameID != nil { return .delete }
        if settingsOpen { return .settings }
        return nil
    }
    var orderedSettingsRowIDs: [String] {
        guard topLayer == .settings, let selected else { return [] }
        return GameDetailView.orderedFocusRowIDs(
            detail: selected,
            showsCheats: actions.supportsCheats,
            showsSaves: actions.supportsSaves,
            showsHomeScreen: actions.supportsHomeScreen,
            showsChangeCover: actions.supportsCustomCover,
            showsDelete: true
        )
    }
    func isKnownSettingsRowFocus(_ id: String?) -> Bool {
        guard topLayer == .settings, let id, id.hasPrefix("set.") else { return false }
        if id == "set.back" || id == "set.play" { return false }
        return orderedSettingsRowIDs.contains(GameDetailView.focusRowID(for: id))
    }
    static func navigationCandidates(activeTargets: [FocusTarget], usesCoverFlowDeck: Bool, selectedID: String?) -> [FocusTarget] {
        usesCoverFlowDeck
            ? activeTargets.filter { !$0.id.hasPrefix("lib.tile.") || $0.id == "lib.tile.\(selectedID ?? "")" }
            : activeTargets
    }
    func move(_ action: ShellInput.Action) {
        let candidates = Self.navigationCandidates(activeTargets: activeTargets, usesCoverFlowDeck: usesCoverFlowDeck, selectedID: selected?.id)
        let current = focus.id
        if topLayer == .settings, (action == .down || action == .up) {
            let ordered = orderedSettingsRowIDs
            let originPresent = current.map { id in candidates.contains { $0.id == id } } ?? false
            if !originPresent {
                if let stepped = GameDetailView.fallbackVerticalTarget(from: current, action: action, orderedRows: ordered) {
                    focus.id = stepped
                    return
                }
            } else {
                let next = FocusNavigation.next(from: current, action: action, targets: candidates)
                if next != current {
                    focus.id = next
                    return
                }
                if let stepped = GameDetailView.fallbackVerticalTarget(from: current, action: action, orderedRows: ordered) {
                    focus.id = stepped
                    return
                }
                return
            }
        }
        focus.id = FocusNavigation.next(from: current, action: action, targets: candidates)
        if let id = focus.id, id.hasPrefix("lib.tile.") { select(String(id.dropFirst("lib.tile.".count))) }
    }
    var defaultFocus: String? {
        if activeCoverCrop != nil { return "crp.done" }
        if buttonTestOpen { return "test.close" }
        if let padMapping { return padMapping.row == nil ? "map.close" : "map.back" }
        if let keyMapping { return keyMapping.row == nil ? "kmap.close" : "kmap.back" }
        if let choice { return "pick." + choice.row.value }
        if touchLayout != nil { return activeTargets.contains { $0.id == "lay.done" } ? "lay.done" : "lay.back" }
        if helpGameID != nil { return "help.done" }
        if saveImportPrompt != nil { return "svi.cancel" }
        if cheatsGameID != nil { return "cht.close" }
        if restoreBackupGameID != nil { return "rst.cancel" }
        if homeScreenGameID != nil { return "hsc.save" }
        if deleteGameID != nil { return "del.cancel" }
        if playersOpen { return "ply.close" }
        if activityLogOpen { return "act.close" }
        if controllersOpen { return "ctl.close" }
        if shellSettingsOpen { return "shs.close" }
        if settingsOpen { return "set.back" }
        return selected.map { "lib.tile.\($0.id)" } ?? "lib.empty.settings"
    }
}
