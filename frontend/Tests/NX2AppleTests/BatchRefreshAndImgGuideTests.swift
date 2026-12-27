import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXModel
@testable import NXLauncher

@MainActor final class BatchRefreshAndImgGuideTests: IsolatedDefaultsTestCase {
    private var temporary: URL!
    private let fm = FileManager.default
    private let tidFast = "0100152000022000"
    private let tidFull = "010012101468C000"

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporary = fm.temporaryDirectory.appendingPathComponent("nx-batch-refresh-" + UUID().uuidString)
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

    private func makeArtworkStore() -> ArtworkStore {
        ArtworkStore(
            directory: temporary.appendingPathComponent("artwork"),
            titleList: temporary.appendingPathComponent("none-titles.json"),
            allowsFileURLs: true
        )
    }

    private func makeMacApp(titleID: String, name: String) throws -> String {
        let app = temporary.appendingPathComponent(name + ".app")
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
        return app.path
    }

    func testRefreshQueueBuilderFastFirstAndPlatformPackagingFlags() throws {
        let batch = UUID()
        let stores = makeStores()
        stores.deviceStore.exportIPA = true

        var gameA = LibraryGame(titleID: tidFast, name: "Mario Kart 8 Deluxe")
        gameA.appPath = try makeMacApp(titleID: tidFast, name: "Mario Kart 8 Deluxe")

        var gameB = LibraryGame(titleID: tidFull, name: "Metroid Prime Remastered")
        gameB.inputs = ["base": [temporary.appendingPathComponent("metroid.nsp").path]]

        let fullFirst = RefreshQueueBuilder.makeEntry(
            game: gameB,
            target: BuildTarget.ios,
            fastRefresh: false,
            externalImgPath: "/Volumes/USB/metroid.img",
            batch: batch,
            stores: stores,
            libraryFolder: temporary.path
        )
        let macFast = RefreshQueueBuilder.makeEntry(
            game: gameA,
            target: BuildTarget.mac,
            fastRefresh: true,
            batch: batch,
            stores: stores,
            libraryFolder: temporary.path
        )
        let iosFast = RefreshQueueBuilder.makeEntry(
            game: gameA,
            target: BuildTarget.ios,
            fastRefresh: true,
            externalImgPath: "/Volumes/USB/mk8.img",
            batch: batch,
            stores: stores,
            libraryFolder: temporary.path
        )

        XCTAssertTrue(macFast.locksTarget)
        XCTAssertFalse(macFast.packageAfter)
        XCTAssertEqual(macFast.existingAppPath, gameA.appPath)
        XCTAssertNil(macFast.externalImgPath)

        XCTAssertTrue(iosFast.locksTarget)
        XCTAssertTrue(iosFast.packageAfter)
        XCTAssertEqual(iosFast.externalImgPath, "/Volumes/USB/mk8.img")

        let ordered = RefreshQueueBuilder.orderedEntries([fullFirst, macFast, iosFast])
        XCTAssertEqual(ordered.map(\.fastRefresh), [true, true, false])
        XCTAssertEqual(ordered.map(\.target), [BuildTarget.mac, BuildTarget.ios, BuildTarget.ios])
    }

