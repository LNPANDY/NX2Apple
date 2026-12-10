import Combine
import XCTest
@testable import NXModel
@testable import NXCore

@MainActor final class MacNativeGamesBuildStoreTests: XCTestCase {
    private final class FakeRepo: RepoLocation {
        var path: String
        var isRepo = true
        var isGit = true
        init(path: String) { self.path = path }
    }

    private final class FakeDeps: DependencyInstalling {
        var pythonPath = "/usr/bin/python3"
        var dotnetPath = "/usr/bin/true"
        var checked = true
        var allPresent = true
        var deps: [Dep] = []
        func isInstalling(_ id: String) -> Bool { false }
        func install(_ dep: Dep) -> Task<Void, Never> { Task {} }
    }

    private final class FakeEngine: EngineSyncing {
        func syncEngine(then: ((Bool) -> Void)?) -> Task<Void, Never> {
            then?(true)
            return Task {}
        }
    }

    private final class FakeDevices: InstallTarget {
        var installDevice = "device-1"
        var signingTeam = "TEAM1"
        var exportIPA = false
        var exportOneGame = false
        var driveFolder = ""
        var devices: [AppleDevice] = []
        var xcrun = "/usr/bin/true"
        var readTeams: @Sendable () -> [SigningTeam] = { [] }
        func deviceName(_ udid: String) -> String { "iPhone" }
        nonisolated func askCopy(_ plan: ShellCopyPlan) -> ShellCopyDecision { .skip }
        nonisolated func setWaiting(_ on: Bool) {}
        nonisolated var waitCancelled: Bool { false }
        func copyEnded() {}
    }

    private final class ChunkedRunner: ProcessRunner, @unchecked Sendable {
        var chunks: [Data] = []
        var exitStatus: Int32 = 0
        var shouldThrowOnStart = false
        var onStartInspect: ((ProcessLaunch) -> Void)?
        var captureAnswer: (ProcessLaunch) -> ProcessResult = { _ in ProcessResult() }
        var streamLinesHandler: ((ProcessLaunch, (RunningProcess) -> Void, (String) -> Void) -> ProcessResult)?

        func capture(_ launch: ProcessLaunch) -> ProcessResult { captureAnswer(launch) }
        var streamHandler: ((ProcessLaunch, (String) -> Void) -> Bool)?
        func stream(_ launch: ProcessLaunch, line: @escaping (String) -> Void) -> Bool {
            if let streamHandler { return streamHandler(launch, line) }
            if launch.arguments.contains(where: { $0.contains("open_fonts") }) {
                line("[deps] making NotoSans")
                line("NX2APPLE_OPEN_FONTS=/tmp/auto-shared-fonts")
                return true
            }
            return true
        }
        func streamLines(_ launch: ProcessLaunch, started: @escaping (RunningProcess) -> Void, line: @escaping (String) -> Void) -> ProcessResult {
            if let handler = streamLinesHandler { return handler(launch, started, line) }
            started(FakeRunningProcess())
            return ProcessResult(status: 0)
        }
        func start(_ launch: ProcessLaunch, onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> RunningProcess {
            onStartInspect?(launch)
            if shouldThrowOnStart { throw CocoaError(.fileNoSuchFile) }
            for chunk in chunks { onOutput(chunk) }
            onExit(exitStatus)
            return FakeRunningProcess()
        }
    }

    private var defaults: UserDefaults!
    private var temporary: URL!
    private var repo: FakeRepo!
    private let deps = FakeDeps()
    private let engine = FakeEngine()
    private let devices = FakeDevices()
    private let localizer = Localizer(.en)
    private var originalFeatureEnabled = false
    private var originalCustomPy314: [String]? = nil
    private var fakePy314Path = ""

