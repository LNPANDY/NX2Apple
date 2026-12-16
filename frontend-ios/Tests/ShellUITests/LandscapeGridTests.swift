import CoreGraphics
import Foundation
import Testing
@testable import ShellUI

@MainActor @Suite struct LandscapeGridTests {
    @Test func landscapeLibraryModePersistsAndFallsBackCleanly() {
        let defaults = TestDefaults.make("shellui-landscape-mode")
        let store = ShellSettingsStore(defaults: defaults)

        #expect(store.landscapeLibraryMode == .coverFlow)
        #expect(defaults.object(forKey: ShellSettingsStore.landscapeLibraryModeKey) == nil)

        store.storeLandscapeLibraryMode(.grid)
        #expect(store.landscapeLibraryMode == .grid)
        #expect(defaults.string(forKey: ShellSettingsStore.landscapeLibraryModeKey) == "grid")
        #expect(ShellSettingsStore(defaults: defaults).landscapeLibraryMode == .grid)

        // Storing the default removes the key to keep defaults clean.
        store.storeLandscapeLibraryMode(.coverFlow)
        #expect(store.landscapeLibraryMode == .coverFlow)
        #expect(defaults.object(forKey: ShellSettingsStore.landscapeLibraryModeKey) == nil)

        // Unknown values fall back to Cover Flow.
        defaults.set("unknown-layout", forKey: ShellSettingsStore.landscapeLibraryModeKey)
        #expect(store.landscapeLibraryMode == .coverFlow)
    }

    @Test func landscapeGridLayoutColumnsRespectWidthAndAccessibilitySize() {
        // Narrow landscape widths step down gracefully.
        #expect(LandscapeGridLayout.columns(width: 480, accessibilityText: false) == 4)
        #expect(LandscapeGridLayout.columns(width: 559, accessibilityText: false) == 4)
        #expect(LandscapeGridLayout.columns(width: 560, accessibilityText: false) == 5)
        #expect(LandscapeGridLayout.columns(width: 679, accessibilityText: false) == 5)

        // Standard iPhone landscape safe-area widths use 6 columns (Switch All Software density).
        #expect(LandscapeGridLayout.columns(width: 680, accessibilityText: false) == 6)
        #expect(LandscapeGridLayout.columns(width: 750, accessibilityText: false) == 6)
        #expect(LandscapeGridLayout.columns(width: 850, accessibilityText: false) == 6)

        // iPad landscape uses 6 to 7 columns.
        #expect(LandscapeGridLayout.columns(width: 960, accessibilityText: false) == 6)
        #expect(LandscapeGridLayout.columns(width: 1080, accessibilityText: false) == 7)
        #expect(LandscapeGridLayout.columns(width: 1366, accessibilityText: false) == 7)

        // Accessibility text sizes use 3 to 4 columns.
        #expect(LandscapeGridLayout.columns(width: 700, accessibilityText: true) == 3)
        #expect(LandscapeGridLayout.columns(width: 799, accessibilityText: true) == 3)
        #expect(LandscapeGridLayout.columns(width: 800, accessibilityText: true) == 4)
        #expect(LandscapeGridLayout.columns(width: 1200, accessibilityText: true) == 4)

        // Degenerate inputs stay safe and bounded.
        #expect(LandscapeGridLayout.columns(width: 0, accessibilityText: false) == 4)
        #expect(LandscapeGridLayout.columns(width: -100, accessibilityText: false) == 4)
        #expect(LandscapeGridLayout.columns(width: .nan, accessibilityText: false) == 4)
        #expect(LandscapeGridLayout.columns(width: .infinity, accessibilityText: true) == 3)

        // Spacing and corner radii step up for iPad widths.
        #expect(LandscapeGridLayout.spacing(width: 750) == 12)
        #expect(LandscapeGridLayout.spacing(width: 960) == 16)
        #expect(LandscapeGridLayout.cornerRadius(width: 750) == 12)
        #expect(LandscapeGridLayout.cornerRadius(width: 1024) == 14)
    }

