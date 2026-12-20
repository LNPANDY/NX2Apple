import Foundation
import XCTest
@testable import NXModel
@testable import NXCore

@MainActor final class FastRefreshStoreTests: XCTestCase {
    private final class FakeRepo: RepoLocation {
        var path = "/repo"
        var isRepo = true
        var isGit = true
    }

    private final class FakeDeps: DependencyInstalling {
        var pythonPath = "/usr/bin/python3"
        var dotnetPath = "/usr/bin/true"
        var checked = true
        var allPresent = true
        var deps: [Dep] = []
        var installed: [String] = []
        var busy: Set<String> = []
        func isInstalling(_ id: String) -> Bool { busy.contains(id) }
        func install(_ dep: Dep) -> Task<Void, Never> { Task {} }
    }

    private final class FakeEngine: EngineSyncing {
        func syncEngine(then: ((Bool) -> Void)?) -> Task<Void, Never> {
            then?(true)
            return Task {}
        }
    }

    private final class FakeDevices: InstallTarget {
        var installDevice = ""
        var signingTeam = ""
        var exportIPA = false
        var exportOneGame = false
        var exportFramework = false
        var exportBundleID = ""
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

    private final class StartRecordingRunner: ProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [ProcessLaunch] = []
        var launches: [ProcessLaunch] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
        var onStart: (@Sendable (ProcessLaunch, @escaping (Int32) -> Void) -> Void)?

        func capture(_ launch: ProcessLaunch) -> ProcessResult {
            lock.lock()
            recorded.append(launch)
            lock.unlock()
            return ProcessResult()
        }

        func stream(_ launch: ProcessLaunch, line: @escaping (String) -> Void) -> Bool {
            lock.lock()
            recorded.append(launch)
            lock.unlock()
            return true
        }

        func streamLines(_ launch: ProcessLaunch, started: @escaping (RunningProcess) -> Void, line: @escaping (String) -> Void) -> ProcessResult {
            lock.lock()
            recorded.append(launch)
            lock.unlock()
            started(FakeRunningProcess())
            return ProcessResult(status: 0)
        }

        func start(_ launch: ProcessLaunch, onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> RunningProcess {
            lock.lock()
            recorded.append(launch)
            let handler = onStart
            lock.unlock()
            if let handler {
                handler(launch, onExit)
            }
            return FakeRunningProcess()
        }
    }

    private var defaults: UserDefaults!
    private var temporary: URL!
    private let repo = FakeRepo()
    private let deps = FakeDeps()
    private let engine = FakeEngine()
    private let devices = FakeDevices()
    private let localizer = Localizer(.en)
    private let fm = FileManager.default

    override func setUpWithError() throws {
        defaults = TestDefaults.make("nxmodel-fastrefresh-tests")
        temporary = fm.temporaryDirectory.appendingPathComponent("nxmodel-fastrefresh-" + UUID().uuidString)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: temporary)
    }

