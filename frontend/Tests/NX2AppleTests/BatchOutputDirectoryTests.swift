import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXModel
@testable import NXLauncher

@MainActor final class BatchOutputDirectoryTests: IsolatedDefaultsTestCase {
    private var temporary: URL!
    private let fm = FileManager.default
    private let tid = "0100152000022000"

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporary = fm.temporaryDirectory.appendingPathComponent("nx-batch-out-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporary {
            try? fm.removeItem(at: temporary)
        }
        try super.tearDownWithError()
    }

    private static func canon(_ path: String) -> String {
        path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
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

    func testScannedUnbuiltExternalGameUsesDefaultGamesFolderForBatchQueue() throws {
        let defaultGamesDir = temporary.appendingPathComponent("LocalGames")
        let externalDriveDir = temporary.appendingPathComponent("ExternalDrive/SwitchROMs/MarioKart")
        try fm.createDirectory(at: defaultGamesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDriveDir, withIntermediateDirectories: true)
        let nsp = externalDriveDir.appendingPathComponent("Mario Kart 8 [0100152000022000][v0].nsp")
        try Data([0]).write(to: nsp)

        let scanned = GameLibrary.sourceGames(in: temporary.appendingPathComponent("ExternalDrive"), repo: "")
        let game = try XCTUnwrap(scanned.first { $0.titleID == tid })
        XCTAssertTrue(game.outputDirectory.isEmpty)

        let entry = QueueEntry(
            game: game,
            engineID: "eng-1",
            target: BuildTarget.mac,
            libraryFolder: defaultGamesDir.path
        )
        XCTAssertEqual(Self.canon(entry.outputDirectory), Self.canon(defaultGamesDir.path))
    }

    func testScannedUnbuiltGameFallsBackToSourceFolderWhenDefaultGamesFolderMissing() throws {
        let missingDefault = temporary.appendingPathComponent("DoesNotExist")
        let externalDriveDir = temporary.appendingPathComponent("ExternalDrive/SwitchROMs/MarioKart")
        try fm.createDirectory(at: externalDriveDir, withIntermediateDirectories: true)
        let nsp = externalDriveDir.appendingPathComponent("Mario Kart 8 [0100152000022000][v0].nsp")
        try Data([0]).write(to: nsp)

        let scanned = GameLibrary.sourceGames(in: temporary.appendingPathComponent("ExternalDrive"), repo: "")
        let game = try XCTUnwrap(scanned.first { $0.titleID == tid })

        let entryMissing = QueueEntry(
            game: game,
            engineID: "eng-1",
            target: BuildTarget.mac,
            libraryFolder: missingDefault.path
        )
        XCTAssertEqual(Self.canon(entryMissing.outputDirectory), Self.canon(externalDriveDir.path))

        let entryEmpty = QueueEntry(
            game: game,
            engineID: "eng-1",
            target: BuildTarget.mac,
            libraryFolder: ""
        )
        XCTAssertEqual(Self.canon(entryEmpty.outputDirectory), Self.canon(externalDriveDir.path))
    }

    func testBuiltGameRebuildStaysInPlaceEvenWhenDefaultGamesFolderIsSet() throws {
        let defaultGamesDir = temporary.appendingPathComponent("LocalGames")
        let movedBuiltDir = temporary.appendingPathComponent("CustomBuilt/MarioKart")
        let externalDriveDir = temporary.appendingPathComponent("ExternalDrive/MarioKart")
        try fm.createDirectory(at: defaultGamesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDriveDir, withIntermediateDirectories: true)
        let nsp = externalDriveDir.appendingPathComponent("Mario Kart 8 [0100152000022000][v0].nsp")
        try Data([0]).write(to: nsp)
        let movedApp = try makeMacApp(in: movedBuiltDir, titleID: tid, name: "Mario Kart 8")

        var game = LibraryGame(titleID: tid, name: "Mario Kart 8")
        game.sourceFolder = externalDriveDir.path
        game.inputs = ["base": [nsp.path]]
        game.appPath = movedApp.path
        game.macBuilds[EngineUpstreamKind.nxnative.rawValue] = LibraryMacBuild(
            upstream: .nxnative,
            appPath: movedApp.path
        )

        let entry = QueueEntry(
            game: game,
            engineID: "eng-1",
            target: BuildTarget.mac,
            libraryFolder: defaultGamesDir.path
        )
        XCTAssertEqual(Self.canon(entry.outputDirectory), Self.canon(movedBuiltDir.path))
    }

    func testManuallyChosenOutputDirectoryIsPreservedOverDefaultGamesFolder() throws {
        let defaultGamesDir = temporary.appendingPathComponent("LocalGames")
        let manualOutDir = temporary.appendingPathComponent("ManualOut")
        let externalDriveDir = temporary.appendingPathComponent("ExternalDrive/MarioKart")
        try fm.createDirectory(at: defaultGamesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: manualOutDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDriveDir, withIntermediateDirectories: true)
        let nsp = externalDriveDir.appendingPathComponent("Mario Kart 8 [0100152000022000][v0].nsp")
        try Data([0]).write(to: nsp)

        var game = LibraryGame(titleID: tid, name: "Mario Kart 8")
        game.sourceFolder = externalDriveDir.path
        game.inputs = ["base": [nsp.path]]
        game.outputDirectory = manualOutDir.path

        let entry = QueueEntry(
            game: game,
            engineID: "eng-1",
            target: BuildTarget.mac,
            libraryFolder: defaultGamesDir.path
        )
        XCTAssertEqual(Self.canon(entry.outputDirectory), Self.canon(manualOutDir.path))
    }

    func testBuiltIOSArchiveStaysInPlaceEvenWhenDefaultGamesFolderIsSet() throws {
        let defaultGamesDir = temporary.appendingPathComponent("LocalGames")
        let iosBuiltRoot = temporary.appendingPathComponent("IOSBuilt")
        let archiveDir = iosBuiltRoot.appendingPathComponent("games").appendingPathComponent(tid)
        let externalDriveDir = temporary.appendingPathComponent("ExternalDrive/MarioKart")
        try fm.createDirectory(at: defaultGamesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalDriveDir, withIntermediateDirectories: true)
        let nsp = externalDriveDir.appendingPathComponent("Mario Kart 8 [0100152000022000][v0].nsp")
        try Data([0]).write(to: nsp)

        var game = LibraryGame(titleID: tid, name: "Mario Kart 8")
        game.sourceFolder = externalDriveDir.path
        game.inputs = ["base": [nsp.path]]
        game.archivePath = archiveDir.path

        let entry = QueueEntry(
            game: game,
            engineID: "eng-1",
            target: BuildTarget.ios,
            libraryFolder: defaultGamesDir.path
        )
        XCTAssertEqual(Self.canon(entry.outputDirectory), Self.canon(iosBuiltRoot.path))
    }
}