    override func setUpWithError() throws {
        originalFeatureEnabled = MacNativeGamesBuilder.featureEnabled
        originalCustomPy314 = MacNativeGamesBuilder.customPython314Candidates
        MacNativeGamesBuilder.featureEnabled = true
        defaults = TestDefaults.make("nxmodel-mng-build-tests")
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("mng-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        repo = FakeRepo(path: temporary.appendingPathComponent("repo").path)
        let pyDir = temporary.appendingPathComponent("fake-py314/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: pyDir, withIntermediateDirectories: true)
        let pyURL = pyDir.appendingPathComponent("python3.14")
        try Data("#!/bin/sh\n".utf8).write(to: pyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyURL.path)
        fakePy314Path = pyURL.path
        MacNativeGamesBuilder.customPython314Candidates = [fakePy314Path]
    }

    override func tearDownWithError() throws {
        MacNativeGamesBuilder.featureEnabled = originalFeatureEnabled
        MacNativeGamesBuilder.customPython314Candidates = originalCustomPy314
        try? FileManager.default.removeItem(at: temporary)
    }

    private func defaultMNGCaptureAnswer(_ launch: ProcessLaunch) -> ProcessResult {
        if launch.arguments.contains(where: { $0.contains("sys.version_info") }) {
            return ProcessResult(status: 0, out: "3.14\n")
        }
        if launch.arguments.contains(where: { $0.contains("open_fonts") }) {
            return ProcessResult(status: 0, out: "NX2APPLE_OPEN_FONTS=/tmp/auto-shared-fonts\n")
        }
        return ProcessResult(status: 0, out: "")
    }

    private func makeFakeMNGTree() throws -> String {
        let root = temporary.appendingPathComponent("fake-mng")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("games/totk"), withIntermediateDirectories: true)
        try Data("#!/usr/bin/env python3\n".utf8).write(to: root.appendingPathComponent("build_app.py"))
        return root.path
    }

    func testPersistenceAndFeatureDisabledFallback() throws {
        let runner = ChunkedRunner()
        let mngTree = try makeFakeMNGTree()
        let store1 = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store1.buildUpstream = .macNativeGames
        store1.macNativeGamesPath = mngTree

        let store2 = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        XCTAssertEqual(store2.buildUpstream, .macNativeGames)
        XCTAssertEqual(store2.macNativeGamesPath, mngTree)

        MacNativeGamesBuilder.featureEnabled = false
        let store3 = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        XCTAssertEqual(store3.buildUpstream, .nxnative)
    }

    func testMacOnlyGate() throws {
        let runner = ChunkedRunner()
        var runnerStarted = false
        runner.onStartInspect = { _ in runnerStarted = true }
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.buildUpstream = .macNativeGames
        store.target = BuildTarget.ios
        XCTAssertEqual(store.target, BuildTarget.mac, "a Mac-only engine keeps the Mac target")

        let base = temporary.appendingPathComponent("Game [0100F2C0115B6000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        store.startBuild()

        XCTAssertFalse(runnerStarted)
        XCTAssertFalse(store.running)
        XCTAssertNotEqual(store.doneNote, localizer.t("upstream.mngMacOnly"), "no iOS build to refuse")
    }

    func testGameWithoutScriptInTreeShowsUnsupportedGameNotToolsOld() throws {
        let runner = ChunkedRunner()
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.target = BuildTarget.mac
        // The fake tree ships no games/dread/build.py, like a tree from which MNG dropped the game.
        store.macNativeGamesPath = try makeFakeMNGTree()
        let dreadID = "010093801237C000"
        let base = temporary.appendingPathComponent("Dread [\(dreadID)].nsp")
        try Data([0]).write(to: base)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.buildUpstream = .macNativeGames

        let problem = try XCTUnwrap(store.macNativeGamesProblem())
        XCTAssertEqual(problem, String(format: localizer.t("upstream.mngUnsupportedGame"), dreadID))
        XCTAssertFalse(problem.contains("build.py"))
    }

    func testTreeAndGameValidation() throws {
        let runner = ChunkedRunner()
        var runnerStarted = false
        runner.onStartInspect = { _ in runnerStarted = true }
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.buildUpstream = .macNativeGames
        store.target = BuildTarget.mac
        let base = temporary.appendingPathComponent("Game [0100F2C0115B6000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        store.macNativeGamesPath = ""
        store.startBuild()
        XCTAssertFalse(runnerStarted)
        XCTAssertEqual(store.doneNote, localizer.t("upstream.mngMissing"))

        store.macNativeGamesPath = temporary.appendingPathComponent("invalid").path
        store.startBuild()
        XCTAssertFalse(runnerStarted)
        XCTAssertTrue(store.doneNote.contains("not a MacNativeGames folder"))

        let validTree = try makeFakeMNGTree()
        store.macNativeGamesPath = validTree

        // Unsupported 16-hex title ID cannot switch to MNG and auto-reverts if an unsupported game is chosen.
        let unsupportedBase = temporary.appendingPathComponent("Unsupported [0100152000022000].nsp")
        try Data([0]).write(to: unsupportedBase)
        store.updateSlot("base") { $0.paths = [unsupportedBase.path] }
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertTrue(store.isMNGBlockedByCurrentGame)
        XCTAssertFalse(store.canSelectUpstream(.macNativeGames))

        // Unrecognized title ID (no 16-hex ID, Default-Deny) also blocks MNG selection and auto-reverts to nxnative.
        let unknownBase = temporary.appendingPathComponent("MysteryGame.nsp")
        try Data([0]).write(to: unknownBase)
        store.updateSlot("base") { $0.paths = [unknownBase.path] }
        store.buildUpstream = .macNativeGames
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertTrue(store.isMNGBlockedByCurrentGame)
        XCTAssertFalse(store.canSelectUpstream(.macNativeGames))
        XCTAssertFalse(runnerStarted)
    }

    func testAutoRevertsToNxnativeAcrossAllEntryPointsAndRecommendsOnSupportedFive() throws {
        let runner = ChunkedRunner()
        let mngTree = try makeFakeMNGTree()
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.macNativeGamesPath = mngTree

        let supportedBase = temporary.appendingPathComponent("TOTK [0100F2C0115B6000].nsp")
        let unsupportedBase = temporary.appendingPathComponent("MarioKart [0100152000022000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: supportedBase)
        try Data([0]).write(to: unsupportedBase)
        try Data([0]).write(to: keys)
        store.updateSlot("keys") { $0.paths = [keys.path] }

        // 1. Supported 5-game on nxnative triggers recommendation; switching turns on MNG + Mac target.
        store.updateSlot("base") { $0.paths = [supportedBase.path] }
        XCTAssertTrue(store.isCurrentGameMNGSupported)
        XCTAssertFalse(store.isMNGBlockedByCurrentGame)
        XCTAssertTrue(store.shouldRecommendMacNativeGames)
        store.target = BuildTarget.ios
        store.switchToMacNativeGamesForCurrentGame()
        XCTAssertEqual(store.buildUpstream, .macNativeGames)
        XCTAssertEqual(store.target, BuildTarget.mac)
        XCTAssertFalse(store.shouldRecommendMacNativeGames)

        // 2. Picking an unsupported package immediately reverts to nxnative and locks MNG selection.
        store.updateSlot("base") { $0.paths = [unsupportedBase.path] }
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertTrue(store.isMNGBlockedByCurrentGame)
        XCTAssertFalse(store.canSelectUpstream(.macNativeGames))
        store.selectUpstream(.macNativeGames)
        XCTAssertEqual(store.buildUpstream, .nxnative)

        // 3. Scanning a non-5 Switch 2 dump folder while on MNG reverts to nxnative and accepts the folder.
        store.updateSlot("base") { $0.paths = [supportedBase.path] }
        store.selectUpstream(.macNativeGames)
        XCTAssertEqual(store.buildUpstream, .macNativeGames)
        let otherDump = temporary.appendingPathComponent("OtherSwitch2")
        try FileManager.default.createDirectory(at: otherDump.appendingPathComponent("base/exefs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDump.appendingPathComponent("base/romfs"), withIntermediateDirectories: true)
        try syntheticNPDM(programID: 0x040077201BE50000).write(to: otherDump.appendingPathComponent("base/exefs/main.npdm"))
        store.scan(folder: otherDump.path)
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertNotNil(store.gameFolder)
        XCTAssertFalse(store.gameFolderRefused)

        // 4. Dropping an unsupported NSP while on MNG reverts to nxnative.
        store.leaveGameFolder()
        store.updateSlot("base") { $0.paths = [supportedBase.path] }
        store.selectUpstream(.macNativeGames)
        XCTAssertEqual(store.buildUpstream, .macNativeGames)
        store.take(dropped: [unsupportedBase.path])
        XCTAssertEqual(store.buildUpstream, .nxnative)

        // 5. Multi-game selectedTitleID picking a non-12 title reverts to nxnative; picking Pokopia keeps MNG.
        store.updateSlot("base") { $0.paths = [] }
        store.selectUpstream(.macNativeGames)
        store.selectedTitleID = "0100152000022000"
        XCTAssertEqual(store.buildUpstream, .nxnative)

        store.selectedTitleID = "0400A3A01EE4C000"
        XCTAssertTrue(store.shouldRecommendMacNativeGames)
        store.downloadAndSwitchToMacNativeGames()
        XCTAssertEqual(store.buildUpstream, .macNativeGames)
    }

    func testBuildWithoutNxnativeRepoAndPreservesWorkDir() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        runner.captureAnswer = defaultMNGCaptureAnswer
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        defaults.set(false, forKey: MacPreflight.defaultsKey)
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac

        let tid = "0100F2C0115B6000"
        let base = temporary.appendingPathComponent("Zelda [\(tid)].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }
        store.outDir = temporary.appendingPathComponent("out").path
        try FileManager.default.createDirectory(atPath: store.outDir, withIntermediateDirectories: true)

        XCTAssertTrue(store.canBuild)

        var launchedCommand: [String] = []
        runner.onStartInspect = { launch in
            launchedCommand = [launch.executable] + launch.arguments
            guard let outFlagIndex = launch.arguments.firstIndex(of: "-o"),
                  outFlagIndex + 1 < launch.arguments.count,
                  let workFlagIndex = launch.arguments.firstIndex(of: "--work"),
                  workFlagIndex + 1 < launch.arguments.count else { return }
            let builderApp = URL(fileURLWithPath: launch.arguments[outFlagIndex + 1])
            let workDirURL = URL(fileURLWithPath: launch.arguments[workFlagIndex + 1])
            let romfsDir = workDirURL.appendingPathComponent("extract/v1/RomFS")
            let aocDir = workDirURL.appendingPathComponent("aoc")
            try? FileManager.default.createDirectory(at: romfsDir, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: aocDir, withIntermediateDirectories: true)
            try? Data("extracted-romfs".utf8).write(to: romfsDir.appendingPathComponent("data.bin"))
            try? Data("extracted-aoc".utf8).write(to: aocDir.appendingPathComponent("pack.bin"))

            let macosDir = builderApp.appendingPathComponent("Contents/MacOS")
            try? FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
            let exeURL = macosDir.appendingPathComponent("totk")
            try? Data([0xCF, 0xFA, 0xED, 0xFE]).write(to: exeURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)

            let info: [String: Any] = [
                "CFBundleIdentifier": "org.macnativegames.totk",
                "CFBundleExecutable": "totk",
                "CFBundleName": "TOTK"
            ]
            if let plistData = try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0) {
                try? plistData.write(to: builderApp.appendingPathComponent("Contents/Info.plist"))
            }
        }

        store.startBuild()

        let deadline = Date().addingTimeInterval(3)
        while (!store.done || launchedCommand.isEmpty) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(launchedCommand.isEmpty)
        XCTAssertEqual(launchedCommand[0], fakePy314Path)
        XCTAssertEqual(launchedCommand[1], "\(validTree)/build_app.py")
        XCTAssertTrue(launchedCommand.contains("--platform"))
        XCTAssertTrue(launchedCommand.contains("macos"))
        XCTAssertTrue(launchedCommand.contains("--shared-fonts"))
        XCTAssertTrue(launchedCommand.contains("/tmp/auto-shared-fonts"))
        XCTAssertTrue(store.logTail.contains("[deps] making NotoSans"), "Shared fonts output must stream into build log")
        XCTAssertFalse(store.logTail.contains("NX2APPLE_OPEN_FONTS="), "Internal open_fonts marker must be filtered from visible build log")

        XCTAssertTrue(store.done)
        XCTAssertFalse(store.macAppPath.isEmpty)
        XCTAssertTrue(store.macAppPath.hasSuffix("TOTK [MacNativeGames].app"))

        let preservedRomFS = URL(fileURLWithPath: store.effectiveWorkDir).appendingPathComponent("extract/v1/RomFS/data.bin")
        let preservedAOC = URL(fileURLWithPath: store.effectiveWorkDir).appendingPathComponent("aoc/pack.bin")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: preservedRomFS.path),
            "MacNativeGames extract/v1/RomFS must not be wiped by PostBuildCleanup"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: preservedAOC.path),
            "MacNativeGames aoc must not be wiped by PostBuildCleanup"
        )
    }

    func testBuildFailureSurfacesMacNativeGamesErrorLine() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        runner.captureAnswer = defaultMNGCaptureAnswer
        runner.chunks = [Data("checking files\nERROR: missing shared fonts\n".utf8)]
        runner.exitStatus = 1

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac

        let base = temporary.appendingPathComponent("Zelda [0100F2C0115B6000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        store.startBuild()
        let failDeadline = Date().addingTimeInterval(3)
        while store.running && Date() < failDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(store.running)
        XCTAssertFalse(store.done)
        XCTAssertNil(store.failure)
        XCTAssertTrue(store.doneNote.contains("ERROR: missing shared fonts"))
    }

    func testSelectingOrRestoringMacNativeGamesAutoSwitchesTargetToMacAndTriggersUpstreamChanged() throws {
        let runner = ChunkedRunner()
        let mngTree = try makeFakeMNGTree()
        var upstreamChangeCount = 0
        let store = BuildStore(
            localizer: localizer,
            runner: runner,
            repo: repo,
            deps: deps,
            engine: engine,
            devices: devices,
            defaults: defaults
        )
        store.macNativeGamesPath = mngTree
        store.upstreamChanged = { upstreamChangeCount += 1 }
        store.target = BuildTarget.ios
        XCTAssertEqual(store.target, BuildTarget.ios)

        store.selectUpstream(.macNativeGames)
        XCTAssertEqual(store.buildUpstream, EngineUpstreamKind.macNativeGames)
        XCTAssertEqual(store.target, BuildTarget.mac)
        XCTAssertEqual(upstreamChangeCount, 1)

        // Simulate persisted iOS target alongside MacNativeGames in UserDefaults; init must normalize to Mac.
        defaults.set(BuildTarget.ios, forKey: BuildStore.targetKey)
        defaults.set(EngineUpstreamKind.macNativeGames.rawValue, forKey: BuildStore.buildUpstreamKey)
        let restored = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        XCTAssertEqual(restored.buildUpstream, EngineUpstreamKind.macNativeGames)
        XCTAssertEqual(restored.target, BuildTarget.mac)
    }

    func testSharedFontsFailureClassifiesAndFixButtonSwitchesBackToNxnative() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        runner.captureAnswer = defaultMNGCaptureAnswer
        runner.chunks = [
            Data("checking files\nERROR: Standard NSP packages do not include system shared fonts; pass --firmware <dir> or --shared-fonts <dir>\n".utf8)
        ]
        runner.exitStatus = 1

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac

        let base = temporary.appendingPathComponent("Zelda [0100F2C0115B6000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        store.startBuild()
        let sfDeadline = Date().addingTimeInterval(3)
        while store.running && Date() < sfDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(store.running)
        XCTAssertFalse(store.done)
        XCTAssertEqual(store.failure?.kind, .mngSharedFonts)
        XCTAssertEqual(store.doneNote, localizer.t("macFail.mngSharedFonts.what"))

        store.fixBuildFailure(.mngSharedFonts)
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertNil(store.failure)
    }

    private func syntheticNPDM(programID: UInt64) -> Data {
        var d = [UInt8](repeating: 0, count: 0x100)
        d.replaceSubrange(0..<4, with: Array("META".utf8))
        d[0x70] = 0x80
        d[0x74] = 0x40
        d.replaceSubrange(0x80..<0x84, with: Array("ACI0".utf8))
        for i in 0..<8 {
            d[0x90 + i] = UInt8((programID >> (8 * UInt64(i))) & 0xFF)
        }
        return Data(d)
    }

    private func syntheticNUP(baseTID: UInt64, updateTID: UInt64, updateVersion: UInt32, dlcTID: UInt64) -> Data {
        func put(_ d: inout [UInt8], _ o: Int, _ v: UInt64, _ n: Int) {
            for i in 0..<n {
                d[o + i] = UInt8((v >> (8 * UInt64(i))) & 0xFF)
            }
        }
        let count = 3
        let tableSize = 0x30 + count * 0x40
        var d = [UInt8](repeating: 0, count: 0x80 + tableSize)
        d.replaceSubrange(0..<4, with: [0x4E, 0x55, 0x50, 0x01])
        put(&d, 0x08, 0x80, 8)
        put(&d, 0x10, UInt64(tableSize), 8)
        put(&d, 0x40, UInt64(d.count), 8)
        put(&d, 0x48, UInt64(count), 4)
        d.replaceSubrange(0x80..<0x84, with: [0x54, 0x4F, 0x43, 0x01])
        put(&d, 0x80 + 0x30, baseTID, 8)
        put(&d, 0x80 + 0x30 + 0x40, updateTID, 8)
        put(&d, 0x80 + 0x30 + 0x40 + 20, UInt64(updateVersion), 4)
        d[0x80 + 0x30 + 0x40 + 24] = 1
        put(&d, 0x80 + 0x30 + 0x80, dlcTID, 8)
        d[0x80 + 0x30 + 0x80 + 24] = 2
        return Data(d)
    }

    func testUnencryptedNUPAndDumpFolderOmitKeysUpdateAndDLCArguments() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        runner.captureAnswer = defaultMNGCaptureAnswer
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        defaults.set(false, forKey: MacPreflight.defaultsKey)
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac
        store.outDir = temporary.appendingPathComponent("out").path
        try FileManager.default.createDirectory(atPath: store.outDir, withIntermediateDirectories: true)

        var launchedArgs: [String] = []
        runner.onStartInspect = { launch in
            launchedArgs = launch.arguments
        }

        // 1. Single .nup filling base, update, and dlc slots (Issue #1450: 0400486024DEC000).
        let nupURL = temporary.appendingPathComponent("Ocarina [0400486024DEC000][v131072].nup")
        try syntheticNUP(
            baseTID: 0x0400486024DEC000,
            updateTID: 0x0400486024DEC800,
            updateVersion: 131072,
            dlcTID: 0x0400486024DED001
        ).write(to: nupURL)
        store.scan(folder: nupURL.path)
        XCTAssertEqual(store.gameFolder?.nup, nupURL.path)
        XCTAssertEqual(store.updatePath, nupURL.path)
        XCTAssertEqual(store.dlcPaths, [nupURL.path])

        store.startBuild()
        let dl1 = Date().addingTimeInterval(3)
        while (launchedArgs.isEmpty || store.running) && Date() < dl1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(launchedArgs.isEmpty)
        XCTAssertEqual(launchedArgs[1], nupURL.path)
        XCTAssertFalse(launchedArgs.contains("-k"))
        XCTAssertFalse(launchedArgs.contains("--update"))
        XCTAssertFalse(launchedArgs.contains("--dlc"))

        // 2. Switch 2 unpacked dump folder where updatePath != gameInput (<folder>/updates/131072).
        launchedArgs = []
        let dumpDir = temporary.appendingPathComponent("OOT_Dump")
        let fm = FileManager.default
        try fm.createDirectory(at: dumpDir.appendingPathComponent("base/exefs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dumpDir.appendingPathComponent("base/romfs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dumpDir.appendingPathComponent("updates/131072/romfs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dumpDir.appendingPathComponent("dlc/0400486024ded001/0/romfs"), withIntermediateDirectories: true)
        try syntheticNPDM(programID: 0x0400486024DEC000).write(to: dumpDir.appendingPathComponent("base/exefs/main.npdm"))
        store.scan(folder: dumpDir.path)
        XCTAssertEqual(store.gameFolder?.folder, dumpDir.path)
        XCTAssertEqual(store.updatePath, dumpDir.appendingPathComponent("updates/131072").path)
        XCTAssertEqual(store.dlcPaths, [dumpDir.appendingPathComponent("dlc/0400486024ded001").path])

        store.startBuild()
        let dl2 = Date().addingTimeInterval(3)
        while (launchedArgs.isEmpty || store.running) && Date() < dl2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(launchedArgs.isEmpty)
        XCTAssertEqual(launchedArgs[1], dumpDir.path)
        XCTAssertFalse(launchedArgs.contains("-k"))
        XCTAssertFalse(launchedArgs.contains("--update"))
        XCTAssertFalse(launchedArgs.contains("--dlc"))
    }

    func testEncryptedNSPWithSeparateUpdateAndDLCKeepsKeysUpdateAndDLCArguments() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        runner.captureAnswer = defaultMNGCaptureAnswer
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        defaults.set(false, forKey: MacPreflight.defaultsKey)
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac
        store.outDir = temporary.appendingPathComponent("out").path
        try FileManager.default.createDirectory(atPath: store.outDir, withIntermediateDirectories: true)

        let base = temporary.appendingPathComponent("Zelda [0100F2C0115B6000].nsp")
        let update = temporary.appendingPathComponent("Zelda Update [0100F2C0115B6800].nsp")
        let dlc = temporary.appendingPathComponent("Zelda DLC [0100F2C0115B7001].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: update)
        try Data([0]).write(to: dlc)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("update") { $0.paths = [update.path] }
        store.updateSlot("dlc") { $0.paths = [dlc.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        var launchedArgs: [String] = []
        runner.onStartInspect = { launch in
            launchedArgs = launch.arguments
        }

        store.startBuild()
        let dl = Date().addingTimeInterval(3)
        while (launchedArgs.isEmpty || store.running) && Date() < dl {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(launchedArgs.firstIndex(of: "-k").map { launchedArgs[$0 + 1] }, keys.path)
        XCTAssertEqual(launchedArgs.firstIndex(of: "--update").map { launchedArgs[$0 + 1] }, update.path)
        XCTAssertEqual(launchedArgs.firstIndex(of: "--dlc").map { launchedArgs[$0 + 1] }, dlc.path)
    }

    func testAutoInstallsPython314WhenMissingBeforeRunningMNG() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let installedPyURL = temporary.appendingPathComponent("uv-installed/bin/python3.14")
        MacNativeGamesBuilder.customPython314Candidates = [installedPyURL.path]

        var sawUVInstall = false
        let runner = ChunkedRunner()
        runner.streamHandler = { launch, line in
            if launch.arguments.joined(separator: " ").contains("uv/install.sh") {
                sawUVInstall = true
                try? FileManager.default.createDirectory(at: installedPyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data("#!/bin/sh\n".utf8).write(to: installedPyURL)
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installedPyURL.path)
                line("Installed Python 3.14")
                return true
            }
            return true
        }
        runner.captureAnswer = defaultMNGCaptureAnswer

        var launchedExec = ""
        var launchedPath = ""
        var launchedTmpDir = ""
        var launchedPythonPath = ""
        runner.onStartInspect = { launch in
            launchedExec = launch.executable
            launchedPath = launch.environment?["PATH"] ?? ""
            launchedTmpDir = launch.environment?["TMPDIR"] ?? ""
            launchedPythonPath = launch.environment?["PYTHONPATH"] ?? ""
        }

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac
        let base = temporary.appendingPathComponent("Zelda [0100F2C0115B6000].xci")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        store.startBuild()
        let dl = Date().addingTimeInterval(3)
        while launchedExec.isEmpty && Date() < dl {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertTrue(sawUVInstall, "Missing Python 3.14 must trigger rootless uv install")
        XCTAssertEqual(launchedExec, installedPyURL.path)
        XCTAssertTrue(launchedPath.hasPrefix(installedPyURL.deletingLastPathComponent().path + ":"))
        let expectedTmp = store.effectiveWorkDir + "/.tmp"
        XCTAssertEqual(launchedTmpDir, expectedTmp)
        XCTAssertFalse(launchedPythonPath.contains("python-packages"), "a build without NSZ or XCZ must not get the nsz folder (#1500)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedTmp))
    }

    func testStopDuringMNGPrepNszInstallResetsStateWithoutFailure() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let dreadDir = URL(fileURLWithPath: validTree).appendingPathComponent("games/dread")
        try FileManager.default.createDirectory(at: dreadDir, withIntermediateDirectories: true)
        try Data("#!/usr/bin/env python3\n".utf8).write(to: dreadDir.appendingPathComponent("build.py"))
        let runner = ChunkedRunner()
        runner.captureAnswer = { launch in
            if launch.arguments.contains("import nsz") {
                return ProcessResult(status: 1, out: "")
            }
            return self.defaultMNGCaptureAnswer(launch)
        }
        var launchedBuildApp = false
        runner.onStartInspect = { _ in launchedBuildApp = true }

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac

        // Per-game script (Metroid Dread) with .nsz creates an isolated nsz-venv without mutating py314.
        let base = temporary.appendingPathComponent("Dread [010093801237C000].nsz")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        runner.streamHandler = { [weak store] launch, _ in
            if launch.arguments.contains("venv") {
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        store?.stop()
                        sem.signal()
                    }
                }
                _ = sem.wait(timeout: .now() + 2)
                return false
            }
            return true
        }

        store.startBuild()
        let dl = Date().addingTimeInterval(3)
        while store.running && Date() < dl {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(launchedBuildApp)
        XCTAssertFalse(store.running)
        XCTAssertFalse(store.stopping)
        XCTAssertFalse(store.installPhaseActive)
        XCTAssertTrue(store.stages.isEmpty)
        XCTAssertEqual(store.doneNote, localizer.t("msg.stopped"))
    }

    func testMNGNszInstallTargetsTheLauncherFolderForAnExternallyManagedPython() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let nszVenvDir = Toolchain.nszVenvDir(home: temporary.path)
        let nszVenvPy = nszVenvDir + "/bin/python3"
        let nszVenvBin = nszVenvDir + "/bin/nsz"
        let runner = ChunkedRunner()
        runner.captureAnswer = { launch in
            if launch.arguments.contains("import nsz") {
                return ProcessResult(status: 1, out: "")
            }
            return self.defaultMNGCaptureAnswer(launch)
        }
        var pipExecutable = ""
        var pipArguments: [String] = []
        runner.streamHandler = { launch, _ in
            if launch.arguments.contains("-m") && launch.arguments.contains("venv") {
                let fm = FileManager.default
                try? fm.createDirectory(atPath: nszVenvDir + "/bin", withIntermediateDirectories: true)
                try? Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: nszVenvPy))
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nszVenvPy)
                return true
            }
            if launch.arguments.contains("pip") && launch.arguments.contains("nsz") {
                pipExecutable = launch.executable
                pipArguments = launch.arguments
                let fm = FileManager.default
                try? Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: nszVenvBin))
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nszVenvBin)
                return launch.executable.hasPrefix(nszVenvDir + "/")
            }
            return true
        }

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac
        let base = temporary.appendingPathComponent("Zelda [0100F2C0115B6000].xcz")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: base)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [base.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        store.startBuild()
        let dl = Date().addingTimeInterval(3)
        while pipArguments.isEmpty && Date() < dl {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertTrue(pipExecutable.hasPrefix(nszVenvDir + "/"), "pip executable was \(pipExecutable)")
        XCTAssertFalse(pipArguments.contains("--break-system-packages"))
        XCTAssertTrue(pipArguments.contains("install"))
        XCTAssertTrue(pipArguments.contains("nsz"))
    }

    func testQueueAndHintedTitleIDFallbackForMNG() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.macNativeGamesPath = validTree

        let keys = temporary.appendingPathComponent("prod.keys")
        let mk8dNoTag = temporary.appendingPathComponent("MarioKart.nsp")
        let totkTagged = temporary.appendingPathComponent("TOTK [0100F2C0115B6000].nsp")
        try Data([0]).write(to: keys)
        try Data([0]).write(to: mk8dNoTag)
        try Data([0]).write(to: totkTagged)

        // 1. iOS queue entry reverts MNG to nxnative even for a supported title ID.
        devices.exportIPA = true
        store.buildUpstream = .macNativeGames
        let iosEntry = QueueEntry(
            titleID: "0100F2C0115B6000",
            name: "TOTK",
            target: BuildTarget.ios,
            inputs: ["base": [totkTagged.path], "keys": [keys.path]],
            outputDirectory: temporary.path,
            engineID: "main"
        )
        _ = store.startQueued(iosEntry)
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertNotEqual(store.doneNote, localizer.t("upstream.mngMacOnly"))

        // 2. Mac queue entry with non-12 titleID and untagged filename reverts MNG and blocks MNG via hintedTitleID.
        store.buildUpstream = .macNativeGames
        let macUnsupportedEntry = QueueEntry(
            titleID: "0100152000022000",
            name: "Mario Kart 8 Deluxe",
            target: BuildTarget.mac,
            inputs: ["base": [mk8dNoTag.path], "keys": [keys.path]],
            outputDirectory: temporary.path,
            engineID: "main"
        )
        _ = store.startQueued(macUnsupportedEntry)
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertEqual(store.detectedGameTitleID16, "0100152000022000")
        XCTAssertTrue(store.isMNGBlockedByCurrentGame)

        // 3. Switching base slot clears stale hintedTitleID.
        store.updateSlot("base") { $0.paths = [totkTagged.path] }
        XCTAssertNil(store.hintedTitleID)
        XCTAssertFalse(store.isMNGBlockedByCurrentGame)
        XCTAssertTrue(store.isCurrentGameMNGSupported)
    }