    private func makeStore(runner: ProcessRunner = FakeProcessRunner()) -> BuildStore {
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices,
                               defaults: defaults, targetChanged: {})
        store.home = temporary.appendingPathComponent("test-home").path
        try? fm.createDirectory(atPath: store.home + "/Library/Application Support/NX2Apple/shell", withIntermediateDirectories: true)
        return store
    }

    private func setupMockRepo(in dir: String) throws {
        let scriptsDir = dir + "/scripts"
        let dmToolsDir = dir + "/dm/tools"
        try fm.createDirectory(atPath: scriptsDir, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: dmToolsDir, withIntermediateDirectories: true)
        try "ap.add_argument('--from-seed')".write(toFile: scriptsDir + "/build_ipa_from_nsp.py", atomically: true, encoding: .utf8)
        try "ap.add_argument('--extract-msl')".write(toFile: dmToolsDir + "/romfs_image.py", atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: dmToolsDir + "/build_seed.py", atomically: true, encoding: .utf8)
    }

    func testKeyPreflightProblemBypassedDuringFastRefresh() {
        let store = makeStore()
        store.updateSlot("keys") { $0.paths = ["/path/to/nonexistent/prod.keys"] }
        store.updateSlot("base") { $0.paths = ["/path/to/game.nsp"] }
        store.preflightKeyProblem = { _, _ in "Missing keys!" }

        // Normal build: problem reported
        store.fastRefreshActive = false
        XCTAssertEqual(store.keyPreflightProblem(), "Missing keys!")

        // Fast refresh: problem bypassed (nil)
        store.fastRefreshActive = true
        XCTAssertNil(store.keyPreflightProblem())
    }

    func testPreflightSpaceProblemUsesCompactBudgetDuringFastRefresh() {
        let store = makeStore()
        let out = temporary.appendingPathComponent("out").path
        try? fm.createDirectory(atPath: out, withIntermediateDirectories: true)
        store.outDir = out
        let hugeNSP = temporary.appendingPathComponent("huge.nsp").path
        try? "x".write(toFile: hugeNSP, atomically: true, encoding: .utf8)
        store.updateSlot("base") { $0.paths = [hugeNSP] }

        // Set available space to 1 GB
        store.spaceAvailable = { _ in 1_000_000_000 }

        store.fastRefreshActive = true
        // 1 GB is well above 500 MB compact budget -> no space problem
        XCTAssertNil(store.preflightSpaceProblem())

        // If available space is less than 500 MB (e.g. 200 MB), it should report short
        store.spaceAvailable = { _ in 200_000_000 }
        XCTAssertNotNil(store.preflightSpaceProblem())
    }

    func testPackArchivePreservesExistingImageWhenVersionMissing() {
        let runner = FakeProcessRunner()
        runner.answer = { _ in ProcessResult(status: 0, out: "{\"has_trailer\": false}") }
        let store = makeStore(runner: runner)

        let out = temporary.appendingPathComponent("out").path
        let work = temporary.appendingPathComponent("work").path
        let tid = "0100111100001111"
        let folderName = tid
        let dest = out + "/games/" + folderName
        let targetImg = dest + "/" + folderName + ".img"

        try? fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        try? "DMROMFS1-existing".write(toFile: targetImg, atomically: true, encoding: .utf8)
        try? fm.createDirectory(atPath: work + "/extract", withIntermediateDirectories: true)
        // Note: No work/extract/v* exists!

        store.outDir = out
        store.selectedTitleID = tid
        self.repo.path = temporary.path

        let exp = expectation(description: "packArchive callback")
        var returnedDest = ""

        store.packArchive(workDir: work, titleID: tid) { destPath in
            returnedDest = destPath
            exp.fulfill()
        }

        waitForExpectations(timeout: 5)
        XCTAssertEqual(returnedDest, dest)
        XCTAssertTrue(fm.fileExists(atPath: targetImg))
        let contents = try? String(contentsOfFile: targetImg, encoding: .utf8)
        XCTAssertEqual(contents, "DMROMFS1-existing")
    }

    func testPackArchiveGracefullyHandlesMissingLocalImageWhenVersionMissing() {
        let store = makeStore()
        let out = temporary.appendingPathComponent("out").path
        let work = temporary.appendingPathComponent("work").path
        let tid = "0100222200002222"

        try? fm.createDirectory(atPath: work + "/extract", withIntermediateDirectories: true)
        // No targetImg on disk and no work/extract/v*

        store.outDir = out
        store.selectedTitleID = tid
        self.repo.path = temporary.path

        let exp = expectation(description: "packArchive callback without local img")
        var returnedDest = "initial"

        store.packArchive(workDir: work, titleID: tid) { destPath in
            returnedDest = destPath
            exp.fulfill()
        }

        waitForExpectations(timeout: 5)
        XCTAssertEqual(returnedDest, "")
        XCTAssertFalse(store.stages.contains(where: { $0.state == .failed }))
        XCTAssertTrue(store.stages.contains(where: { $0.id == 1000 && $0.state == .done }))
    }

    func testResolvedOutDirIsolationWhenEmptyOutDir() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        // Case 1: outDir is empty, basePath is empty -> fallback to refresh-builds under store.home
        store.outDir = ""
        store.leaveGameFolder()
        store.updateSlot("base") { $0.paths = [] }
        let tid = "0100333300003333"

        store.startFastRefresh(titleID: tid, target: 0)

        // Verify effectiveOutputFolder did not resolve to "/"
        XCTAssertNotEqual(store.effectiveOutputFolder, "")
        XCTAssertNotEqual(store.effectiveOutputFolder, "/")
        let expectedFallback = (BuildSeedCache.defaultRoot(home: store.home) as NSString).deletingLastPathComponent + "/refresh-builds"
        XCTAssertEqual(store.effectiveOutputFolder, expectedFallback)
        XCTAssertTrue(runner.launches.contains { launch in
            launch.arguments.contains(expectedFallback + "/" + tid + "_build")
        })
    }

    func testFastRefreshUsesSelectedBuildWorkspaceWithoutChangingOutputFolder() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-workspace").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        let workspace = temporary.appendingPathComponent("external-workspace").path
        defaults.set(workspace, forKey: BuildCacheRoots.workKey)
        store.outDir = temporary.appendingPathComponent("internal-output").path
        store.spaceAvailable = { _ in 2_000_000_000 }

        let tid = "0100444400004444"
        store.startFastRefresh(titleID: tid, target: 0)

        let expectedWorkDir = workspace + "/" + tid + "_build"
        XCTAssertTrue(runner.launches.contains { $0.arguments.contains(expectedWorkDir) })
        XCTAssertEqual(store.effectiveOutputFolder, store.outDir)
        XCTAssertTrue(fm.fileExists(atPath: workspace))
    }

    func testResolvedOutDirDoesNotPolluteOtherGameBasePath() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        // Store has residual basePath from game 0100999900009999
        let otherDir = temporary.appendingPathComponent("other-game-folder").path
        try fm.createDirectory(atPath: otherDir, withIntermediateDirectories: true)
        let otherNSP = otherDir + "/0100999900009999.nsp"
        try "x".write(toFile: otherNSP, atomically: true, encoding: .utf8)
        store.updateSlot("base") { $0.paths = [otherNSP] }
        store.outDir = ""

        let currentTID = "0100111100001111"
        store.startFastRefresh(titleID: currentTID, target: 0)

        // It must NOT borrow otherDir!
        XCTAssertNotEqual(store.effectiveOutputFolder, otherDir)
        let expectedFallback = (BuildSeedCache.defaultRoot(home: store.home) as NSString).deletingLastPathComponent + "/refresh-builds"
        XCTAssertEqual(store.effectiveOutputFolder, expectedFallback)
    }

    /// Seeds the player moved (Settings, Tools): the script reads them there, a refresh without an output folder builds in the
    /// moved refresh-builds beside them, and the engine gets DM_SEED_CACHE_DIR for its own lookups.
    func testAMovedSeedRootIsWhereTheRefreshReadsAndBuilds() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        store.launcherEnvironment = [:]
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir
        let seeds = temporary.appendingPathComponent("Drive/NX2Apple-build-seeds/build-seeds").path
        defaults.set(seeds, forKey: BuildCacheRoots.seedKey)
        store.outDir = ""
        store.leaveGameFolder()
        store.updateSlot("base") { $0.paths = [] }
        let tid = "0100555500005555"

        store.startFastRefresh(titleID: tid, target: 0)

        let moved = temporary.appendingPathComponent("Drive/NX2Apple-build-seeds/refresh-builds").path
        XCTAssertEqual(store.effectiveOutputFolder, moved)
        let launch = try XCTUnwrap(runner.launches.first { $0.arguments.contains("--from-seed") })
        XCTAssertEqual(launch.arguments[launch.arguments.firstIndex(of: "--seed-cache-dir")! + 1], seeds)
        XCTAssertTrue(launch.arguments.contains(moved + "/" + tid + "_build"))
        XCTAssertEqual(launch.environment?["DM_SEED_CACHE_DIR"], seeds)
    }

    func testARefreshStopsWhenTheDriveWithTheSeedsIsNotConnected() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        store.launcherEnvironment = [:]
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir
        let drive = "/Volumes/NX2Apple-test-missing-" + UUID().uuidString
        defaults.set(drive + "/NX2Apple-build-seeds/build-seeds", forKey: BuildCacheRoots.seedKey)
        store.outDir = temporary.appendingPathComponent("out").path

        store.startFastRefresh(titleID: "0100555500005555", target: 0)

        XCTAssertTrue(runner.launches.isEmpty, "the script does not start")
        XCTAssertEqual(store.doneNote, String(format: localizer.t("seedCache.driveMissing"), store.shortPath(drive + "/NX2Apple-build-seeds/build-seeds")))
        XCTAssertFalse(store.running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: drive))
    }

    func testHomeDirectoryIsolation() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let customHome = temporary.appendingPathComponent("isolated-home").path
        try fm.createDirectory(atPath: customHome, withIntermediateDirectories: true)
        store.home = customHome

        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        let tid = "0100444400004444"
        store.startFastRefresh(titleID: tid, target: 0)

        let expectedSeedRoot = BuildSeedCache.defaultRoot(home: customHome)
        XCTAssertTrue(runner.launches.contains { launch in
            launch.arguments.contains("--seed-cache-dir") && launch.arguments.contains(expectedSeedRoot)
        })
    }

    func testExportsOneGameArgumentsAndCompletion() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        self.devices.exportIPA = true
        self.devices.exportOneGame = true
        let tid = "0100555500005555"

        store.startFastRefresh(titleID: tid, target: 1) // iOS target

        XCTAssertTrue(runner.launches.contains { launch in
            launch.arguments.contains("-o") && launch.arguments.contains(store.oneGameIPAPath) && launch.environment?["DM_FULL_ROMFS"] == "1"
        })
        XCTAssertFalse(store.oneGameIPAPath.isEmpty)
    }

    func testVerifyShellDeviceCalledWhenNeeded() throws {
        let store = makeStore()
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        self.devices.installDevice = "device-123"
        self.devices.exportIPA = false
        store.shellDeviceChecked = false

        var resumeCalled = false
        store.verifyShellDevice(then: {
            resumeCalled = true
        })

        // verifyShellDevice sets running = true and launches async check
        XCTAssertTrue(store.running)
        store.stopping = true
        _ = resumeCalled
    }

    func testIOSFastRefreshExitZeroPackArchiveUsesIsolatedGamesRootAndClearsState() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        // Residual form state from another game
        let otherDir = temporary.appendingPathComponent("other-game-folder").path
        try fm.createDirectory(atPath: otherDir, withIntermediateDirectories: true)
        store.updateSlot("base") { $0.paths = [otherDir + "/other.nsp"] }
        store.outDir = ""

        let tid = "0100777700007777"
        let gameName = "TestGame"
        store.shellDeviceChecked = true
        self.devices.exportIPA = true
        self.devices.exportOneGame = false

        let expectedFallback = (BuildSeedCache.defaultRoot(home: store.home) as NSString).deletingLastPathComponent + "/refresh-builds"
        let expectedGamesRoot = expectedFallback + "/games"
        let expectedDest = expectedGamesRoot + "/" + gameName
        try fm.createDirectory(atPath: expectedDest, withIntermediateDirectories: true)
        try "DMROMFS1-fake".write(toFile: expectedDest + "/" + gameName + ".img", atomically: true, encoding: .utf8)

        let workDir = expectedFallback + "/" + tid + "_build"
        let fwDir = workDir + "/nxnative.framework"
        try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)

        runner.onStart = { launch, onExit in
            DispatchQueue.global().async {
                onExit(0)
            }
        }

        store.startFastRefresh(titleID: tid, target: 1, gameName: gameName)

        let waitGate = expectation(description: "wait packArchive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            waitGate.fulfill()
        }
        wait(for: [waitGate], timeout: 2.0)

        // Verify gamesRoot did NOT fall back to otherDir or "/games"
        XCTAssertFalse(store.archivePath.hasPrefix(otherDir))
        XCTAssertFalse(store.archivePath.hasPrefix("/games"))
        XCTAssertEqual(store.archivePath, expectedDest)

        // Verify fast refresh state is cleanly reset
        XCTAssertFalse(store.fastRefreshActive)
        XCTAssertNil(store.fastRefreshBaseDir)
        XCTAssertNil(store.fastRefreshGameName)
    }

    func testVerifyShellDeviceStoppingClearsFastRefreshState() throws {
        let store = makeStore()
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        self.devices.installDevice = "device-123"
        self.devices.exportIPA = false
        store.shellDeviceChecked = false

        store.fastRefreshActive = true
        store.fastRefreshBaseDir = "/tmp/test"
        store.fastRefreshGameName = "TestGame"
        store.stopping = true

        let exp = expectation(description: "verify completed stopping")
        store.verifyShellDevice {
            XCTFail("resume should not be called when stopping")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)

        XCTAssertFalse(store.fastRefreshActive)
        XCTAssertNil(store.fastRefreshBaseDir)
        XCTAssertNil(store.fastRefreshGameName)
    }

    func testVerifyShellDeviceUnpairedClearsFastRefreshState() throws {
        let store = makeStore()
        let repoDir = temporary.appendingPathComponent("repo").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        self.devices.installDevice = "unpaired-device"
        self.devices.exportIPA = false
        store.shellDeviceChecked = false

        store.fastRefreshActive = true
        store.fastRefreshBaseDir = "/tmp/test"
        store.fastRefreshGameName = "TestGame"
        store.stopping = false

        let exp = expectation(description: "verify completed unpaired")
        store.verifyShellDevice {
            XCTFail("resume should not be called when unpaired")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)

        XCTAssertFalse(store.fastRefreshActive)
        XCTAssertNil(store.fastRefreshBaseDir)
        XCTAssertNil(store.fastRefreshGameName)
    }

    func testPackArchiveWithoutExtractMigratesLegacyTitleIDFolderToNamedGameFolderAndAvoidsEmptyDirWhenNoLegacyExists() throws {
        let store = makeStore()
        let out = temporary.appendingPathComponent("out-migrate").path
        let gamesRoot = out + "/games"
        self.repo.path = temporary.path
        store.outDir = out

        // Scenario A: legacy <TID>/romfs.img exists while named dest folder does not exist yet and workDir has no extract/v*.
        let tidA = "0100888800008888"
        let gameNameA = "Legacy Named Game"
        let legacyDirA = gamesRoot + "/" + tidA
        let legacyAOC = legacyDirA + "/aoc/0100888800008889"
        try fm.createDirectory(atPath: legacyAOC, withIntermediateDirectories: true)
        try "DMROMFS1-legacy".write(toFile: legacyDirA + "/romfs.img", atomically: true, encoding: .utf8)
        try "DMROMFSID1 size=12 index=cafe1234\n".write(toFile: legacyDirA + "/romfs.img.id", atomically: true, encoding: .utf8)
        try "stamp-v0".write(toFile: legacyDirA + "/.packstamp", atomically: true, encoding: .utf8)
        try "dlc-data".write(toFile: legacyAOC + "/addon.txt", atomically: true, encoding: .utf8)

        let workA = temporary.appendingPathComponent("workA").path
        try fm.createDirectory(atPath: workA + "/extract", withIntermediateDirectories: true)
        store.fastRefreshGameName = gameNameA
        store.selectedTitleID = tidA

        let destA = gamesRoot + "/" + gameNameA
        XCTAssertFalse(fm.fileExists(atPath: destA))

        let expA = expectation(description: "packArchive migrates legacy archive without extract")
        var returnedDestA = ""
        store.packArchive(workDir: workA, titleID: tidA) { path in
            returnedDestA = path
            expA.fulfill()
        }
        wait(for: [expA], timeout: 5.0)

        XCTAssertEqual(returnedDestA, destA)
        XCTAssertEqual(store.archivePath, destA)
        XCTAssertTrue(fm.fileExists(atPath: destA + "/" + gameNameA + ".img"))
        XCTAssertTrue(fm.fileExists(atPath: destA + "/" + gameNameA + ".img.id"))
        XCTAssertTrue(fm.fileExists(atPath: destA + "/.packstamp"))
        XCTAssertTrue(fm.fileExists(atPath: destA + "/aoc/0100888800008889/addon.txt"))
        XCTAssertTrue(fm.fileExists(atPath: destA + "/.titleid"))
        XCTAssertFalse(fm.fileExists(atPath: legacyDirA))

        // Scenario B: neither extract/v* nor legacy/local archive exists -> must not leave an empty dest folder behind.
        let tidB = "0100999900009999"
        let gameNameB = "External Only Game"
        let workB = temporary.appendingPathComponent("workB").path
        try fm.createDirectory(atPath: workB + "/extract", withIntermediateDirectories: true)
        store.fastRefreshGameName = gameNameB
        store.selectedTitleID = tidB

        let destB = gamesRoot + "/" + gameNameB
        let expB = expectation(description: "packArchive leaves no empty folder when no legacy exists")
        var returnedDestB = "initial"
        store.packArchive(workDir: workB, titleID: tidB) { path in
            returnedDestB = path
            expB.fulfill()
        }
        wait(for: [expB], timeout: 5.0)

        XCTAssertEqual(returnedDestB, "")
        XCTAssertEqual(store.archivePath, "")
        XCTAssertFalse(fm.fileExists(atPath: destB))
    }

    func testExternalImgFastRefreshUpdatesStageDetailAndAppendsReplaceReminder() throws {
        let runner = FakeProcessRunner()
        runner.answer = { launch in
            if launch.arguments.contains("--inspect-msl") {
                return ProcessResult(status: 0, out: "{\"has_trailer\": false}")
            }
            return ProcessResult(status: 0, out: "appended DMMSLTR1")
        }
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-ext").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        let out = temporary.appendingPathComponent("out-ext").path
        let work = temporary.appendingPathComponent("work-ext").path
        let tid = "0100555500005555"
        try fm.createDirectory(atPath: out, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: work + "/extract", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: work + "/shader/ios/b-a5e7fb6e4fa4", withIntermediateDirectories: true)
        try Data("msl-payload".utf8).write(to: URL(fileURLWithPath: work + "/shader/ios/b-a5e7fb6e4fa4/shaders.metallib"))

        let extImg = temporary.appendingPathComponent("PulledMario.img").path
        try Data("DMROMFS1-ext".utf8).write(to: URL(fileURLWithPath: extImg))

        store.outDir = out
        store.selectedTitleID = tid
        store.fastRefreshExternalImgPath = extImg

        let exp = expectation(description: "packArchive external img in-place update")
        var returnedDest = "unset"
        store.packArchive(workDir: work, titleID: tid, isFastRefresh: true) { path in
            returnedDest = path
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5.0)

        XCTAssertEqual(returnedDest, "")
        let stage = try XCTUnwrap(store.stages.first(where: { $0.id == 1000 }))
        XCTAssertEqual(stage.state, .done)
        XCTAssertNotEqual(stage.detail, store.t("prog.noRomfs"))
        XCTAssertEqual(stage.detail, String(format: store.t("prog.externalImgUpdated"), "PulledMario.img"))
        XCTAssertTrue(store.needsReplaceOldImgReminder)
        XCTAssertEqual(store.updatedImgPath, extImg)

        store.finishInstall(nil, note: "Installed on iPhone")
        XCTAssertTrue(store.done)
        let expectedReminder = String(format: store.t("imgGuide.replaceOldImgBody"), "PulledMario.img")
        XCTAssertTrue(store.doneNote.contains(expectedReminder), store.doneNote)
    }

    func testLocalTargetImgFastRefreshSetsReplaceReminderAndFrameworkExportShowsRealSize() throws {
        let runner = FakeProcessRunner()
        runner.answer = { launch in
            if launch.arguments.contains("--inspect-msl") {
                return ProcessResult(status: 0, out: "{\"has_trailer\": false}")
            }
            return ProcessResult(status: 0, out: "appended DMMSLTR1")
        }
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-local").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        let out = temporary.appendingPathComponent("out-local").path
        let work = temporary.appendingPathComponent("work-local").path
        let tid = "0100666600006666"
        let dest = out + "/games/Mario"
        let targetImg = dest + "/Mario.img"
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        try Data("DMROMFS1-local".utf8).write(to: URL(fileURLWithPath: targetImg))
        try fm.createDirectory(atPath: work + "/extract", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: work + "/shader/ios/b-a5e7fb6e4fa4", withIntermediateDirectories: true)
        try Data("msl-payload".utf8).write(to: URL(fileURLWithPath: work + "/shader/ios/b-a5e7fb6e4fa4/shaders.metallib"))

        store.outDir = out
        store.selectedTitleID = tid
        store.fastRefreshGameName = "Mario"

        let exp = expectation(description: "packArchive local targetImg fast refresh")
        store.packArchive(workDir: work, titleID: tid, isFastRefresh: true) { _ in
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5.0)

        XCTAssertTrue(store.needsReplaceOldImgReminder)
        XCTAssertEqual(store.updatedImgPath, targetImg)

        let fwDir = out + "/DmGame\(tid).framework"
        try fm.createDirectory(atPath: fwDir, withIntermediateDirectories: true)
        try Data(repeating: 0x42, count: 3_145_728).write(to: URL(fileURLWithPath: fwDir + "/DmGame\(tid)"))
        store.exportedIPAPath = fwDir

        XCTAssertTrue(store.exportedIPAText.contains("3 MB"), store.exportedIPAText)
        XCTAssertFalse(store.exportedIPAText.contains("1 KB"), store.exportedIPAText)
    }

    func testArchiveReusableAndRomfsImageSetReplaceReminderWhenIOSAndShaderSource() throws {
        let runner = FakeProcessRunner()
        runner.answer = { launch in
            if launch.arguments.contains("--inspect-msl") {
                return ProcessResult(status: 0, out: "{\"has_trailer\": false}")
            }
            return ProcessResult(status: 0, out: "appended DMMSLTR1")
        }
        let repoDir = temporary.appendingPathComponent("repo-archive-paths").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        let tid = "0100777700007777"
        let version = "v0"

        // 1. archiveReusable path (extract/<v>/RomFS + matching .packstamp + existing targetImg)
        let outReuse = temporary.appendingPathComponent("out-reuse").path
        let workReuse = temporary.appendingPathComponent("work-reuse").path
        let romfsReuse = workReuse + "/extract/" + version + "/RomFS"
        let destReuse = outReuse + "/games/Mario"
        let targetImgReuse = destReuse + "/Mario.img"
        try fm.createDirectory(atPath: romfsReuse, withIntermediateDirectories: true)
        try Data("asset".utf8).write(to: URL(fileURLWithPath: romfsReuse + "/data.bin"))
        try fm.createDirectory(atPath: destReuse, withIntermediateDirectories: true)
        try Data("DMROMFS1-reuse".utf8).write(to: URL(fileURLWithPath: targetImgReuse))
        try fm.createDirectory(atPath: workReuse + "/shader/ios/b-a5e7fb6e4fa4", withIntermediateDirectories: true)
        try Data("msl-payload".utf8).write(to: URL(fileURLWithPath: workReuse + "/shader/ios/b-a5e7fb6e4fa4/shaders.metallib"))
        RomFSArchive.writeStamp(source: romfsReuse, version: version, to: destReuse + "/.packstamp")

        let storeReuse = makeStore(runner: runner)
        storeReuse.outDir = outReuse
        storeReuse.selectedTitleID = tid
        storeReuse.runningTarget = BuildTarget.ios
        storeReuse.fastRefreshGameName = "Mario"

        let expReuse = expectation(description: "packArchive archiveReusable sets replace reminder")
        storeReuse.packArchive(workDir: workReuse, titleID: tid, isFastRefresh: false) { _ in
            expReuse.fulfill()
        }
        wait(for: [expReuse], timeout: 5.0)
        XCTAssertTrue(storeReuse.needsReplaceOldImgReminder)
        XCTAssertEqual(storeReuse.updatedImgPath, targetImgReuse)

        // 2. romfsImage path (extract/<v>/RomFS.img without .packstamp)
        let outImg = temporary.appendingPathComponent("out-romfsimg").path
        let workImg = temporary.appendingPathComponent("work-romfsimg").path
        let extractVImg = workImg + "/extract/" + version
        let destImg = outImg + "/games/Mario"
        let targetImg = destImg + "/Mario.img"
        try fm.createDirectory(atPath: extractVImg, withIntermediateDirectories: true)
        try Data("DMROMFS1-img-bytes".utf8).write(to: URL(fileURLWithPath: extractVImg + "/RomFS.img"))
        try fm.createDirectory(atPath: workImg + "/shader/ios/b-a5e7fb6e4fa4", withIntermediateDirectories: true)
        try Data("msl-payload".utf8).write(to: URL(fileURLWithPath: workImg + "/shader/ios/b-a5e7fb6e4fa4/shaders.metallib"))

        let storeImg = makeStore(runner: runner)
        storeImg.outDir = outImg
        storeImg.selectedTitleID = tid
        storeImg.runningTarget = BuildTarget.ios
        storeImg.fastRefreshGameName = "Mario"

        let expImg = expectation(description: "packArchive romfsImage sets replace reminder")
        storeImg.packArchive(workDir: workImg, titleID: tid, isFastRefresh: false) { _ in
            expImg.fulfill()
        }
        wait(for: [expImg], timeout: 5.0)
        XCTAssertTrue(storeImg.needsReplaceOldImgReminder)
        XCTAssertEqual(storeImg.updatedImgPath, targetImg)
    }

    func testIOSFastRefreshPassesCheatDirWhenScriptSupportsItAndCheatsExist() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-cheats").path
        try setupMockRepo(in: repoDir)
        let buildScript = repoDir + "/scripts/build_ipa_from_nsp.py"
        let originalScript = try String(contentsOfFile: buildScript, encoding: .utf8)
        try (originalScript + "\nap.add_argument('--cheat-dir')\n").write(toFile: buildScript, atomically: true, encoding: .utf8)
        self.repo.path = repoDir
        self.devices.exportIPA = true
        self.devices.exportOneGame = false

        let tid = "0100888800008888"
        let cheatsDir = temporary.appendingPathComponent("game-cheats")
        try fm.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        try Data("[Speed]\n04000000 00000800 1E202800\n".utf8).write(to: cheatsDir.appendingPathComponent("CD57B23FA4BBAD65.txt"))

        store.startFastRefresh(titleID: tid, targetName: BuildTarget.ios, cheatsDir: cheatsDir.path)

        let launch = try XCTUnwrap(runner.launches.first { $0.arguments.contains("--from-seed") })
        let idx = try XCTUnwrap(launch.arguments.firstIndex(of: "--cheat-dir"))
        XCTAssertEqual(launch.arguments[idx + 1], cheatsDir.path)

        // Mac builds never pass --cheat-dir (Mac uses live writable code aliases).
        let macRunner = StartRecordingRunner()
        let macStore = makeStore(runner: macRunner)
        macStore.startFastRefresh(titleID: tid, targetName: BuildTarget.mac, cheatsDir: cheatsDir.path)
        let macLaunch = try XCTUnwrap(macRunner.launches.first { $0.arguments.contains("--from-seed") })
        XCTAssertFalse(macLaunch.arguments.contains("--cheat-dir"))
    }

    func testIOSFastRefreshOmitsCheatDirWhenLegacyScriptLacksFlag() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let legacyRepoDir = temporary.appendingPathComponent("repo-legacy-no-cheat-dir").path
        try setupMockRepo(in: legacyRepoDir) // build_ipa_from_nsp.py only has --from-seed, no --cheat-dir
        self.repo.path = legacyRepoDir
        self.devices.exportIPA = true
        self.devices.exportOneGame = false

        let tid = "0100888800008889"
        let cheatsDir = temporary.appendingPathComponent("legacy-game-cheats")
        try fm.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        try Data("[Speed]\n04000000 00000800 1E202800\n".utf8).write(to: cheatsDir.appendingPathComponent("CD57B23FA4BBAD65.txt"))

        store.startFastRefresh(titleID: tid, targetName: BuildTarget.ios, cheatsDir: cheatsDir.path)

        let launch = try XCTUnwrap(runner.launches.first { $0.arguments.contains("--from-seed") })
        XCTAssertFalse(launch.arguments.contains("--cheat-dir"))
    }

    func testMacAppExternalImgClonesToCanonicalArchiveWithoutMutatingBundle() throws {
        let runner = FakeProcessRunner()
        runner.answer = { launch in
            if launch.arguments.contains("--inspect-msl") {
                return ProcessResult(status: 0, out: "{\"has_trailer\": false}")
            }
            return ProcessResult(status: 0, out: "appended DMMSLTR1")
        }
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-mac-clone").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir

        let out = temporary.appendingPathComponent("out-mac-clone").path
        let work = temporary.appendingPathComponent("work-mac-clone").path
        let tid = "0100777700007777"
        try fm.createDirectory(atPath: out, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: work + "/shader/ios/b-a5e7fb6e4fa4", withIntermediateDirectories: true)
        try Data("msl-payload".utf8).write(to: URL(fileURLWithPath: work + "/shader/ios/b-a5e7fb6e4fa4/shaders.metallib"))

        let macResources = temporary.appendingPathComponent("SignedGame.app/Contents/Resources")
        try fm.createDirectory(at: macResources, withIntermediateDirectories: true)
        let macImg = macResources.appendingPathComponent("romfs.img").path
        let originalBytes = Data("DMROMFS1-mac-bundle".utf8)
        try originalBytes.write(to: URL(fileURLWithPath: macImg))
        try "{\"title\": \"\(tid)\"}\n".write(toFile: macImg + ".id", atomically: true, encoding: .utf8)

        store.outDir = out
        store.selectedTitleID = tid
        store.fastRefreshGameName = "SignedGame"
        store.fastRefreshExternalImgPath = macImg
        store.activeQueuedRebuildsShaders = true

        let exp = expectation(description: "clone Mac bundle romfs.img safely")
        var returnedDest = ""
        store.packArchive(workDir: work, titleID: tid, isFastRefresh: true) { path in
            returnedDest = path
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5.0)

        XCTAssertFalse(returnedDest.isEmpty)
        XCTAssertFalse(returnedDest.contains(".app/"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: macImg)), originalBytes, "Mac .app romfs.img must stay intact")
        let clonedImg = RomFSArchive.primaryImagePath(in: returnedDest)
        let unwrappedCloned = try XCTUnwrap(clonedImg)
        XCTAssertTrue(fm.fileExists(atPath: unwrappedCloned + ".id"))
        XCTAssertTrue(runner.launches.contains { $0.arguments.contains(unwrappedCloned) }, "iOS trailer injection must target the cloned copy, never the Mac .app")
    }

    func testMacFastRefreshIncludesWorkDirExtractRomfsInRomfsFrom() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-mac-extract").path
        try setupMockRepo(in: repoDir)
        let buildScript = repoDir + "/scripts/build_ipa_from_nsp.py"
        let originalScript = try String(contentsOfFile: buildScript, encoding: .utf8)
        try (originalScript + "\nap.add_argument('--romfs-from', action='append')\n").write(toFile: buildScript, atomically: true, encoding: .utf8)
        self.repo.path = repoDir

        let tid = "0100777700008888"
        let seedDir = BuildSeedCache.seedDirectory(for: tid, seedRoot: store.seedCacheRoot)
        try fm.createDirectory(atPath: seedDir + "/ExeFS", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/pkg", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/ios", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/tables", withIntermediateDirectories: true)
        try Data("main".utf8).write(to: URL(fileURLWithPath: seedDir + "/ExeFS/main"))
        try Data().write(to: URL(fileURLWithPath: seedDir + "/shader/tables/c1_full.tsv"))
        try Data().write(to: URL(fileURLWithPath: seedDir + "/shader/tables/cb_extent.tsv"))
        try "{\"schema_version\": 2, \"title_id\": \"\(tid)\", \"build_flags\": {}, \"key_files\": []}".write(
            toFile: seedDir + "/seed.json", atomically: true, encoding: .utf8
        )
        let outDir = temporary.appendingPathComponent("out-mac-extract").path
        let workDir = outDir + "/" + tid + "_build"
        let extractDir = workDir + "/extract/v0"
        try fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
        let extractImg = extractDir + "/RomFS.img"
        try Data("DMROMFS1-extract".utf8).write(to: URL(fileURLWithPath: extractImg))
        try "{\"title\": \"\(tid)\"}\n".write(toFile: extractImg + ".id", atomically: true, encoding: .utf8)

        store.startFastRefresh(titleID: tid, targetName: BuildTarget.mac, outDir: outDir)

        let launch = try XCTUnwrap(runner.launches.first { $0.arguments.contains("--from-seed") })
        let romfsIdx = try XCTUnwrap(launch.arguments.firstIndex(of: "--romfs-from"))
        XCTAssertEqual(launch.arguments[romfsIdx + 1], extractImg)
    }

    func testFastRefreshPassesLocalAocDirExtractsFromIpaAndBlocksWhenHasAocMissing() throws {
        let tid = "0100181800001818"
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-aoc").path
        try setupMockRepo(in: repoDir)
        let buildScript = repoDir + "/scripts/build_ipa_from_nsp.py"
        let origScript = try String(contentsOfFile: buildScript, encoding: .utf8)
        try (origScript + "\nap.add_argument('--aoc-dir')\n").write(toFile: buildScript, atomically: true, encoding: .utf8)
        self.repo.path = repoDir

        let seedDir = BuildSeedCache.seedDirectory(for: tid, seedRoot: store.seedCacheRoot)
        try fm.createDirectory(atPath: seedDir + "/ExeFS", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/pkg", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/ios", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: seedDir + "/shader/tables", withIntermediateDirectories: true)
        try Data("main".utf8).write(to: URL(fileURLWithPath: seedDir + "/ExeFS/main"))
        let record = BuildSeedRecord(titleID: tid, baseTitleID: tid, appName: "DLC Game", gfxAPI: "nvn", hasAOC: true)
        try JSONEncoder().encode(record).write(to: URL(fileURLWithPath: seedDir + "/seed.json"))

        // 1. When seed.hasAOC == true and no local aoc or IPA exists -> blocked cleanly without launching python
        let emptyOutDir = temporary.appendingPathComponent("out-aoc-missing").path
        try fm.createDirectory(atPath: emptyOutDir, withIntermediateDirectories: true)
        store.startFastRefresh(titleID: tid, targetName: BuildTarget.mac, outDir: emptyOutDir, gameName: "DLC Game")
        XCTAssertTrue(runner.launches.isEmpty)
        XCTAssertEqual(store.doneNote, localizer.t("msg.fastRefreshMissingAoc"))
        XCTAssertFalse(store.running)

        // 2. When <outDir>/games/<Game>/aoc/1.img exists -> --aoc-dir is passed
        let aocOutDir = temporary.appendingPathComponent("out-aoc-local").path
        let localAocDir = aocOutDir + "/games/DLC Game/aoc"
        try fm.createDirectory(atPath: localAocDir, withIntermediateDirectories: true)
        try Data("DMROMFS1-dlc-1".utf8).write(to: URL(fileURLWithPath: localAocDir + "/1.img"))
        store.startFastRefresh(titleID: tid, targetName: BuildTarget.mac, outDir: aocOutDir, gameName: "DLC Game")
        let localLaunch = try XCTUnwrap(runner.launches.last { $0.arguments.contains("--from-seed") })
        let aocFlagIdx = try XCTUnwrap(localLaunch.arguments.firstIndex(of: "--aoc-dir"))
        XCTAssertEqual(localLaunch.arguments[aocFlagIdx + 1], localAocDir)

        // 3. When only old .ipa contains Payload/DmIOS.app/aoc/2.img -> extracts to temp staging and passes --aoc-dir
        store.running = false
        let ipaOutDir = temporary.appendingPathComponent("out-aoc-ipa").path
        try fm.createDirectory(atPath: ipaOutDir, withIntermediateDirectories: true)
        let ipaPath = OneGameIPA.path(folder: ipaOutDir, titleID: tid, upstream: .nxnative)
        try ZipCodec.writeZip(
            items: [
                ZipCodec.WriteItem(archivePath: "Payload/DmIOS.app/aoc/2.img", data: Data("DMROMFS1-dlc-2".utf8)),
                ZipCodec.WriteItem(archivePath: "Payload/DmIOS.app/Info.plist", data: Data("plist".utf8)),
            ],
            to: URL(fileURLWithPath: ipaPath),
            fileManager: fm
        )
        final class ExtractCapture: @unchecked Sendable {
            var launchedArgs: [String] = []
            var stagedExistsAtLaunch = false
        }
        let capture = ExtractCapture()
        let gate = expectation(description: "ipa aoc extract launch")
        runner.onStart = { launch, onExit in
            capture.launchedArgs = launch.arguments
            if let idx = launch.arguments.firstIndex(of: "--aoc-dir"), idx + 1 < launch.arguments.count {
                capture.stagedExistsAtLaunch = FileManager.default.fileExists(atPath: launch.arguments[idx + 1] + "/2.img")
            }
            DispatchQueue.global().async { onExit(1) }
            gate.fulfill()
        }
        self.devices.exportIPA = true
        self.devices.exportOneGame = true
        store.startFastRefresh(titleID: tid, targetName: BuildTarget.ios, outDir: ipaOutDir, gameName: "DLC Game")
        wait(for: [gate], timeout: 5.0)
        let ipaAocIdx = try XCTUnwrap(capture.launchedArgs.firstIndex(of: "--aoc-dir"))
        XCTAssertTrue(capture.launchedArgs[ipaAocIdx + 1].contains("ipa-aoc-"))
        XCTAssertTrue(capture.stagedExistsAtLaunch)
    }

    func testFastRefreshOneGameSeparateRomfsAndBundleArgumentsAndEnv() throws {
        let tid = "0100181900001819"
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-separate").path
        try setupMockRepo(in: repoDir)
        let buildScript = repoDir + "/scripts/build_ipa_from_nsp.py"
        let origScript = try String(contentsOfFile: buildScript, encoding: .utf8)
        try (origScript + "\nap.add_argument('--romfs')\nap.add_argument('--romfs-from', action='append')\n").write(
            toFile: buildScript, atomically: true, encoding: .utf8
        )
        self.repo.path = repoDir

        self.devices.exportIPA = true
        self.devices.exportOneGame = true

        let outDir = temporary.appendingPathComponent("out-separate").path
        let gameDir = outDir + "/games/SepGame"
        try fm.createDirectory(atPath: gameDir, withIntermediateDirectories: true)
        let existingImg = gameDir + "/SepGame.img"
        try Data("DMROMFS1-sep".utf8).write(to: URL(fileURLWithPath: existingImg))
        try "{\"title\": \"\(tid)\"}\n".write(toFile: existingImg + ".id", atomically: true, encoding: .utf8)
        try "\(tid)\n".write(toFile: gameDir + "/.titleid", atomically: true, encoding: .utf8)

        store.startFastRefresh(titleID: tid, targetName: BuildTarget.ios, outDir: outDir, gameName: "SepGame", separateRomfs: true)
        let sepLaunch = try XCTUnwrap(runner.launches.last { $0.arguments.contains("--from-seed") })
        let sepIdx = try XCTUnwrap(sepLaunch.arguments.firstIndex(of: "--romfs"))
        XCTAssertEqual(sepLaunch.arguments[sepIdx + 1], "separate")
        XCTAssertEqual(sepLaunch.environment?["DM_COPY_ROMFS"], "NO")
        XCTAssertNil(sepLaunch.environment?["DM_FULL_ROMFS"])
        XCTAssertTrue(store.activeSeparateRomfsBuild)

        store.running = false
        store.startFastRefresh(titleID: tid, targetName: BuildTarget.ios, outDir: outDir, gameName: "SepGame", separateRomfs: false)
        let bundleLaunch = try XCTUnwrap(runner.launches.last { $0.arguments.contains("--from-seed") })
        let bunIdx = try XCTUnwrap(bundleLaunch.arguments.firstIndex(of: "--romfs"))
        XCTAssertEqual(bundleLaunch.arguments[bunIdx + 1], "bundle")
        XCTAssertEqual(bundleLaunch.environment?["DM_FULL_ROMFS"], "1")
        XCTAssertTrue(bundleLaunch.arguments.contains("--romfs-from"))
        XCTAssertTrue(bundleLaunch.arguments.contains(existingImg))
        XCTAssertFalse(store.activeSeparateRomfsBuild)
    }

    func testFastRefreshOneGamePassesEnvFileWithBCOnCPUAndMenuText() throws {
        let tid = "0100181900001820"
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-onegame-env").path
        try setupMockRepo(in: repoDir)
        let buildScript = repoDir + "/scripts/build_ipa_from_nsp.py"
        let origScript = try String(contentsOfFile: buildScript, encoding: .utf8)
        try (origScript + "\nap.add_argument('--romfs')\n").write(toFile: buildScript, atomically: true, encoding: .utf8)
        self.repo.path = repoDir

        self.devices.exportIPA = true
        self.devices.exportOneGame = true
        store.bcOnCPU = true

        let outDir = temporary.appendingPathComponent("out-onegame-env").path
        try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        for separate in [false, true] {
            store.running = false
            store.startFastRefresh(
                titleID: tid,
                targetName: BuildTarget.ios,
                outDir: outDir,
                gameName: "EnvGame",
                separateRomfs: separate
            )
            let launch = try XCTUnwrap(runner.launches.last { $0.arguments.contains("--from-seed") })
            let envIdx = try XCTUnwrap(launch.arguments.firstIndex(of: "--env-file"), "oneGame fast refresh (separate=\(separate)) must pass --env-file")
            let envPath = launch.arguments[envIdx + 1]
            let envContent = try String(contentsOfFile: envPath, encoding: .utf8)
            XCTAssertTrue(envContent.hasPrefix("DM_PROF_TEX_BC_CPU=1\n"), envContent)
            XCTAssertTrue(envContent.contains("DM_GAME_MENU_TEXT="), envContent)
            XCTAssertTrue(envContent.contains("DM_TOUCH_MENU_TEXT="), envContent)
            XCTAssertTrue(envContent.contains("DM_SCREENSHOT_TEXT="), envContent)
            try? fm.removeItem(atPath: envPath)
        }
    }

    func testSharedShellExportBlocksInvalidExportBundleIDInQueueAndFastRefresh() throws {
        let runner = StartRecordingRunner()
        let store = makeStore(runner: runner)
        let repoDir = temporary.appendingPathComponent("repo-invalid-bid").path
        try setupMockRepo(in: repoDir)
        self.repo.path = repoDir
        self.deps.deps = [Dep(id: "xcode", name: "Xcode", hint: "", present: true, installCmd: [])]

        self.devices.exportIPA = true
        self.devices.exportOneGame = false
        self.devices.exportFramework = false
        self.devices.exportBundleID = "not..valid..bundle"

        // 1. Single-game fast refresh rejects invalid custom bundle ID at entry
        store.startFastRefresh(titleID: "0100181900001821", targetName: BuildTarget.ios)
        XCTAssertFalse(store.running)
        XCTAssertEqual(store.doneNote, store.t("shell.invalidBundleID"))
        XCTAssertTrue(runner.launches.isEmpty)

        // 2. Staged queue with shared-shell iOS export rejects invalid custom bundle ID in canStartBuildOrQueue & startBuildOrQueue
        let qFile = temporary.appendingPathComponent("queue-invalid-bid.json")
        let queue = BuildQueueStore(file: qFile, engineID: { "test" }, busy: { store.running }, start: { entry in store.startQueued(entry) })
        store.queue = queue
        var iosEntry = QueueEntry(
            titleID: "0100181900001821",
            name: "QueuedGame",
            target: BuildTarget.ios,
            inputs: [:],
            gameFolder: nil,
            outputDirectory: "",
            engineID: "test"
        )
        iosEntry.fastRefresh = true
        queue.enqueue([iosEntry])

        XCTAssertTrue(store.queueHasInvalidExportBundleID)
        XCTAssertFalse(store.canStartBuildOrQueue)
        store.doneNote = ""
        store.startBuildOrQueue()
        XCTAssertEqual(store.doneNote, store.t("shell.invalidBundleID"))
        XCTAssertEqual(queue.entries.first?.status, QueueEntry.Status.queued)

        // Valid custom bundle ID restores canStartBuildOrQueue
        self.devices.exportBundleID = "com.example.nx2apple"
        XCTAssertFalse(store.queueHasInvalidExportBundleID)
        XCTAssertTrue(store.canStartBuildOrQueue)
    }
}