    @MainActor func testSingleAndBatchRefreshOpenTheRedesignedQueueEditor() throws {
        for entrypoint in ["hero.rebuild", "hero.rebuildAll"] {
            let stores = makeStores()
            let repo = temporary.appendingPathComponent(UUID().uuidString)
            let marker = repo.appendingPathComponent(EngineLayout.marker)
            try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: marker)
            stores.repo.path = repo.path
            stores.dependencies.checked = true
            stores.dependencies.deps = [Dep(id: "xcode", name: "dep.xcode", hint: "", present: true, installCmd: [])]
            stores.deviceStore.exportIPA = false
            stores.deviceStore.installDevice = ""; stores.deviceStore.signingTeam = ""
            let package = repo.appendingPathComponent("game.nsp")
            try Data().write(to: package)
            var game = LibraryGame(titleID: tidFast, name: "Fixture refresh")
            game.appPath = try makeMacApp(titleID: tidFast, name: "Fixture refresh " + UUID().uuidString)
            game.hasShellFramework = true
            game.inputs = ["base": [package.path]]
            let library = GameLibrary(file: repo.appendingPathComponent("library.json"))
            library.upsert(game)
            library.selectedID = game.id
            let pad = PadFocus()
            let host = NSHostingView(rootView: LauncherView(stores: stores, library: library, performStartupChecks: false,
                olderTools: [game.id], padFocus: pad, artworkStore: makeArtworkStore()))
            let window = OffscreenWindow(size: .init(width: 1400, height: 900))
            window.contentView = host; window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }
            settle()
            XCTAssertNotNil(pad.frame(of: entrypoint))
            pad.show(default: entrypoint); pad.activate(); settle()
            if entrypoint == "hero.rebuild" {
                XCTAssertEqual(pad.scope, "dropdown")
                pad.activate(); settle()
            } else if entrypoint == "hero.rebuildAll" {
                XCTAssertEqual(pad.scope, "batchRefresh")
                pad.focused = "batchRefresh.confirm"
                XCTAssertNotNil(pad.frame(of: "batchRefresh.confirm"))
                pad.activate(); settle()
            }
            XCTAssertEqual(stores.queue.games.count, 1)
            XCTAssertTrue(stores.queue.games.first?.both == true)
            XCTAssertFalse(stores.build.running, "missing iOS delivery settings keeps the staged queue reviewable")
            XCTAssertEqual(pad.scope, "main")
            XCTAssertNotNil(pad.frame(of: "set.build.queue.select"), "explicit refresh opens the queue editor, not just the inventory tab")
        }
    }

    @MainActor func testSheetsRegisterControllerTargetsAndCancel() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let stores = makeStores()
        let artwork = makeArtworkStore()
        let pad = PadFocus()
        var batchClosed = false
        var recovery: MissingImgGuideContext?
        var guideClosed = false
        stores.deviceStore.devices = [
            AppleDevice(id: "UDID-1", name: "Player iPhone", model: "iPhone 17 Pro", os: "27.0", reachable: true, transport: "wired")
        ]
        stores.deviceStore.installDevice = "UDID-1"
        stores.deviceStore.checked = true

        var dualGame = LibraryGame(titleID: tidFast, name: "Mario Kart 8 Deluxe")
        dualGame.appPath = try makeMacApp(titleID: tidFast, name: "Mario Kart 8 Deluxe")
        let shellRoot = temporary.appendingPathComponent("shell").path
        let fwDir = ShellInstall.mirroredFramework(root: shellRoot, titleID: tidFast)
        try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: fwDir + "/game.manifest.json"))
        try Data("bin".utf8).write(to: URL(fileURLWithPath: fwDir + "/DmGame" + tidFast))
        dualGame.iosAppPath = shellRoot
        dualGame.hasShellFramework = true

        let libFile = temporary.appendingPathComponent("library.json")
        let library = GameLibrary(file: libFile)
        library.upsert(dualGame)

        let assessFast = GameRefreshAssessment(
            heroState: .specificFast(version: "1.5.0"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.0",
            canFastRefreshMac: true,
            canFastRefreshIOS: true,
            needsMissingImgGuideIOS: false,
            missingOriginalPackage: false,
            expectedRomfsIdentity: "DMROMFSID1 size=64 index=deadbeef"
        )
        let toolsAge = ToolsAge(older: [dualGame.id], assessments: [dualGame.id: assessFast])

        let launcher = LauncherView(stores: stores, library: library, performStartupChecks: false, olderTools: [dualGame.id], artworkStore: artwork)
        XCTAssertTrue(dualGame.isReady)
        XCTAssertTrue(dualGame.hasIOSBuild)

        let batchSheet = BatchRefreshSheet(
            library: library,
            toolsAge: toolsAge,
            stores: stores,
            appVersion: "1.5.0",
            onConfirmed: {},
            close: { batchClosed = true },
            recoverImage: { recovery = $0 }
        )
        .environmentObject(stores.localizer)
        .environmentObject(pad)

        let guideCtx = MissingImgGuideContext(
            game: dualGame,
            assessment: GameRefreshAssessment(
                heroState: .specificFull(version: "1.5.0"),
                hasSpecificUpdate: true,
                versionLabel: "1.5.0",
                canFastRefreshMac: true,
                canFastRefreshIOS: false,
                needsMissingImgGuideIOS: true,
                missingOriginalPackage: true,
                expectedRomfsIdentity: "DMROMFSID1 size=64 index=deadbeef"
            )
        )
        let guideSheet = MissingImgGuideSheet(
            context: guideCtx,
            stores: stores,
            devices: stores.deviceStore,
            libraryFolder: temporary.path,
            chooseImgURL: { nil },
            onResolvedImg: { _ in },
            onFallbackFullRebuild: {},
            close: { guideClosed = true }
        )
        .environmentObject(stores.localizer)
        .environmentObject(pad)

        let batchHost = NSHostingView(rootView: AnyView(batchSheet))
        let batchWindow = OffscreenWindow(size: NSSize(width: 720, height: 640))
        batchWindow.contentView = batchHost
        batchWindow.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        batchHost.layoutSubtreeIfNeeded()
        let batchTargets = Set(pad.frames["batchRefresh", default: []].map(\.id))
        XCTAssertTrue(batchTargets.contains("batchRefresh.game.\(dualGame.id.uuidString)"))
        XCTAssertTrue(batchTargets.contains("batchRefresh.platform.mac.\(dualGame.id.uuidString)"))
        XCTAssertTrue(batchTargets.contains("batchRefresh.platform.ios.\(dualGame.id.uuidString)"))
        XCTAssertTrue(batchTargets.contains("batchRefresh.cancel"))
        XCTAssertFalse(batchTargets.contains("batchRefresh.onlyFast"), "Fast-only selection has one meaningful refresh action")
        pad.focused = "batchRefresh.game.\(dualGame.id.uuidString)"
        XCTAssertTrue(PadKeyboardInput.handle(49, focus: pad, back: {}))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(pad.frame(of: "batchRefresh.confirm"), "Space toggles the row instead of submitting the sheet")
        _ = PadKeyboardInput.handle(49, focus: pad, back: {})
        var missingImage = assessFast
        missingImage.canFastRefreshIOS = false; missingImage.needsMissingImgGuideIOS = true; missingImage.hasUsableSeed = true
        let recoveringAge = ToolsAge(older: [dualGame.id], assessments: [dualGame.id: missingImage])
        batchWindow.contentView = NSHostingView(rootView: BatchRefreshSheet(library: library, toolsAge: recoveringAge,
            stores: stores, onConfirmed: {}, close: { batchClosed = true }, recoverImage: { recovery = $0 })
            .environmentObject(stores.localizer).environmentObject(pad))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        pad.focused = "batchRefresh.recover." + dualGame.id.uuidString
        pad.activate()
        XCTAssertEqual(recovery?.id, dualGame.id)
        pad.show(default: "batchRefresh.cancel")
        XCTAssertTrue(pad.cancel())
        XCTAssertTrue(batchClosed)
        batchWindow.orderOut(nil)

        let guideHost = NSHostingView(rootView: AnyView(guideSheet))
        let guideWindow = OffscreenWindow(size: NSSize(width: 720, height: 640))
        guideWindow.contentView = guideHost
        guideWindow.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        guideHost.layoutSubtreeIfNeeded()
        let guideTargets = Set(pad.frames["imgGuide", default: []].map(\.id))
        XCTAssertTrue(guideTargets.contains("imgGuide.choose"))
        XCTAssertTrue(guideTargets.contains("imgGuide.folder"))
        XCTAssertFalse(guideTargets.contains("imgGuide.pull"), "the initial empty device scan disables pulling")
        stores.deviceStore.devices = [AppleDevice(id: "UDID-1", name: "Player iPhone", model: "iPhone 17 Pro", os: "27.0", reachable: true, transport: "wired")]
        stores.deviceStore.installDevice = "UDID-1"
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        guideHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(pad.frames["imgGuide", default: []].contains { $0.id == "imgGuide.pull" }, "connecting a device makes pulling controller reachable")
        XCTAssertTrue(guideTargets.contains("imgGuide.cancel"))
        pad.show(default: "imgGuide.choose")
        XCTAssertTrue(pad.cancel())
        XCTAssertTrue(guideClosed)
        guideWindow.orderOut(nil)

        let statusHost = NSHostingView(rootView: AnyView(launcher.heroSingleRefreshButton(dualGame, compact: false).environmentObject(stores.localizer).environmentObject(pad)))
        do {
            let host = statusHost
            let win = OffscreenWindow(size: NSSize(width: 720, height: 640))
            win.contentView = host
            win.orderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0)
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            win.orderOut(nil)
        }
    }

    func testMultilingualAfterScreenshotsAndLayoutBounds() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let captureDir = ProcessInfo.processInfo.environment["NX_RC3_AFTER_CAPTURE_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        if let captureDir {
            try fm.createDirectory(at: captureDir, withIntermediateDirectories: true)
        }

        let stores = makeStores()
        let artwork = makeArtworkStore()
        stores.dependencies.checked = true
        stores.deviceStore.devices = [
            AppleDevice(id: "UDID-RC3", name: "Player iPhone", model: "iPhone 17 Pro", os: "27.0", reachable: true, transport: "wired")
        ]
        stores.deviceStore.installDevice = "UDID-RC3"

        let shellRoot = temporary.appendingPathComponent("shell-rc3").path
        for tid in ["0400486024DEC000", tidFast, "0100E65002BB8000"] {
            let fwDir = ShellInstall.mirroredFramework(root: shellRoot, titleID: tid)
            try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: URL(fileURLWithPath: fwDir + "/game.manifest.json"))
            try Data("bin".utf8).write(to: URL(fileURLWithPath: fwDir + "/DmGame" + tid))
        }

        var oot = LibraryGame(titleID: "0400486024DEC000", name: "The Legend of Zelda: Ocarina of Time")
        oot.iosAppPath = shellRoot
        oot.hasShellFramework = true

        var mk8 = LibraryGame(titleID: tidFast, name: "Mario Kart 8 Deluxe")
        mk8.iosAppPath = shellRoot
        mk8.hasShellFramework = true

        var stardew = LibraryGame(titleID: "0100E65002BB8000", name: "Stardew Valley")
        stardew.appPath = try makeMacApp(titleID: "0100E65002BB8000", name: "Stardew Valley")
        stardew.iosAppPath = shellRoot
        stardew.hasShellFramework = true

        let library = GameLibrary(file: temporary.appendingPathComponent("library-rc3.json"))
        library.applicationFolders = []
        library.upsert(oot)
        library.upsert(mk8)
        library.upsert(stardew)
        library.selectedID = oot.id

        let assessOOT = GameRefreshAssessment(
            heroState: .specificFast(version: "1.5.0"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.0",
            canFastRefreshMac: false,
            canFastRefreshIOS: true,
            needsMissingImgGuideIOS: false,
            missingOriginalPackage: false,
            hasUsableSeed: true,
            expectedRomfsIdentity: "DMROMFSID1 size=64 index=aabbccdd"
        )
        let assessMK8 = GameRefreshAssessment(
            heroState: .specificFull(version: "1.5.0"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.0",
            canFastRefreshMac: false,
            canFastRefreshIOS: false,
            needsMissingImgGuideIOS: true,
            missingOriginalPackage: true,
            hasUsableSeed: true,
            expectedRomfsIdentity: "DMROMFSID1 size=128 index=11223344"
        )
        let assessStardew = GameRefreshAssessment(
            heroState: .generalSync(fast: false),
            hasSpecificUpdate: false,
            versionLabel: "1.5.0",
            canFastRefreshMac: false,
            canFastRefreshIOS: false,
            needsMissingImgGuideIOS: false,
            missingOriginalPackage: true,
            hasUsableSeed: false,
            expectedRomfsIdentity: nil
        )
        let assessments: [UUID: GameRefreshAssessment] = [
            oot.id: assessOOT,
            mk8.id: assessMK8,
            stardew.id: assessStardew,
        ]
        let olderSet: Set<UUID> = [oot.id, mk8.id, stardew.id]
        let toolsAge = ToolsAge(older: olderSet, assessments: assessments)

        let supported: [SupportedGame] = [
            SupportedGame(titleID: "0400486024DEC000", name: "The Legend of Zelda: Ocarina of Time", edition: .switch2, version: "1.0.0", notes: "Shader and compatibility improvements updated in 1.5.1."),
            SupportedGame(titleID: tidFast, name: "Mario Kart 8 Deluxe", edition: .switch1, version: "3.0.4", notes: "Timing and Metal rendering stability improvements in 1.5.0."),
            SupportedGame(titleID: "01005CA01580E000", name: "Persona 5 Royal", edition: .switch1, version: "1.0.2", notes: "Rendering and stability improvements updated in 1.5.1."),
            SupportedGame(titleID: tidFull, name: "Metroid Prime Remastered", edition: .switch1, version: "1.1.0", notes: "Compatibility improvements shipped in 1.4.0."),
            SupportedGame(titleID: "0100E65002BB8000", name: "Stardew Valley", edition: .switch1, version: "1.6.15", notes: "Playable on Mac and iOS."),
        ]
        XCTAssertEqual(GameUpdateCatalog.catalogVersion(for: "0400486024DEC000"), "1.5.1")
        XCTAssertEqual(GameUpdateCatalog.catalogVersion(for: tidFast), "1.5.0")
        XCTAssertEqual(GameUpdateCatalog.catalogVersion(for: "01005CA01580E000"), "1.5.1")
        XCTAssertEqual(GameUpdateCatalog.catalogVersion(for: tidFull), "1.4.0")
        XCTAssertNil(GameUpdateCatalog.catalogVersion(for: "0100E65002BB8000"))
        XCTAssertNil(GameUpdateCatalog.catalogVersion(for: "0100D9F01D474000"))

        func renderAndCapture<V: View>(_ fileBase: String, _ view: V, light: Bool, size: NSSize) throws {
            let root = view
                .environmentObject(PadFocus())
                .environmentObject(stores.localizer)
                .environment(\.selectionArtworkDirectory, library.artworkDirectory)
                .launcherDropdownHost()
                .frame(width: size.width, height: size.height)
                .background(LauncherPalette.background)
            let host = NSHostingView(rootView: root)
            let window = OffscreenWindow(size: size, styleMask: [.titled, .closable, .resizable, .fullSizeContentView])
            window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(captureDir == nil ? 0.02 : 0.30))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.width, 0, "Zero fitting width for \(fileBase)")
            XCTAssertGreaterThan(host.fittingSize.height, 0, "Zero fitting height for \(fileBase)")
            XCTAssertGreaterThan(host.bounds.width, 0, "Zero bounds width for \(fileBase)")
            XCTAssertGreaterThan(host.bounds.height, 0, "Zero bounds height for \(fileBase)")
            if let captureDir {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try png.write(to: captureDir.appendingPathComponent("\(fileBase)-\(light ? "light" : "dark").png"))
            }
        }

        let guideCtx = MissingImgGuideContext(game: mk8, assessment: assessMK8)
        let langs = captureDir == nil ? ["en", "zh"] : ["zh", "en", "ja"]
        let appearances = [false]   // the launcher is dark only (#1458)

        for code in langs {
            stores.localizer.lang = Lang(code)
            let libSize = NSSize(width: 1440, height: 960)
            let compactSize = NSSize(width: 900, height: 680)
            let sheetSize = NSSize(width: 680, height: 640)
            let guideSize = NSSize(width: 680, height: 680)

            for light in appearances {
                try renderAndCapture(
                    "library-\(code)",
                    LauncherView(
                        stores: stores,
                        library: library,
                        initialPage: .library,
                        performStartupChecks: false,
                        olderTools: olderSet,
                        toolsAssessments: assessments,
                        artworkStore: artwork
                    ),
                    light: light,
                    size: libSize
                )
                try renderAndCapture(
                    "batch-refresh-\(code)",
                    BatchRefreshSheet(
                        library: library,
                        toolsAge: toolsAge,
                        stores: stores,
                        appVersion: "1.5.0",
                        onConfirmed: {},
                        close: {}
                    ),
                    light: light,
                    size: sheetSize
                )
                stores.build.sharedAppDataSources = {
                    [oot, mk8, stardew].map { TransferSource(titleID: $0.titleID, name: $0.name, archive: "/unused") }
                }
                try renderAndCapture("send-selected-\(code)", SendSelectedSheet(mode: .device, build: stores.build, close: {}), light: light, size: sheetSize)
                try renderAndCapture(
                    "supported-games-\(code)",
                    SupportedGamesSheet(
                        games: supported,
                        owned: { id in library.games.first { $0.titleID == id } },
                        covers: .saved(in: URL(fileURLWithPath: "/nonexistent"), maxPixel: SupportedGamesSheet.coverPixels),
                        showInLibrary: { _ in },
                        appVersion: "1.5.0"
                    ),
                    light: light,
                    size: sheetSize
                )
            }

            try renderAndCapture(
                "library-900-\(code)",
                LauncherView(
                    stores: stores,
                    library: library,
                    initialPage: .library,
                    performStartupChecks: false,
                    olderTools: olderSet,
                    toolsAssessments: assessments,
                    artworkStore: artwork
                ),
                light: true,
                size: compactSize
            )
            try renderAndCapture(
                "missing-img-guide-\(code)",
                MissingImgGuideSheet(
                    context: guideCtx,
                    stores: stores,
                    devices: stores.deviceStore,
                    libraryFolder: temporary.path,
                    chooseImgURL: { nil },
                    onResolvedImg: { _ in },
                    onFallbackFullRebuild: {},
                    close: {}
                ),
                light: true,
                size: guideSize
            )
        }
    }

    func testShellRootIOSBuildProbeInSingleAndBatchRefresh() throws {
        let shellRoot = temporary.appendingPathComponent("shell-probe").path
        let fwDir = ShellInstall.mirroredFramework(root: shellRoot, titleID: tidFast)
        try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: fwDir + "/game.manifest.json"))
        try Data("bin".utf8).write(to: URL(fileURLWithPath: fwDir + "/DmGame" + tidFast))

        testDefaults.set(shellRoot, forKey: "shellRoot")
        let stores = makeStores()
        let artwork = makeArtworkStore()
        XCTAssertEqual(stores.build.shellCachePath, shellRoot)

        // Simulate a library record whose stale metadata lacks iosAppPath/hasShellFramework/IPA,
        // and whose lastTarget was Mac, while the actual iOS framework exists under shellRoot.
        var game = LibraryGame(titleID: tidFast, name: "Mario Kart 8 Deluxe")
        game.lastTarget = BuildTarget.mac
        XCTAssertFalse(game.hasIOSBuild)
        XCTAssertTrue(game.hasIOSBuild(shellRoot: shellRoot))
        XCTAssertFalse(game.hasIOSBuild(shellRoot: temporary.appendingPathComponent("missing-shell").path))

        let library = GameLibrary(file: temporary.appendingPathComponent("library-probe.json"))
        library.upsert(game)

        let assess = GameRefreshAssessment(
            heroState: .specificFast(version: "1.5.0"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.0",
            canFastRefreshMac: false,
            canFastRefreshIOS: true,
            needsMissingImgGuideIOS: false,
            missingOriginalPackage: false,
            hasUsableSeed: true,
            expectedRomfsIdentity: "DMROMFSID1 size=64 index=deadbeef"
        )
        let toolsAge = ToolsAge(older: [game.id], assessments: [game.id: assess])

        let launcher = LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            olderTools: [game.id],
            artworkStore: artwork
        )
        let targets = launcher.resolvedRefreshTargets(for: game)
        XCTAssertFalse(targets.hasMac)
        XCTAssertTrue(targets.hasIOS)

        let fallbackOnlyLauncher = LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            olderTools: [game.id],
            artworkStore: artwork
        )
        XCTAssertEqual(fallbackOnlyLauncher.refreshableGames.map(\.id), [game.id])

        launcher.enqueueSingleGameRefresh(game, assessment: assess, externalIOSImgPath: nil)
        XCTAssertEqual(stores.queue.entries.count, 1)
        XCTAssertEqual(stores.queue.entries.first?.target, BuildTarget.ios)
        XCTAssertEqual(stores.queue.entries.first?.fastRefresh, true)

        let batchSheet = BatchRefreshSheet(
            library: library,
            toolsAge: toolsAge,
            stores: stores,
            appVersion: "1.5.0",
            onConfirmed: {},
            close: {}
        )
        let batchTargets = batchSheet.candidateTargetsForTesting()
        XCTAssertEqual(batchTargets.count, 1)
        XCTAssertEqual(batchTargets.first?.id, game.id)
        XCTAssertEqual(batchTargets.first?.hasMac, false)
        XCTAssertEqual(batchTargets.first?.hasIOS, true)
    }

    func testStardewPathBAppearsInRebuildGroupAndSingleRefreshNotMarkedFast() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let stores = makeStores()
        let artwork = makeArtworkStore()
        let pad = PadFocus()
        stores.dependencies.checked = true
        stores.deviceStore.devices = [
            AppleDevice(id: "UDID-PATHB", name: "Player iPhone", model: "iPhone 17 Pro", os: "27.0", reachable: true, transport: "wired")
        ]
        stores.deviceStore.installDevice = "UDID-PATHB"

        let shellRoot = temporary.appendingPathComponent("shell-pathb").path
        let stardewTID = "0100E65002BB8000"
        let balatroTID = "0100CD801CE5E000"
        for tid in [stardewTID, balatroTID] {
            let fwDir = ShellInstall.mirroredFramework(root: shellRoot, titleID: tid)
            try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: URL(fileURLWithPath: fwDir + "/game.manifest.json"))
            try Data("bin".utf8).write(to: URL(fileURLWithPath: fwDir + "/DmGame" + tid))
        }
        testDefaults.set(shellRoot, forKey: "shellRoot")

        let repo = temporary.appendingPathComponent("repo-pathb").path
        let engine = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine").path
        let nvnDir = repo + "/dm/gfx/nvn"
        try fm.createDirectory(atPath: nvnDir, withIntermediateDirectories: true)
        try "#define DMSH_CHAIN \"108c5f92c3c4\"\n".write(toFile: nvnDir + "/dmsh_chain.h", atomically: true, encoding: .utf8)
        let gamesDst = repo + "/dm/games"
        try fm.createDirectory(atPath: gamesDst, withIntermediateDirectories: true)
        try fm.copyItem(atPath: engine + "/dm/games/" + stardewTID.lowercased(), toPath: gamesDst + "/" + stardewTID.lowercased())

        let seedRoot = temporary.appendingPathComponent("seeds-pathb").path
        let outDir = temporary.appendingPathComponent("out-pathb").path
        let stardewSeed = BuildSeedCache.seedDirectory(for: stardewTID, seedRoot: seedRoot)
        try fm.createDirectory(atPath: stardewSeed + "/ExeFS", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: stardewSeed + "/shader/pkg", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: stardewSeed + "/shader/tables", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: stardewSeed + "/shader/ios", withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: URL(fileURLWithPath: stardewSeed + "/ExeFS/main"))
        try Data("c1".utf8).write(to: URL(fileURLWithPath: stardewSeed + "/shader/tables/c1_full.tsv"))
        try Data("cb".utf8).write(to: URL(fileURLWithPath: stardewSeed + "/shader/tables/cb_extent.tsv"))
        try Data("old".utf8).write(to: URL(fileURLWithPath: stardewSeed + "/shader/ios/b-aaaaaaaaaaaa.img"))
        try JSONEncoder().encode(BuildSeedRecord(titleID: stardewTID, baseTitleID: stardewTID, appName: "Stardew Valley", gfxAPI: "nvn", chain: "aaaaaaaaaaaa", profileID: stardewTID.lowercased()))
            .write(to: URL(fileURLWithPath: stardewSeed + "/seed.json"))

        let stardewImg = outDir + "/games/Stardew Valley/Stardew Valley.img"
        try fm.createDirectory(atPath: (stardewImg as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: URL(fileURLWithPath: stardewImg))

        let stardewAssess = GameUpdateCatalog.assess(
            titleID: stardewTID,
            isMarkedOlder: true,
            hasMacBuild: false,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir,
            gameName: "Stardew Valley",
            appVersion: "1.5.1",
            gitSpecificChanged: false,
            seedRoot: seedRoot,
            repoPath: repo
        )
        XCTAssertFalse(stardewAssess.canFastRefreshIOS)
        XCTAssertTrue(stardewAssess.canSeedRefreshIOS)
        XCTAssertTrue(stardewAssess.needsShaderRebuildIOS)
        XCTAssertFalse(stardewAssess.missingOriginalPackage)

        let balatroAssess = GameRefreshAssessment(
            heroState: .generalSync(fast: true),
            hasSpecificUpdate: false,
            versionLabel: "1.5.1",
            canFastRefreshMac: false,
            canFastRefreshIOS: true,
            needsMissingImgGuideIOS: false,
            missingOriginalPackage: false,
            hasUsableSeed: true
        )

        var balatro = LibraryGame(titleID: balatroTID, name: "Balatro")
        balatro.iosAppPath = shellRoot
        balatro.hasShellFramework = true
        balatro.outputDirectory = outDir

        var stardew = LibraryGame(titleID: stardewTID, name: "Stardew Valley")
        stardew.iosAppPath = shellRoot
        stardew.hasShellFramework = true
        stardew.outputDirectory = outDir

        let library = GameLibrary(file: temporary.appendingPathComponent("library-pathb.json"))
        library.applicationFolders = []
        library.upsert(balatro)
        library.upsert(stardew)
        library.selectedID = stardew.id

        let toolsAge = ToolsAge(
            older: [balatro.id, stardew.id],
            assessments: [balatro.id: balatroAssess, stardew.id: stardewAssess]
        )

        // 1. BatchRefreshSheet: mixed selection exposes "onlyFast" containing only Balatro (never Stardew)
        let batchView = BatchRefreshSheet(
            library: library,
            toolsAge: toolsAge,
            stores: stores,
            appVersion: "1.5.1",
            onConfirmed: {},
            close: {}
        )
        let host = NSHostingView(rootView: batchView.environmentObject(stores.localizer).environmentObject(pad))
        let win = OffscreenWindow(size: NSSize(width: 680, height: 600))
        win.contentView = host
        win.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        XCTAssertNotNil(pad.frame(of: "batchRefresh.onlyFast"), "Mixed pure-fast + shader-rebuild batch must offer fast-only action")
        pad.focused = "batchRefresh.onlyFast"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(stores.queue.entries.map(\.titleID), [balatroTID], "Fast-only must exclude shader-rebuild games")
        stores.queue.prepareForRefreshBatch()

        // Confirm all selected -> Balatro ordered first (pure fast), Stardew second (seed + rebuildsShaders)
        pad.focused = "batchRefresh.confirm"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        win.orderOut(nil)
        XCTAssertEqual(stores.queue.entries.map(\.titleID), [balatroTID, stardewTID])
        XCTAssertTrue(stores.queue.entries[0].fastRefresh)
        XCTAssertFalse(stores.queue.entries[0].rebuildsShaders)
        XCTAssertTrue(stores.queue.entries[1].fastRefresh)
        XCTAssertTrue(stores.queue.entries[1].rebuildsShaders)
        XCTAssertEqual(stores.queue.entries[1].inputSummary { $0 }, "queue.seedRebuildSummary")
        stores.queue.prepareForRefreshBatch()

        // 2. Single-game hero button & note for Stardew Path B
        let launcher = LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            olderTools: [stardew.id],
            toolsAssessments: [stardew.id: stardewAssess],
            artworkStore: artwork
        )
        XCTAssertEqual(launcher.heroRefreshNote(for: stardew), stores.localizer.t("library.refresh.noteShaderRebuild"))
        launcher.enqueueSingleGameRefresh(stardew, assessment: stardewAssess, externalIOSImgPath: nil)
        XCTAssertEqual(stores.queue.entries.count, 1)
        XCTAssertTrue(stores.queue.entries[0].fastRefresh)
        XCTAssertTrue(stores.queue.entries[0].rebuildsShaders)
    }

    private func makeValidRomfsImage(at path: String, titleID: String = "0100A00100001000", payload: String = "mac-ios-shared-romfs-payload") throws -> String {
        let payloadData = Data(payload.utf8)
        let ioff: UInt64 = 32
        let isz = UInt64(payloadData.count)
        var bytes = Data("DMROMFS1".utf8)
        bytes.append(contentsOf: withUnsafeBytes(of: ioff.littleEndian, Array.init))
        bytes.append(contentsOf: withUnsafeBytes(of: isz.littleEndian, Array.init))
        bytes.append(contentsOf: withUnsafeBytes(of: UInt64(0).littleEndian, Array.init))
        bytes.append(payloadData)
        let url = URL(fileURLWithPath: path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        let ident = try XCTUnwrap(RomfsImageIdentity.computeIdentity(of: path))
        return "DMROMFSID1 title=\(titleID) size=\(ident.size) index=\(String(format: "%016llx", ident.index))"
    }

    @MainActor func testBatchRefreshRecoverOnlyIOSNeverEnqueuesMacAndValidatesMacAppImg() throws {
        let stores = makeStores()
        let tid = "0100A00100001000"
        let outDir = temporary.appendingPathComponent("batch-ios-only-out")
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        var game = LibraryGame(titleID: tid, name: "SharedRomfsGame")
        game.appPath = try makeMacApp(titleID: tid, name: "SharedRomfsGame")
        game.hasShellFramework = true
        game.outputDirectory = outDir.path
        let macImgPath = (game.appPath as NSString).appendingPathComponent("Contents/Resources/romfs.img")
        let expectedIdentity = try makeValidRomfsImage(at: macImgPath, titleID: tid)

        // Verify direct Mac romfs.img discovery & identity match without DMMSLTR1 trailer
        XCTAssertEqual(
            MissingImgGuideSheet.matchingMacAppRomfsPath(for: game, expectedIdentity: expectedIdentity),
            macImgPath
        )

        let assess = GameRefreshAssessment(
            heroState: .specificFull(version: "1.5.1"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.1",
            canFastRefreshMac: true,
            canFastRefreshIOS: false,
            needsMissingImgGuideIOS: true,
            missingOriginalPackage: true,
            hasUsableSeed: true,
            expectedRomfsIdentity: expectedIdentity
        )
        let library = GameLibrary(file: temporary.appendingPathComponent("lib-ios-only.json"))
        library.upsert(game)
        let toolsAge = ToolsAge(older: [game.id], assessments: [game.id: assess])
        let pad = PadFocus()
        var recoveredContext: MissingImgGuideContext?

        let sheet = BatchRefreshSheet(
            library: library,
            toolsAge: toolsAge,
            stores: stores,
            appVersion: "1.5.1",
            onConfirmed: {},
            close: {},
            recoverImage: { recoveredContext = $0 }
        )
        let host = NSHostingView(rootView: sheet.environmentObject(stores.localizer).environmentObject(pad))
        let win = OffscreenWindow(size: NSSize(width: 680, height: 600))
        win.contentView = host
        win.orderFront(nil)
        defer { win.orderOut(nil); win.contentView = nil; win.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()

        // Uncheck Mac, keep only iOS checked, then click "Choose existing .img…"
        let macPillID = "batchRefresh.platform.mac.\(game.id.uuidString)"
        let recoverID = "batchRefresh.recover.\(game.id.uuidString)"
        XCTAssertNotNil(pad.frame(of: macPillID))
        XCTAssertNotNil(pad.frame(of: recoverID))
        pad.focused = macPillID
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        pad.focused = recoverID
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let ctx = try XCTUnwrap(recoveredContext)
        XCTAssertEqual(ctx.targets, [BuildTarget.ios], "Only iOS checked must not carry .mac target into MissingImgGuideContext")
        XCTAssertEqual(BatchRefreshSheet.recoverTargets(macChecked: false, iosChecked: false), [BuildTarget.ios])

        // Mount MissingImgGuideSheet, click the Mac app .img reuse button, and verify only iOS is enqueued
        var resolvedPath: String?
        let guideView = MissingImgGuideSheet(
            context: ctx,
            stores: stores,
            devices: stores.deviceStore,
            libraryFolder: library.folder,
            onResolvedImg: { resolvedPath = $0 },
            onFallbackFullRebuild: {},
            close: {}
        )
        let guideHost = NSHostingView(rootView: guideView.environmentObject(stores.localizer).environmentObject(pad))
        let guideWin = OffscreenWindow(size: NSSize(width: 680, height: 600))
        guideWin.contentView = guideHost
        guideWin.orderFront(nil)
        defer { guideWin.orderOut(nil); guideWin.contentView = nil; guideWin.close() }
        let deadline = Date().addingTimeInterval(2.5)
        while pad.frame(of: "imgGuide.useMacAppImg") == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            guideHost.layoutSubtreeIfNeeded()
        }

        XCTAssertNotNil(pad.frame(of: "imgGuide.useMacAppImg"))
        pad.focused = "imgGuide.useMacAppImg"
        pad.activate()
        let resolveDeadline = Date().addingTimeInterval(2.5)
        while resolvedPath == nil && Date() < resolveDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(resolvedPath, macImgPath)

        var page = LauncherPage.library
        var editorOpen = false
        var editingResult = false
        var step = 0
        enqueueSingleFromImgGuide(
            context: ctx,
            externalIOSImgPath: resolvedPath,
            forceFullIOSRebuild: false,
            stores: stores,
            libraryFolder: library.folder,
            page: Binding(get: { page }, set: { page = $0 }),
            buildEditorOpen: Binding(get: { editorOpen }, set: { editorOpen = $0 }),
            editingBuildResult: Binding(get: { editingResult }, set: { editingResult = $0 }),
            buildStep: Binding(get: { step }, set: { step = $0 })
        )
        XCTAssertEqual(stores.queue.entries.map(\.target), [BuildTarget.ios])
        XCTAssertEqual(stores.queue.entries.first?.externalImgPath, macImgPath)
    }

    @MainActor func testHeroDualPlatformDropdownRoutesMacOnlyIOSOnlyAndSingleDirect() throws {
        let stores = makeStores()
        let repo = temporary.appendingPathComponent(UUID().uuidString)
        let marker = repo.appendingPathComponent(EngineLayout.marker)
        try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: marker)
        stores.repo.path = repo.path
        stores.dependencies.checked = true
        stores.dependencies.deps = [Dep(id: "xcode", name: "dep.xcode", hint: "", present: true, installCmd: [])]

        let tidDual = "0100B00200001000"
        var dualGame = LibraryGame(titleID: tidDual, name: "Dual Hero Game")
        dualGame.appPath = try makeMacApp(titleID: tidDual, name: "Dual Hero Game")
        dualGame.hasShellFramework = true
        let assess = GameRefreshAssessment(
            heroState: .specificFull(version: "1.5.1"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.1",
            canFastRefreshMac: true,
            canFastRefreshIOS: false,
            needsMissingImgGuideIOS: true,
            missingOriginalPackage: true,
            hasUsableSeed: true
        )

        let library = GameLibrary(file: repo.appendingPathComponent("library-dual.json"))
        library.upsert(dualGame)
        library.selectedID = dualGame.id
        let pad = PadFocus()
        let dropdowns = LauncherDropdownState()
        let host = NSHostingView(rootView: LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            olderTools: [dualGame.id],
            toolsAssessments: [dualGame.id: assess],
            padFocus: pad,
            dropdowns: dropdowns,
            artworkStore: makeArtworkStore()
        ))
        let win = OffscreenWindow(size: .init(width: 1400, height: 900))
        win.contentView = host
        win.orderFront(nil)
        defer { win.orderOut(nil); win.contentView = nil; win.close() }
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.25)) }
        settle()

        // 1. Clicking hero.rebuild on dual-platform opens platform dropdown instead of immediate queue
        XCTAssertNotNil(pad.frame(of: "hero.rebuild"))
        pad.show(default: "hero.rebuild"); pad.activate(); settle()
        let req = try XCTUnwrap(dropdowns.request)
        XCTAssertEqual(req.options.map(\.value), ["both", "macOnly", "iosOnly"])
        XCTAssertTrue(stores.queue.entries.isEmpty)

        // 2. Selecting "macOnly" skips MissingImgGuideSheet and enqueues only Mac
        req.choose("macOnly"); settle()
        XCTAssertEqual(stores.queue.entries.map(\.target), [BuildTarget.mac])
        stores.queue.prepareForRefreshBatch()

        // 3. Single-platform Mac game goes directly without opening dropdown
        let tidMac = "0100B00200002000"
        var macOnlyGame = LibraryGame(titleID: tidMac, name: "Mac Only Game")
        macOnlyGame.appPath = try makeMacApp(titleID: tidMac, name: "Mac Only Game")
        let singleAssess = GameRefreshAssessment(
            heroState: .specificFast(version: "1.5.1"),
            hasSpecificUpdate: true,
            versionLabel: "1.5.1",
            canFastRefreshMac: true,
            canFastRefreshIOS: false,
            needsMissingImgGuideIOS: false,
            missingOriginalPackage: true,
            hasUsableSeed: true
        )
        let singleLib = GameLibrary(file: repo.appendingPathComponent("library-single.json"))
        singleLib.upsert(macOnlyGame)
        singleLib.selectedID = macOnlyGame.id
        let singleDropdowns = LauncherDropdownState()
        let singlePad = PadFocus()
        let singleHost = NSHostingView(rootView: LauncherView(
            stores: stores,
            library: singleLib,
            performStartupChecks: false,
            olderTools: [macOnlyGame.id],
            toolsAssessments: [macOnlyGame.id: singleAssess],
            padFocus: singlePad,
            dropdowns: singleDropdowns,
            artworkStore: makeArtworkStore()
        ))
        let singleWin = OffscreenWindow(size: .init(width: 1400, height: 900))
        singleWin.contentView = singleHost
        singleWin.orderFront(nil)
        defer { singleWin.orderOut(nil); singleWin.contentView = nil; singleWin.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        singlePad.show(default: "hero.rebuild"); singlePad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertNil(singleDropdowns.request, "Single-platform hero refresh must go straight without dropdown")
        XCTAssertEqual(stores.queue.entries.map(\.target), [BuildTarget.mac])
        stores.queue.prepareForRefreshBatch()

        // 4. Dual-platform iOS-only queue builder filters out Mac strictly
        let entriesIOS: [QueueEntry] = RefreshQueueBuilder.singleGameEntries(
            for: dualGame,
            assessment: assess,
            externalIOSImgPath: "/tmp/manual.img",
            stores: stores,
            libraryFolder: library.folder,
            targets: [BuildTarget.ios]
        )
        XCTAssertEqual(entriesIOS.map { $0.target }, [BuildTarget.ios])
        XCTAssertEqual(entriesIOS.first?.externalImgPath, "/tmp/manual.img")
    }

    @MainActor func testManageMenuAndRebuildModeSupportSeedAndMacImgWithoutOriginalPackage() throws {
        let stores = makeStores()
        let tid = "0100C00300001000"
        let outDir = temporary.appendingPathComponent("rebuild-mode-out")
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        var game = LibraryGame(titleID: tid, name: "NoNSPRebuildGame")
        game.appPath = try makeMacApp(titleID: tid, name: "NoNSPRebuildGame")
        game.hasShellFramework = true
        game.outputDirectory = outDir.path
        let macImgPath = (game.appPath as NSString).appendingPathComponent("Contents/Resources/romfs.img")
        let expectedIdentity = try makeValidRomfsImage(at: macImgPath, titleID: tid)

        // Create complete usable seed on disk matching BuildSeedCache.inspect
        let seedDir = BuildSeedCache.seedDirectory(for: tid, seedRoot: stores.build.seedCacheRoot)
        try fm.createDirectory(atPath: seedDir + "/ExeFS", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/pkg", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/ios", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/tables", withIntermediateDirectories: true)
        try Data("main".utf8).write(to: URL(fileURLWithPath: seedDir + "/ExeFS/main"))
        try Data().write(to: URL(fileURLWithPath: seedDir + "/shader/tables/c1_full.tsv"))
        try Data().write(to: URL(fileURLWithPath: seedDir + "/shader/tables/cb_extent.tsv"))
        try """
        {"schema_version": 2, "title_id": "\(tid)", "build_flags": {}, "romfs_identity": "\(expectedIdentity)", "key_files": []}
        """.write(toFile: seedDir + "/seed.json", atomically: true, encoding: .utf8)

        let assess = GameRefreshAssessment(
            heroState: .upToDate,
            hasSpecificUpdate: false,
            versionLabel: "1.5.1",
            canFastRefreshMac: false,
            canFastRefreshIOS: false,
            needsMissingImgGuideIOS: true,
            missingOriginalPackage: true,
            hasUsableSeed: true,
            expectedRomfsIdentity: expectedIdentity
        )

        // ManageItem.list must enable rebuild when canRebuildFromSeed is true even without NSP/base inputs
        let disabledWithoutSeed = ManageItem.list(
            game: game,
            labels: { $0 },
            running: false,
            olderTools: false,
            activeBuildID: nil,
            hasBuildFolder: false,
            deviceName: "iPhone",
            canRebuildFromSeed: false,
            actions: ManageActions(
                rebuild: {}, openOnDevice: {}, launchWithEngine: { _ in }, setDefaultEngine: { _ in },
                options: {}, saves: {}, cheats: {}, changeArtwork: {}, rename: {}, reveal: {},
                showLog: {}, removeBuildFiles: {}, remove: {}, delete: {}
            )
        )
        XCTAssertFalse(disabledWithoutSeed.first(where: { $0.id == "rebuild" })?.enabled ?? true)

        let enabledWithSeed = ManageItem.list(
            game: game,
            labels: { $0 },
            running: false,
            olderTools: false,
            activeBuildID: nil,
            hasBuildFolder: false,
            deviceName: "iPhone",
            canRebuildFromSeed: true,
            actions: ManageActions(
                rebuild: {}, openOnDevice: {}, launchWithEngine: { _ in }, setDefaultEngine: { _ in },
                options: {}, saves: {}, cheats: {}, changeArtwork: {}, rename: {}, reveal: {},
                showLog: {}, removeBuildFiles: {}, remove: {}, delete: {}
            )
        )
        XCTAssertTrue(enabledWithSeed.first(where: { $0.id == "rebuild" })?.enabled ?? false)

        // RebuildModeSheet probes Mac app romfs.img + seed and supports seed/chooseImg/package routes
        let library = GameLibrary(file: temporary.appendingPathComponent("lib-rebuild-mode.json"))
        library.upsert(game)
        let pad = PadFocus()
        var seedResult: (Set<String>, String?)?
        var chooseImgTargets: Set<String>?
        var packageTarget: String?

        let sheet = RebuildModeSheet(
            game: game,
            assessment: assess,
            stores: stores,
            libraryFolder: library.folder,
            onRebuildWithSeed: { seedResult = ($0, $1) },
            onChooseImg: { chooseImgTargets = $0 },
            onRebuildFromPackage: { packageTarget = $0 },
            close: {}
        )
        let host = NSHostingView(rootView: sheet.environmentObject(stores.localizer).environmentObject(pad))
        let win = OffscreenWindow(size: NSSize(width: 620, height: 600))
        win.contentView = host
        win.orderFront(nil)
        defer { win.orderOut(nil); win.contentView = nil; win.close() }
        let probeDeadline = Date().addingTimeInterval(2.5)
        while (pad.frame(of: "rebuildMode.seedPrimary") == nil || pad.frame(of: "rebuildMode.pickImg") == nil) && Date() < probeDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            host.layoutSubtreeIfNeeded()
        }

        XCTAssertNotNil(pad.frame(of: "rebuildMode.target"))
        XCTAssertNotNil(pad.frame(of: "rebuildMode.seedPrimary"))
        XCTAssertNotNil(pad.frame(of: "rebuildMode.pickImg"))
        XCTAssertNotNil(pad.frame(of: "rebuildMode.package"))

        // Switch segmented target twice: both -> macOnly -> iosOnly
        pad.focused = "rebuildMode.target"
        pad.horizontal(1); RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        pad.horizontal(1); RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        pad.focused = "rebuildMode.seedPrimary"
        pad.activate()
        let seedDeadline = Date().addingTimeInterval(2.5)
        while seedResult == nil && Date() < seedDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(seedResult?.0, [BuildTarget.ios])
        XCTAssertEqual(seedResult?.1, macImgPath)

        pad.focused = "rebuildMode.pickImg"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(chooseImgTargets, [BuildTarget.ios])

        pad.focused = "rebuildMode.package"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(packageTarget, BuildTarget.ios)

        // End-to-end handler enqueue check with iOS target + Mac img
        let launcher = LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            olderTools: [],
            toolsAssessments: [game.id: assess],
            artworkStore: makeArtworkStore()
        )
        XCTAssertTrue(launcher.canRebuildGameFromSeedOrImg(game))
        launcher.handleRebuildWithSeed(game, targets: [BuildTarget.ios], reusedImgPath: macImgPath)
        XCTAssertEqual(stores.queue.entries.map(\.target), [BuildTarget.ios])
        XCTAssertEqual(stores.queue.entries.first?.externalImgPath, macImgPath)
    }

    func testRebuildAppendsToStagedQueueWithoutClearingWaitingEntries() throws {
        let stores = makeStores()
        let library = GameLibrary(file: temporary.appendingPathComponent("lib-staged-rebuild.json"))

        let baseA = temporary.appendingPathComponent("gameA.nsp").path
        let baseB = temporary.appendingPathComponent("gameB.nsp").path
        let baseC = temporary.appendingPathComponent("gameC.nsp").path
        let keysPath = temporary.appendingPathComponent("prod.keys").path
        FileManager.default.createFile(atPath: baseA, contents: Data())
        FileManager.default.createFile(atPath: baseB, contents: Data())
        FileManager.default.createFile(atPath: baseC, contents: Data())
        FileManager.default.createFile(atPath: keysPath, contents: Data())

        let gameA = LibraryGame(
            titleID: "0100000000010000",
            name: "Game A",
            lastTarget: BuildTarget.mac,
            inputs: ["base": [baseA], "keys": [keysPath]]
        )
        let gameB = LibraryGame(
            titleID: "0100000000020000",
            name: "Game B",
            lastTarget: BuildTarget.mac,
            inputs: ["base": [baseB], "keys": [keysPath]]
        )
        let gameC = LibraryGame(
            titleID: "0100000000030000",
            name: "Game C",
            lastTarget: BuildTarget.mac,
            inputs: ["base": [baseC], "keys": [keysPath]]
        )
        library.upsert(gameA)
        library.upsert(gameB)
        library.upsert(gameC)

        // Stage Game A in the queue (waiting, not running)
        stores.queue.enqueue([
            QueueEntry(game: gameA, engineID: stores.engineSync.selection.engineID, target: BuildTarget.mac)
        ])
        XCTAssertTrue(stores.queue.hasWaiting)
        XCTAssertFalse(stores.build.running)

        let launcher = LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            artworkStore: makeArtworkStore()
        )

        // 1. Rebuilding Game B from package (no seed) appends to the staged queue
        launcher.triggerLibraryRebuild(gameB)
        XCTAssertEqual(stores.queue.entries.map(\.titleID), [gameA.titleID, gameB.titleID])

        // 2. Rebuilding Game C via handleRebuildFromPackage also appends without clearing A or B
        launcher.handleRebuildFromPackage(gameC, preferredTarget: BuildTarget.mac)
        XCTAssertEqual(stores.queue.entries.map(\.titleID), [gameA.titleID, gameB.titleID, gameC.titleID])
    }

    @MainActor func testFooterSelectAllToggleAlignsAndRespectsDisabledRows() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let stores = makeStores()
        let pad = PadFocus()
        let nspA = temporary.appendingPathComponent("fullA.nsp").path
        let nspB = temporary.appendingPathComponent("fullB.nsp").path
        fm.createFile(atPath: nspA, contents: Data())
        fm.createFile(atPath: nspB, contents: Data())

        var fastGame = LibraryGame(titleID: tidFast, name: "Fast Kart")
        fastGame.appPath = try makeMacApp(titleID: tidFast, name: "Fast Kart")

        var fullA = LibraryGame(titleID: "01000000000A0000", name: "Rebuild Alpha", inputs: ["base": [nspA]])
        fullA.appPath = try makeMacApp(titleID: fullA.titleID, name: "Rebuild Alpha")

        var fullB = LibraryGame(titleID: "01000000000B0000", name: "Rebuild Beta", inputs: ["base": [nspB]])
        fullB.appPath = try makeMacApp(titleID: fullB.titleID, name: "Rebuild Beta")

        var disabledFull = LibraryGame(titleID: "01000000000C0000", name: "Missing Package")
        disabledFull.appPath = try makeMacApp(titleID: disabledFull.titleID, name: "Missing Package")

        let library = GameLibrary(file: temporary.appendingPathComponent("library-select-all.json"))
        for g in [fastGame, fullA, fullB, disabledFull] { library.upsert(g) }

        let fastAssess = GameRefreshAssessment(
            heroState: .generalSync(fast: true), hasSpecificUpdate: false, versionLabel: "1.5.5",
            canFastRefreshMac: true, canFastRefreshIOS: false, needsMissingImgGuideIOS: false,
            missingOriginalPackage: false, hasUsableSeed: true
        )
        let fullAssess = GameRefreshAssessment(
            heroState: .generalSync(fast: false), hasSpecificUpdate: true, versionLabel: "1.5.5",
            canFastRefreshMac: false, canFastRefreshIOS: false, needsMissingImgGuideIOS: false,
            missingOriginalPackage: false, hasUsableSeed: false
        )
        let disabledAssess = GameRefreshAssessment(
            heroState: .generalSync(fast: false), hasSpecificUpdate: false, versionLabel: "1.5.5",
            canFastRefreshMac: false, canFastRefreshIOS: false, needsMissingImgGuideIOS: false,
            missingOriginalPackage: true, hasUsableSeed: false
        )

        // When every row is disabled, the footer select-all pad target is disabled (not focusable).
        let disabledOnlyAge = ToolsAge(
            older: [disabledFull.id],
            assessments: [disabledFull.id: disabledAssess]
        )
        let disabledHost = NSHostingView(
            rootView: BatchRefreshSheet(
                library: library, toolsAge: disabledOnlyAge, stores: stores, onConfirmed: {}, close: {}
            )
            .environmentObject(stores.localizer)
            .environmentObject(pad)
        )
        let window = OffscreenWindow(size: NSSize(width: 720, height: 680))
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = disabledHost
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        settle()
        XCTAssertNil(pad.frame(of: "batchRefresh.selectAll"), "All-disabled list must disable the select-all checkbox")

        // Mixed fast + enabled/disabled full rows:
        let mixedAge = ToolsAge(
            older: [fastGame.id, fullA.id, fullB.id, disabledFull.id],
            assessments: [
                fastGame.id: fastAssess,
                fullA.id: fullAssess,
                fullB.id: fullAssess,
                disabledFull.id: disabledAssess,
            ]
        )
        var confirmedCount = 0
        let mixedHost = NSHostingView(
            rootView: BatchRefreshSheet(
                library: library, toolsAge: mixedAge, stores: stores,
                onConfirmed: { confirmedCount += 1 }, close: {}
            )
            .environmentObject(stores.localizer)
            .environmentObject(pad)
        )
        window.contentView = mixedHost
        settle()

        let selectAllFrame = try XCTUnwrap(pad.frame(of: "batchRefresh.selectAll"))
        let firstRowFrame = try XCTUnwrap(pad.frame(of: "batchRefresh.game.\(fastGame.id.uuidString)"))
        XCTAssertEqual(selectAllFrame.minX, firstRowFrame.minX + DS.Space.s, accuracy: 1.5,
                       "Footer select-all checkbox leading edge aligns vertically with row checkboxes")
        XCTAssertNotNil(pad.frame(of: "batchRefresh.onlyFast"), "Initially both fast and full groups are selected")

        // 1. Toggle selectAll when all enabled rows are checked -> clears every selection (confirm becomes disabled).
        pad.focused = "batchRefresh.selectAll"
        pad.activate()
        settle()
        XCTAssertNil(pad.frame(of: "batchRefresh.confirm"), "Clearing all rows disables confirm")
        XCTAssertNil(pad.frame(of: "batchRefresh.onlyFast"))

        // 2. Partial selection (check fullA only) -> toggle selectAll selects ALL enabled rows while keeping disabledFull excluded.
        pad.focused = "batchRefresh.game.\(fullA.id.uuidString)"
        pad.activate()
        settle()
        XCTAssertNotNil(pad.frame(of: "batchRefresh.confirm"))

        pad.focused = "batchRefresh.selectAll"
        pad.activate()
        settle()

        pad.focused = "batchRefresh.confirm"
        pad.activate()
        settle()
        XCTAssertEqual(confirmedCount, 1)
        XCTAssertEqual(
            stores.queue.entries.map(\.titleID),
            [fastGame.titleID, fullA.titleID, fullB.titleID],
            "Select all re-selects every enabled row while keeping disabled rows excluded"
        )
    }

    @MainActor func testRebuildWithSeedOnUpToDateGameUsesFastRefreshAndTitleID() throws {
        let stores = makeStores()
        let repo = temporary.appendingPathComponent("repo-issue-2015")
        let buildScript = repo.appendingPathComponent(RepoLayout.buildScript)
        try fm.createDirectory(at: buildScript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# '--from-seed' '--cheat-dir' '--fetch-cheats'\n".utf8).write(to: buildScript)
        stores.repo.path = repo.path

        let tid = "010097F018538000"
        stores.build.home = temporary.path
        let seedDir = URL(fileURLWithPath: BuildSeedCache.seedDirectory(for: tid, seedRoot: stores.build.seedCacheRoot))
        try fm.createDirectory(at: seedDir.appendingPathComponent("ExeFS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: seedDir.appendingPathComponent("shader/pkg"), withIntermediateDirectories: true)
        try fm.createDirectory(at: seedDir.appendingPathComponent("shader/ios"), withIntermediateDirectories: true)
        try Data("stub".utf8).write(to: seedDir.appendingPathComponent("ExeFS/main"))
        try Data(#"{"schema":1,"title_id":"010097F018538000","gfx_api":"gl"}"#.utf8).write(to: seedDir.appendingPathComponent("seed.json"))

        let appPath = try makeMacApp(titleID: tid, name: "DAVE THE DIVER")
        let imgURL = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img")
        try fm.createDirectory(at: imgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("DMROMFS1".utf8).write(to: imgURL)

        var game = LibraryGame(titleID: tid, name: "DAVE THE DIVER")
        game.appPath = appPath
        // Original NSP was deleted after building, and game is already up-to-date (not in toolsAge.older).
        game.inputs = ["base": [temporary.appendingPathComponent("deleted-dave.nsp").path]]
        let library = GameLibrary(file: temporary.appendingPathComponent("library-2015.json"))
        library.upsert(game)
        let pad = PadFocus()
        let launcher = LauncherView(
            stores: stores,
            library: library,
            performStartupChecks: false,
            olderTools: [],
            padFocus: pad,
            artworkStore: makeArtworkStore()
        )

        // Stage a waiting entry so enqueueSingleGameRefresh appends without immediately launching build_ipa_from_nsp.py.
        let blocker = QueueEntry(
            gameID: UUID(),
            titleID: "0100000000000001",
            name: "Queued Blocker",
            target: BuildTarget.mac,
            inputs: [:],
            outputDirectory: temporary.path,
            engineID: stores.engineSync.selection.engineID
        )
        stores.queue.enqueue([blocker])

        launcher.handleRebuildWithSeed(game, targets: [BuildTarget.mac], reusedImgPath: imgURL.path)
        let rebuilt = try XCTUnwrap(stores.queue.entries.first { $0.titleID == tid })
        XCTAssertTrue(rebuilt.fastRefresh, "Use seed and .img rebuild must stay on --from-seed fastRefresh even when game is already up-to-date")
        XCTAssertEqual(rebuilt.target, BuildTarget.mac)
        XCTAssertEqual(rebuilt.externalImgPath, imgURL.path)
    }
}
