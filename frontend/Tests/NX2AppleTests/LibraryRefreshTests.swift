import AppKit
import Combine
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher

@MainActor final class LibraryRefreshTests: IsolatedDefaultsTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-refresh-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func makeApp(titleID: String, name: String, in folder: URL) throws -> URL {
        let app = folder.appendingPathComponent("\(name).app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        for exe in ["nxnative", "dmhost"] {
            try FileManager.default.createSymbolicLink(at: macOS.appendingPathComponent(exe), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        let info: [String: Any] = [
            "DMTitleID": titleID,
            "CFBundleDisplayName": name,
            "CFBundleExecutable": "nxnative",
            "CFBundleIdentifier": TestPreferences.domain(in: root, "refresh"),
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    private func waitForScan(_ library: GameLibrary, _ trigger: () -> Void) {
        let done = expectation(description: "library scan completes")
        let token = library.$scanning.dropFirst().filter { !$0 }.first().sink { _ in done.fulfill() }
        trigger()
        wait(for: [done], timeout: 5.0)
        token.cancel()
    }

    func testCommandROnLibraryWithConfiguredFolderTriggersRescan() throws {
        let gamesDir = root.appendingPathComponent("Games", isDirectory: true)
        try FileManager.default.createDirectory(at: gamesDir, withIntermediateDirectories: true)
        let stores = LauncherStores(defaults: testDefaults)
        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.applicationFolders = []
        waitForScan(library) { library.setFolder(gamesDir) }
        XCTAssertTrue(library.games.isEmpty)

        // Add a new NSP externally after initial scan.
        try Data([0]).write(to: gamesDir.appendingPathComponent("Celeste [01002B30028F6000][v0].nsp"))

        let window = OffscreenWindow(size: NSSize(width: 1100, height: 800))
        let host = NSHostingView(rootView: LauncherView(stores: stores, library: library, initialPage: .library, performStartupChecks: false))
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let cmdR = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "r",
            charactersIgnoringModifiers: "r",
            isARepeat: false,
            keyCode: 15
        ))
        let done = expectation(description: "Cmd+R rescan completes")
        let token = library.$scanning.dropFirst().filter { !$0 }.first().sink { _ in done.fulfill() }
        XCTAssertTrue(window.performKeyEquivalent(with: cmdR))
        wait(for: [done], timeout: 5.0)
        token.cancel()

        XCTAssertEqual(library.games.map(\.titleID), ["01002B30028F6000"])
    }

    func testMinimumWidthToolbarWithRefreshButtonKeepsControlsOnOneLine() throws {
        let gamesDir = root.appendingPathComponent("Games", isDirectory: true)
        try FileManager.default.createDirectory(at: gamesDir, withIntermediateDirectories: true)
        let stores = LauncherStores(defaults: testDefaults)
        stores.build.lang = Lang("fr")
        stores.appUpdates.update = .init(tag: "v9.9.9", url: "", digest: nil)
        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.applicationFolders = []
        library.setFoldersForGallery([gamesDir.path])

        let pad = PadFocus()
        let view = LauncherView(stores: stores, library: library, performStartupChecks: false, search: "zel", padFocus: pad)
        let window = OffscreenWindow(size: NSSize(width: 1440, height: 680))
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let singleLine = try XCTUnwrap(pad.frames["main"])
        window.setContentSize(NSSize(width: 900, height: 680))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let targets = try XCTUnwrap(pad.frames["main"])
        for id in ["tab.library", "tab.builds", "tab.friends", "top.rescan", "top.update", "top.settings"] {
            let frame = try XCTUnwrap(targets.first { $0.id == id }?.frame, id)
            let wide = try XCTUnwrap(singleLine.first { $0.id == id }?.frame, id)
            XCTAssertLessThanOrEqual(frame.height, wide.height + 1, "The top bar should fit a single line: " + id)
            XCTAssertLessThanOrEqual(frame.maxX, 900, id)
        }
        pad.show(default: "tab.builds")
        pad.horizontal(1)
        XCTAssertEqual(pad.focused, "tab.friends")
        pad.horizontal(1)
        XCTAssertEqual(pad.focused, "top.rescan")
        pad.horizontal(1)
        XCTAssertEqual(pad.focused, "top.update")
        pad.horizontal(1)
        XCTAssertEqual(pad.focused, "top.settings")
    }

    func testMovingPackageIntoSubfolderRepairsInputsOnRescan() throws {
        let gamesDir = root.appendingPathComponent("Games", isDirectory: true)
        let oldSub = gamesDir.appendingPathComponent("OldFolder", isDirectory: true)
        let newSub = gamesDir.appendingPathComponent("NewFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: oldSub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newSub, withIntermediateDirectories: true)

        let oldNSP = oldSub.appendingPathComponent("Hades [0100535012974000][v0].nsp")
        let newNSP = newSub.appendingPathComponent("Hades [0100535012974000][v0].nsp")
        try Data([0]).write(to: oldNSP)

        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.applicationFolders = []
        waitForScan(library) { library.setFolder(gamesDir) }
        XCTAssertEqual(library.games.count, 1)
        XCTAssertEqual(library.artworkState(for: library.games[0]).attention, .notBuilt)

        try FileManager.default.moveItem(at: oldNSP, to: newNSP)
        library.invalidateArtworkStates()
        XCTAssertEqual(library.artworkState(for: library.games[0]).attention, .missingData)

        waitForScan(library) { library.rescan(repo: root.path) }
        let repaired = try XCTUnwrap(library.games.first)
        XCTAssertEqual(
            URL(fileURLWithPath: repaired.inputs["base"]?.first ?? "").resolvingSymlinksInPath().path,
            newNSP.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(
            URL(fileURLWithPath: repaired.sourceFolder).resolvingSymlinksInPath().path,
            newSub.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(library.artworkState(for: repaired).attention, .notBuilt)
    }

    func testDeletingUnbuiltPackageRemovesStaleEntryWhileKeepingBuiltAndUnmountedGames() throws {
        let gamesDir = root.appendingPathComponent("Games", isDirectory: true)
        try FileManager.default.createDirectory(at: gamesDir, withIntermediateDirectories: true)
        let unbuiltNSP = gamesDir.appendingPathComponent("Celeste [01002B30028F6000][v0].nsp")
        let builtNSP = gamesDir.appendingPathComponent("Hades [0100535012974000][v0].nsp")
        try Data([0]).write(to: unbuiltNSP)
        try Data([0]).write(to: builtNSP)
        _ = try makeApp(titleID: "0100535012974000", name: "Hades", in: gamesDir)

        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.applicationFolders = []
        waitForScan(library) { library.setFolder(gamesDir) }
        XCTAssertEqual(Set(library.games.map(\.titleID)), ["01002B30028F6000", "0100535012974000"])

        var away = LibraryGame(titleID: "0100000000009999", name: "Away Game")
        away.inputs["base"] = ["/Volumes/NX-Unmounted-Test-Drive/Away [0100000000009999][v0].nsp"]
        library.upsert(away)

        try FileManager.default.removeItem(at: unbuiltNSP)
        try FileManager.default.removeItem(at: builtNSP)
        waitForScan(library) { library.rescan(repo: root.path) }

        XCTAssertNil(library.games.first { $0.titleID == "01002B30028F6000" }, "Deleted unbuilt game in scanned root should be pruned")
        let built = try XCTUnwrap(library.games.first { $0.titleID == "0100535012974000" })
        XCTAssertTrue(built.isReady, "Built .app should keep the game in the library even if source NSP was deleted")
        XCTAssertTrue(built.inputs["base", default: []].isEmpty)

        let keptAway = try XCTUnwrap(library.games.first { $0.titleID == "0100000000009999" })
        XCTAssertEqual(keptAway.inputs["base"], ["/Volumes/NX-Unmounted-Test-Drive/Away [0100000000009999][v0].nsp"])
    }

    func testDiscoverIfStaleRespectsCooldownAndAutoRescanGuard() throws {
        let gamesDir = root.appendingPathComponent("Games", isDirectory: true)
        try FileManager.default.createDirectory(at: gamesDir, withIntermediateDirectories: true)
        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.applicationFolders = []
        waitForScan(library) { library.setFolder(gamesDir) }

        library.lastScanCompletedAt = Date()
        library.discoverIfStale(minInterval: 5.0, now: Date(), repo: root.path)
        XCTAssertFalse(library.scanning, "Cooldown should suppress immediate redundant rescan")

        library.shouldAutoRescan = { false }
        library.discoverIfStale(minInterval: 0.0, now: Date().addingTimeInterval(10), repo: root.path)
        XCTAssertFalse(library.scanning, "Guard returning false (e.g. build running) should skip auto rescan")

        library.shouldAutoRescan = { true }
        waitForScan(library) {
            library.discoverIfStale(minInterval: 3.0, now: Date().addingTimeInterval(10), repo: root.path)
        }
    }

    func testAutomaticDiscoverPreservesDismissedBannerWhileManualRescanRearmsIt() throws {
        let gamesDir = root.appendingPathComponent("Games", isDirectory: true)
        try FileManager.default.createDirectory(at: gamesDir, withIntermediateDirectories: true)
        try Data("rar".utf8).write(to: gamesDir.appendingPathComponent("Game.rar"))

        let library = GameLibrary(file: root.appendingPathComponent("library.json"), defaults: testDefaults)
        library.applicationFolders = []
        waitForScan(library) { library.setFolder(gamesDir) }
        XCTAssertTrue(library.showsSkippedBanner)

        library.dismissSkippedBanner()
        XCTAssertFalse(library.showsSkippedBanner)

        waitForScan(library) { library.discover(repo: root.path) }
        XCTAssertFalse(library.showsSkippedBanner, "Automatic rediscovery keeps dismissed skipped banner hidden")

        waitForScan(library) { library.rescan(repo: root.path) }
        XCTAssertTrue(library.showsSkippedBanner, "Manual rescan re-arms the skipped banner")
    }
}
