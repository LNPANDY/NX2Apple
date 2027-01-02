import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXModel
@testable import NXLauncher

@MainActor final class MovedBuildDestinationTests: IsolatedDefaultsTestCase {
    private var temporary: URL!
    private let fm = FileManager.default
    private let tid = "0400C3F00006E000"

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporary = fm.temporaryDirectory.appendingPathComponent("nx-moved-dest-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporary {
            try? fm.removeItem(at: temporary)
        }
        try super.tearDownWithError()
    }

    private final class NoopRunningProcess: RunningProcess {
        var processIdentifier: Int32 { 0 }
        var isRunning: Bool { false }
    }

    private final class NoopProcessRunner: ProcessRunner, @unchecked Sendable {
        func capture(_ launch: ProcessLaunch) -> ProcessResult { ProcessResult(status: 0, out: "") }
        func stream(_ launch: ProcessLaunch, line: @escaping (String) -> Void) -> Bool { true }
        func streamLines(_ launch: ProcessLaunch, started: @escaping (RunningProcess) -> Void, line: @escaping (String) -> Void) -> ProcessResult {
            ProcessResult(status: 0, out: "")
        }
        func start(_ launch: ProcessLaunch, onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> RunningProcess {
            DispatchQueue.global(qos: .userInitiated).async { onExit(0) }
            return NoopRunningProcess()
        }
    }

    private func makeStores() -> LauncherStores {
        LauncherStores(runner: NoopProcessRunner(), xcrun: "/usr/bin/true", defaults: testDefaults)
    }

    private func makeMacApp(in directory: URL, titleID: String, name: String) throws -> URL {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = directory.appendingPathComponent(name + ".app")
        let exeDir = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: exeDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: exeDir.appendingPathComponent("nxnative"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        try fm.createSymbolicLink(at: exeDir.appendingPathComponent("dmhost"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let info: [String: Any] = [
            "DMTitleID": titleID,
            "CFBundleDisplayName": name,
            "CFBundleExecutable": "nxnative",
            "CFBundleIdentifier": "org.example.test." + titleID.lowercased(),
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    func testResolvedOutputDirectoryPrefersLiveMovedMacAppOverMissingOldDownloadsDir() throws {
        let oldDownloads = temporary.appendingPathComponent("Downloads/Mario Kart World")
        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Mario Kart World")
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Mario Kart World")

        var game = LibraryGame(titleID: tid, name: "Mario Kart World")
        game.outputDirectory = oldDownloads.path
        game.appPath = movedApp.path
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: movedApp.path
        )

        let resolved = ToolsAge.resolvedOutputDirectory(
            for: game,
            libraryFolder: temporary.appendingPathComponent("Documents/NX2Apple").path
        )
        XCTAssertEqual(resolved, newDocs.path)
    }

    func testResolvedOutputDirectoryPrefersLiveMovedMacAppOverStaleSourceFolder() throws {
        let oldDownloads = temporary.appendingPathComponent("Downloads/Donkey Kong Bananza")
        let oldNspFolder = temporary.appendingPathComponent("Downloads/NSPs")
        try fm.createDirectory(at: oldNspFolder, withIntermediateDirectories: true)
        let nsp = oldNspFolder.appendingPathComponent("dkb.nsp")
        try Data("nsp".utf8).write(to: nsp)

        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Donkey Kong Bananza")
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Donkey Kong Bananza")

        var game = LibraryGame(titleID: tid, name: "Donkey Kong Bananza")
        game.outputDirectory = oldDownloads.path
        game.sourceFolder = oldNspFolder.path
        game.inputs = ["base": [nsp.path]]
        game.appPath = movedApp.path
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: movedApp.path
        )

        let resolved = ToolsAge.resolvedOutputDirectory(
            for: game,
            libraryFolder: temporary.appendingPathComponent("Documents/NX2Apple").path
        )
        XCTAssertEqual(resolved, newDocs.path)
    }

    func testResolvedOutputDirectoryKeepsUnmountedExternalVolumePath() {
        var game = LibraryGame(titleID: tid, name: "External")
        game.outputDirectory = "/Volumes/DisconnectedDrive/NX2Apple/Game"

        let resolved = ToolsAge.resolvedOutputDirectory(
            for: game,
            libraryFolder: temporary.path
        )
        XCTAssertEqual(resolved, "/Volumes/DisconnectedDrive/NX2Apple/Game")
    }

    func testResolvedOutputDirectoryFallsBackToLibraryFolderWhenOldDirMissingAndNoLiveApp() throws {
        let oldDownloads = temporary.appendingPathComponent("Downloads/DeletedGame")
        let libraryRoot = temporary.appendingPathComponent("Documents/NX2Apple")
        try fm.createDirectory(at: libraryRoot, withIntermediateDirectories: true)

        var game = LibraryGame(titleID: tid, name: "IOSOnly")
        game.outputDirectory = oldDownloads.path
        game.hasShellFramework = true

        let resolved = ToolsAge.resolvedOutputDirectory(for: game, libraryFolder: libraryRoot.path)
        XCTAssertEqual(resolved, libraryRoot.path)
    }

    func testMergeDiscoveredAppUpdatesOutputDirectoryWhenGameFolderMoved() throws {
        let oldDownloads = temporary.appendingPathComponent("Downloads/Mario Kart World")
        let oldAppPath = oldDownloads.appendingPathComponent("Mario Kart World.app").path
        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Mario Kart World")
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Mario Kart World")

        let library = GameLibrary(file: temporary.appendingPathComponent("library-move.json"), defaults: testDefaults)
        library.applicationFolders = []
        var game = LibraryGame(titleID: tid, name: "Mario Kart World")
        game.outputDirectory = oldDownloads.path
        game.appPath = oldAppPath
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: oldAppPath
        )
        library.upsert(game)

        _ = try library.mergeDiscoveredApp(movedApp)
        XCTAssertEqual(library.games.first?.appPath, movedApp.standardizedFileURL.path)
        XCTAssertEqual(library.games.first?.outputDirectory, newDocs.standardizedFileURL.path)
    }

    func testMergeDiscoveredAppUpdatesOutputDirectoryEvenWhenOldEmptyFolderStillExists() throws {
        let oldDownloads = temporary.appendingPathComponent("Downloads/Mario Kart World")
        try fm.createDirectory(at: oldDownloads, withIntermediateDirectories: true)
        let oldAppPath = oldDownloads.appendingPathComponent("Mario Kart World.app").path
        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Mario Kart World")
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Mario Kart World")

        let library = GameLibrary(file: temporary.appendingPathComponent("library-move-empty.json"), defaults: testDefaults)
        library.applicationFolders = []
        var game = LibraryGame(titleID: tid, name: "Mario Kart World")
        game.outputDirectory = oldDownloads.path
        game.appPath = oldAppPath
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: oldAppPath
        )
        library.upsert(game)

        _ = try library.mergeDiscoveredApp(movedApp)
        XCTAssertEqual(library.games.first?.outputDirectory, newDocs.standardizedFileURL.path)
    }

    func testPruneMissingPathsReplacesDeadOutputDirectoryWithLiveMacAppDir() throws {
        let oldDownloads = temporary.appendingPathComponent("Downloads/Mario Kart World")
        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Mario Kart World")
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Mario Kart World")

        let library = GameLibrary(file: temporary.appendingPathComponent("library-prune.json"), defaults: testDefaults)
        library.applicationFolders = []
        var game = LibraryGame(titleID: tid, name: "Mario Kart World")
        game.outputDirectory = oldDownloads.path
        game.appPath = movedApp.path
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: movedApp.path
        )
        library.upsert(game)

        library.pruneMissingPaths()
        XCTAssertEqual(library.games.first?.outputDirectory, newDocs.standardizedFileURL.path)
    }

    func testRefreshQueueBuilderUsesMovedDestinationInsteadOfDeadOldDir() throws {
        let stores = makeStores()
        let oldDownloads = temporary.appendingPathComponent("Downloads/Mario Kart World")
        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Mario Kart World")
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Mario Kart World")

        var game = LibraryGame(titleID: tid, name: "Mario Kart World")
        game.outputDirectory = oldDownloads.path
        game.appPath = movedApp.path
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: movedApp.path
        )

        let entry = RefreshQueueBuilder.makeEntry(
            game: game,
            target: BuildTarget.mac,
            fastRefresh: true,
            batch: UUID(),
            stores: stores,
            libraryFolder: temporary.appendingPathComponent("Documents/NX2Apple").path
        )
        XCTAssertEqual(entry.outputDirectory, newDocs.path)

        let fullEntry = QueueEntry(game: game, engineID: "eng-1")
        XCTAssertEqual(fullEntry.outputDirectory, newDocs.path)
    }

    func testRebuildModeSheetAllowsChangingDestinationBeforeRebuildStarts() throws {
        let stores = makeStores()
        let oldDownloads = temporary.appendingPathComponent("Downloads/Mario Kart World")
        let newDocs = temporary.appendingPathComponent("Documents/NX2Apple/Mario Kart World")
        let customDest = temporary.appendingPathComponent("Documents/NX2Apple/Custom")
        try fm.createDirectory(at: customDest, withIntermediateDirectories: true)
        let movedApp = try makeMacApp(in: newDocs, titleID: tid, name: "Mario Kart World")

        var game = LibraryGame(titleID: tid, name: "Mario Kart World")
        game.outputDirectory = oldDownloads.path
        game.appPath = movedApp.path
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: movedApp.path
        )

        let library = GameLibrary(file: temporary.appendingPathComponent("lib-sheet-dest.json"), defaults: testDefaults)
        library.applicationFolders = []
        library.upsert(game)
        stores.build.chooseFolder = { customDest.path }

        let pad = PadFocus()
        var changedDest: String?
        let sheet = RebuildModeSheet(
            game: game,
            assessment: nil,
            stores: stores,
            libraryFolder: temporary.appendingPathComponent("Documents/NX2Apple").path,
            onRebuildWithSeed: { _, _ in },
            onChooseImg: { _ in },
            onRebuildFromPackage: { _ in },
            onDestinationChanged: { dir in
                changedDest = dir
                library.setOutputDirectory(dir, for: game.id)
            },
            close: {}
        )
        let host = NSHostingView(rootView: sheet.environmentObject(stores.localizer).environmentObject(pad))
        let win = OffscreenWindow(size: NSSize(width: 620, height: 640))
        win.contentView = host
        win.orderFront(nil)
        defer { win.orderOut(nil); win.contentView = nil; win.close() }

        let deadline = Date().addingTimeInterval(2.5)
        while pad.frame(of: "rebuildMode.destination") == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertNotNil(pad.frame(of: "rebuildMode.destination"))
        pad.focused = "rebuildMode.destination"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(changedDest, customDest.path)
        XCTAssertEqual(library.games.first?.outputDirectory, customDest.path)
    }
}