    func testStartMacNativeGamesBuildWithSpacedWorkDirInjectsSpacelessTMPDIR() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let runner = ChunkedRunner()
        runner.captureAnswer = { self.defaultMNGCaptureAnswer($0) }

        var capturedLaunch: ProcessLaunch?
        runner.onStartInspect = { launch in
            capturedLaunch = launch
        }

        let spacelessHome = temporary.appendingPathComponent("home_no_space")
        try FileManager.default.createDirectory(at: spacelessHome, withIntermediateDirectories: true)

        let spacedGameDir = temporary.appendingPathComponent("The Legend of Zelda Ocarina of Time [0400486024DEC000]")
        try FileManager.default.createDirectory(at: spacedGameDir, withIntermediateDirectories: true)
        let nupFile = spacedGameDir.appendingPathComponent("The Legend of Zelda Ocarina of Time [0400486024DEC000][v131072].nup")
        try Data([0]).write(to: nupFile)

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = spacelessHome.path
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac
        store.updateSlot("base") { $0.paths = [nupFile.path] }

        store.startBuild()
        let dl = Date().addingTimeInterval(3)
        while capturedLaunch == nil && Date() < dl {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        let launch = try XCTUnwrap(capturedLaunch)
        guard let workIdx = launch.arguments.firstIndex(of: "--work"), workIdx + 1 < launch.arguments.count else {
            XCTFail("Missing --work argument: \(launch.arguments)")
            return
        }
        let workArg = launch.arguments[workIdx + 1]
        XCTAssertTrue(workArg.contains(" "), "Expected spaced work folder for regression coverage, got \(workArg)")

        let tmpDir = try XCTUnwrap(launch.environment?["TMPDIR"])
        XCTAssertFalse(tmpDir.isEmpty)
        XCTAssertFalse(tmpDir.contains(" "), "MNG TMPDIR must not contain spaces, got \(tmpDir)")
        XCTAssertFalse(tmpDir.contains("Application Support"))
        XCTAssertEqual(tmpDir, spacelessHome.path + "/Library/Caches/NX2Apple/tmp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpDir))
    }

    func testStartMacNativeGamesBuildHealsBrokenOotAppIconBeforeLaunch() throws {
        repo.isRepo = false
        let validTree = try makeFakeMNGTree()
        let specURL = URL(fileURLWithPath: validTree).appendingPathComponent(MacNativeGamesCompat.ootAppIconSpecRelativePath)
        try FileManager.default.createDirectory(at: specURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let brokenJSON = """
        {
          "source_page": "https://www.nintendo.com/us/store/products/the-legend-of-zelda-ocarina-of-time-switch-2/",
          "url": "\(MacNativeGamesCompat.brokenOotIconURL)",
          "sha256": "15d81aed2feace626e7a3b36f411443eb312b16bc2477db11105cf9de153af72"
        }
        """
        try brokenJSON.write(to: specURL, atomically: true, encoding: .utf8)

        let runner = ChunkedRunner()
        runner.captureAnswer = { self.defaultMNGCaptureAnswer($0) }

        var capturedLaunch: ProcessLaunch?
        var specDuringLaunch: [String: Any]?
        runner.onStartInspect = { launch in
            capturedLaunch = launch
            if let data = try? Data(contentsOf: specURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                specDuringLaunch = obj
            }
        }

        let gameDir = temporary.appendingPathComponent("oot_game")
        try FileManager.default.createDirectory(at: gameDir, withIntermediateDirectories: true)
        let nupFile = gameDir.appendingPathComponent("The Legend of Zelda Ocarina of Time [0400486024DEC000].nup")
        try Data([0]).write(to: nupFile)

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.buildUpstream = .macNativeGames
        store.macNativeGamesPath = validTree
        store.target = BuildTarget.mac
        store.updateSlot("base") { $0.paths = [nupFile.path] }

        store.startBuild()
        let dl = Date().addingTimeInterval(3)
        while capturedLaunch == nil && Date() < dl {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertNotNil(capturedLaunch)
        let healed = try XCTUnwrap(specDuringLaunch)
        XCTAssertEqual(healed["url"] as? String, MacNativeGamesCompat.fixedOotIconURL)
        XCTAssertEqual(healed["sha256"] as? String, MacNativeGamesCompat.fixedOotIconSHA256)
    }
}