    @Test func gridModeDisablesCoverFlowDeckFilteringAndAllows2DFocusNavigation() {
        #expect(LibraryView.usesCoverFlowDeck(layout: .coverFlow(regular: false), mode: .coverFlow))
        #expect(LibraryView.usesCoverFlowDeck(layout: .coverFlow(regular: true), mode: .coverFlow))
        #expect(!LibraryView.usesCoverFlowDeck(layout: .coverFlow(regular: false), mode: .grid))
        #expect(!LibraryView.usesCoverFlowDeck(layout: .coverFlow(regular: true), mode: .grid))
        #expect(!LibraryView.usesCoverFlowDeck(layout: .grid, mode: .coverFlow))
        #expect(!LibraryView.usesCoverFlowDeck(layout: .column, mode: .coverFlow))

        // 2 rows x 3 columns of square tiles plus top toolbar toggle and bottom dock actions.
        let targets: [FocusTarget] = [
            FocusTarget(id: "lib.viewMode", frame: CGRect(x: 260, y: 12, width: 64, height: 32), activate: {}),
            FocusTarget(id: "lib.tile.g0", frame: CGRect(x: 20, y: 70, width: 100, height: 100), activate: {}),
            FocusTarget(id: "lib.tile.g1", frame: CGRect(x: 132, y: 70, width: 100, height: 100), activate: {}),
            FocusTarget(id: "lib.tile.g2", frame: CGRect(x: 244, y: 70, width: 100, height: 100), activate: {}),
            FocusTarget(id: "lib.tile.g3", frame: CGRect(x: 20, y: 182, width: 100, height: 100), activate: {}),
            FocusTarget(id: "lib.tile.g4", frame: CGRect(x: 132, y: 182, width: 100, height: 100), activate: {}),
            FocusTarget(id: "lib.tile.g5", frame: CGRect(x: 244, y: 182, width: 100, height: 100), activate: {}),
            FocusTarget(id: "lib.play", frame: CGRect(x: 200, y: 310, width: 96, height: 36), activate: {}),
            FocusTarget(id: "lib.settings", frame: CGRect(x: 304, y: 310, width: 36, height: 36), activate: {}),
        ]

        // Cover Flow deck filters out side tiles, keeping only the centred tile and non-tile controls.
        let deckCandidates = LibraryView.navigationCandidates(activeTargets: targets, usesCoverFlowDeck: true, selectedID: "g1")
        #expect(Set(deckCandidates.map(\.id)) == ["lib.viewMode", "lib.tile.g1", "lib.play", "lib.settings"])

        // Grid mode preserves every tile so FocusNavigation traverses all four directions natively.
        let gridCandidates = LibraryView.navigationCandidates(activeTargets: targets, usesCoverFlowDeck: false, selectedID: "g0")
        #expect(gridCandidates.count == targets.count)
        #expect(FocusNavigation.next(from: "lib.tile.g0", action: .right, targets: gridCandidates) == "lib.tile.g1")
        #expect(FocusNavigation.next(from: "lib.tile.g1", action: .down, targets: gridCandidates) == "lib.tile.g4")
        #expect(FocusNavigation.next(from: "lib.tile.g4", action: .left, targets: gridCandidates) == "lib.tile.g3")
        #expect(FocusNavigation.next(from: "lib.tile.g3", action: .up, targets: gridCandidates) == "lib.tile.g0")
        #expect(FocusNavigation.next(from: "lib.tile.g2", action: .up, targets: gridCandidates) == "lib.viewMode")
        #expect(FocusNavigation.next(from: "lib.tile.g4", action: .down, targets: gridCandidates) == "lib.play")
        #expect(FocusNavigation.next(from: "lib.tile.g5", action: .down, targets: gridCandidates) == "lib.settings")
        #expect(FocusNavigation.next(from: "lib.settings", action: .left, targets: gridCandidates) == "lib.play")

        // When tile targets exist in grid mode, fallbackSteppedGameID defers to 2D spatial FocusNavigation.
        let games = (0..<6).map { GameDetail(game: GameTile(id: "g\($0)", title: "Game \($0)")) }
        #expect(LibraryView.fallbackSteppedGameID(
            games: games,
            selectedID: "g0",
            focusID: "lib.tile.g0",
            action: .right,
            isCoverFlow: false,
            topLayer: nil,
            hasTileTargets: true
        ) == nil)
    }

    @Test func steppedGridIndexReachesOffScreenRowsClampsPartialRowsAndReleasesTopEdge() {
        // 18 games across 3 rows of 6 columns: step down from row 0 through off-screen row 2.
        #expect(LandscapeGridLayout.steppedGridIndex(current: 0, count: 18, columns: 6, action: .down) == 6)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 6, count: 18, columns: 6, action: .down) == 12)
        // Bottom row pressing down returns nil to allow spatial handoff.
        #expect(LandscapeGridLayout.steppedGridIndex(current: 12, count: 18, columns: 6, action: .down) == nil)
        // Top row pressing up returns nil so FocusNavigation hands focus to the top toolbar.
        #expect(LandscapeGridLayout.steppedGridIndex(current: 0, count: 18, columns: 6, action: .up) == nil)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 5, count: 18, columns: 6, action: .up) == nil)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 12, count: 18, columns: 6, action: .up) == 6)

        // Row edges stay within the current row instead of wrapping or leaking out.
        #expect(LandscapeGridLayout.steppedGridIndex(current: 0, count: 18, columns: 6, action: .left) == 0)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 6, count: 18, columns: 6, action: .left) == 6)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 5, count: 18, columns: 6, action: .right) == 5)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 4, count: 18, columns: 6, action: .right) == 5)

        // Partial last row (14 games in 6 columns -> rows: 0..5, 6..11, 12..13):
        // pressing down from column 5 on row 1 clamps cleanly to the last item (index 13).
        #expect(LandscapeGridLayout.steppedGridIndex(current: 11, count: 14, columns: 6, action: .down) == 13)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 13, count: 14, columns: 6, action: .right) == 13)
        #expect(LandscapeGridLayout.steppedGridIndex(current: 13, count: 14, columns: 6, action: .up) == 7)

        // LibraryView integration helper steps across off-screen rows and respects toolbar focus and sheets.
        let games = (0..<18).map { GameDetail(game: GameTile(id: "g\($0)", title: "Game \($0)")) }
        #expect(LibraryView.usesLandscapeGrid(layout: .coverFlow(regular: false), mode: .grid))
        #expect(!LibraryView.usesLandscapeGrid(layout: .coverFlow(regular: false), mode: .coverFlow))
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games, selectedID: "g2", focusID: "lib.tile.g2", action: .down,
            usesLandscapeGrid: true, columns: 6, topLayer: nil
        ) == "g8")
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games, selectedID: "g8", focusID: "lib.tile.g8", action: .down,
            usesLandscapeGrid: true, columns: 6, topLayer: nil
        ) == "g14")
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games, selectedID: "g2", focusID: "lib.tile.g2", action: .up,
            usesLandscapeGrid: true, columns: 6, topLayer: nil
        ) == nil)
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games, selectedID: "g2", focusID: "lib.viewMode", action: .down,
            usesLandscapeGrid: true, columns: 6, topLayer: nil
        ) == nil)
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games, selectedID: "g2", focusID: "lib.tile.g2", action: .down,
            usesLandscapeGrid: true, columns: 6, topLayer: .settings
        ) == nil)
    }

    @Test func landscapeGridViewAndLibraryInitAcceptGridMode() {
        let games = [
            GameDetail(game: GameTile(id: "g1", title: "Orbit", state: .playable, recentlyPlayed: "Played today")),
            GameDetail(game: GameTile(id: "g2", title: "Starlight", state: .needsGameData)),
        ]
        let gridA = LandscapeGridView(
            games: games,
            selected: games[0],
            controllers: 0,
            showsHints: false,
            select: { _ in },
            primary: { _ in },
            openSettings: {},
            openControllers: {},
            openShellSettings: {},
            toggleLayoutMode: {}
        )
        let gridB = LandscapeGridView(
            games: games,
            selected: games[0],
            controllers: 0,
            showsHints: false,
            select: { _ in },
            primary: { _ in },
            openSettings: {},
            openControllers: {},
            openShellSettings: {},
            toggleLayoutMode: {}
        )
        let gridC = LandscapeGridView(
            games: games,
            selected: games[1],
            controllers: 0,
            showsHints: false,
            select: { _ in },
            primary: { _ in },
            openSettings: {},
            openControllers: {},
            openShellSettings: {},
            toggleLayoutMode: {}
        )
        #expect(gridA == gridB)
        #expect(gridA != gridC)

        _ = LibraryView(games: games, initialLandscapeMode: .grid)
    }

    @Test func touchSelectSynchronizesTileFocusAndControllerReturnAlignsWithSelection() {
        let games = (0..<12).map { GameDetail(game: GameTile(id: "g\($0)", title: "Game \($0)")) }

        // Selecting a tile over the library updates focus to that tile; sheets leave focus untouched.
        #expect(LibraryView.selectionFocusID(for: "g5", topLayer: nil, currentFocusID: "lib.tile.g0") == "lib.tile.g5")
        #expect(LibraryView.selectionFocusID(for: "g5", topLayer: .settings, currentFocusID: "set.back") == "set.back")

        // Returning from touch mode aligns stale controller focus to the currently selected game.
        let synced = LibraryView.reconciledTouchReturnFocusID(
            topLayer: nil,
            wasTouchMode: true,
            currentFocusID: "lib.tile.g0",
            selectedID: "g5"
        )
        #expect(synced == "lib.tile.g5")
        // Stepping right from the reconciled focus advances from g5 -> g6 instead of jumping back to g1.
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games,
            selectedID: "g5",
            focusID: synced,
            action: .right,
            usesLandscapeGrid: true,
            columns: 6,
            topLayer: nil
        ) == "g5") // end of row 0 clamps to g5
        #expect(LibraryView.steppedLandscapeGridGameID(
            games: games,
            selectedID: "g5",
            focusID: synced,
            action: .down,
            usesLandscapeGrid: true,
            columns: 6,
            topLayer: nil
        ) == "g11")
        // Pressing A activates the currently selected game rather than stale g0.
        #expect(LibraryView.fallbackActivatedGame(games: games, selected: games[5], focusID: synced)?.id == "g5")

        // Already in controller mode or under a sheet preserves current focus.
        #expect(LibraryView.reconciledTouchReturnFocusID(
            topLayer: nil,
            wasTouchMode: false,
            currentFocusID: "lib.settings",
            selectedID: "g5"
        ) == "lib.settings")
        #expect(LibraryView.reconciledTouchReturnFocusID(
            topLayer: .settings,
            wasTouchMode: true,
            currentFocusID: "set.back",
            selectedID: "g5"
        ) == "set.back")
    }

    @Test func dockSettingsButtonStaysAvailableForAllStatesWith44ptHitTarget() {
        let states: [GameState] = [
            .playable,
            .needsGameData,
            .needsDataUpdate(staleChain: false),
            .joiningGameData(percent: 50, doneSize: "1 GB", totalSize: "2 GB"),
            .needsAppUpdate,
            .broken(reason: "Missing manifest"),
        ]
        for state in states {
            #expect(LandscapeGridLayout.showsDockSettingsButton(for: state))
        }
        #expect(LandscapeGridLayout.dockButtonMinHitSize >= 44)
    }

    @Test func portraitLibraryFocusScrollIgnoresHiddenTouchDrivenFocusUpdates() {
        // Touch selection sets focus.id while focus.visible is false; portrait must not jump-scroll away from Recently played or menus.
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.tile.g5", visible: false) == nil)
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.recent.g5", visible: false) == nil)
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.recent.g5.play", visible: false) == nil)

        // Controller/keyboard navigation (focus.visible == true) still scrolls to the focused tile or recent row.
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.tile.g5", visible: true) == .tile("g5"))
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.recent.g5", visible: true) == .recent("lib.recent.g5"))
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.recent.g5.play", visible: true) == .recent("lib.recent.g5"))
        #expect(PortraitLibrary.focusScrollTarget(for: "lib.settings", visible: true) == nil)
    }

    @Test func landscapeModeToggleUsesSingleIconConsistentWithNativeToolbar() throws {
        #expect(LandscapeModeToggleButton.symbol(for: .coverFlow) == "square.grid.2x2")
        #expect(LandscapeModeToggleButton.symbol(for: .grid) == "rectangle.stack")

        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let shellUIDir = testsDir
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/ShellUI", isDirectory: true)
        let librarySource = try String(contentsOf: shellUIDir.appendingPathComponent("LibraryView.swift"), encoding: .utf8)
        let gridSource = try String(contentsOf: shellUIDir.appendingPathComponent("LandscapeGridView.swift"), encoding: .utf8)

        #expect(librarySource.contains("libraryActions.first(where: { $0.id == \"library.viewMode\" })"))
        #expect(!librarySource.contains("LandscapeModeToggleButton("))
        #expect(gridSource.contains(".buttonStyle(ChipButtonStyle())"))
        #expect(!gridSource.contains("Capsule().fill(ShellPalette.cream)"))
    }
}
