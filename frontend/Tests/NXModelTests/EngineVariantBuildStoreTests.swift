import Foundation
import XCTest
@testable import NXCore
@testable import NXModel

@MainActor final class EngineVariantBuildStoreTests: XCTestCase {
    private final class FakeRepo: RepoLocation {
        var path: String
        var isRepo = false
        var isGit = false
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
        var signingTeam = "TEAM99"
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

    private final class RecordingRunner: ProcessRunner, @unchecked Sendable {
        var launches: [ProcessLaunch] = []
        var onStart: ((ProcessLaunch) -> Void)?
        var nextExitStatus: Int32 = 0
        func capture(_ launch: ProcessLaunch) -> ProcessResult { ProcessResult(status: 0, out: "") }
        func stream(_ launch: ProcessLaunch, line: @escaping (String) -> Void) -> Bool { true }
        func streamLines(_ launch: ProcessLaunch, started: @escaping (RunningProcess) -> Void, line: @escaping (String) -> Void) -> ProcessResult {
            started(FakeRunningProcess())
            return ProcessResult(status: 0, out: "")
        }
        func start(_ launch: ProcessLaunch, onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> RunningProcess {
            launches.append(launch)
            onStart?(launch)
            onExit(nextExitStatus)
            return FakeRunningProcess()
        }
    }

    private var temporary: URL!
    private var defaults: UserDefaults!
    private var repo: FakeRepo!
    private let deps = FakeDeps()
    private let engine = FakeEngine()
    private let devices = FakeDevices()
    private let localizer = Localizer(.en)

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("variant-store-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defaults = TestDefaults.make("nxmodel-variant-tests")
        repo = FakeRepo(path: temporary.appendingPathComponent("missing-repo").path)
        BuiltUpstreamRegistry.customStoreURL = temporary.appendingPathComponent("built-upstreams.json")
    }

    override func tearDownWithError() throws {
        BuiltUpstreamRegistry.customStoreURL = nil
        try? FileManager.default.removeItem(at: temporary)
    }

    private func makeVariantTree(name: String, flags: String) throws -> String {
        let root = temporary.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dm/tools/nx_extract"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try Data("// cs\n".utf8).write(to: root.appendingPathComponent("dm/tools/nx_extract/Program.cs"))
        try Data("# \(flags)\n".utf8).write(to: root.appendingPathComponent("scripts/build_ipa_from_nsp.py"))
        return root.path
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    func testRetiredKidWithSwordFallsBackToNxnativeAcrossPreferencesSelectionDownloadAndQueue() throws {
        let kwsTree = try makeVariantTree(name: "kws-retired", flags: "\"--work-dir\" \"--bundle-id\" \"--env-file\"")
        let runner = RecordingRunner()
        let outDir = temporary.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        defaults.set(EngineUpstreamKind.kidWithSword.rawValue, forKey: BuildStore.buildUpstreamKey)
        defaults.set(kwsTree, forKey: BuildStore.kidWithSwordPathKey)

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.outDir = outDir.path

        // Persisted retired upstream preference coerces back to built-in nxnative on startup.
        XCTAssertEqual(store.buildUpstream, .nxnative)
        XCTAssertFalse(store.availableUpstreams.contains(.kidWithSword))
        XCTAssertFalse(store.canSelectUpstream(.kidWithSword))

        store.selectUpstream(.kidWithSword)
        XCTAssertEqual(store.buildUpstream, .nxnative)

        store.buildUpstream = .kidWithSword
        XCTAssertEqual(store.buildUpstream, .nxnative)

        _ = store.downloadUpstream(.kidWithSword)
        XCTAssertNil(store.upstreamDownloads[.kidWithSword])

        let oot = temporary.appendingPathComponent("Ocarina [0400486024DEC000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: oot)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [oot.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }

        // Even for Ocarina of Time Switch 2, Kid with Sword remains blocked and is never recommended.
        XCTAssertTrue(store.isUpstreamBlockedByCurrentGame(.kidWithSword))
        store.target = BuildTarget.ios
        XCTAssertNotEqual(store.recommendedTunedEngine, .kidWithSword)
        if MacNativeGamesBuilder.featureEnabled {
            XCTAssertEqual(store.recommendedTunedEngine, .macNativeGames)
        } else {
            XCTAssertNil(store.recommendedTunedEngine)
        }

        // Legacy queue entries stamped with `.kidWithSword` fall back to `.nxnative`.
        let queue = BuildQueueStore(file: nil, engineID: { "main" }, busy: { store.running }, start: { _ in nil })
        store.queue = queue
        queue.enqueue([
            QueueEntry(
                titleID: "0400486024DEC000",
                name: "Ocarina of Time",
                target: BuildTarget.ios,
                inputs: ["base": [oot.path], "keys": [keys.path]],
                outputDirectory: outDir.path,
                engineID: "main",
                upstream: .kidWithSword
            )
        ])
        XCTAssertEqual(queue.entries.first?.upstream, .nxnative)
    }

    func testNoLagKartMacOnlyIsolatedWorkDirAndRegistryAttribution() throws {
        let nlkTree = try makeVariantTree(name: "nlk", flags: "\"--progress\" \"--work-dir\" \"--fallback-icon\"")
        let runner = RecordingRunner()
        let outDir = temporary.appendingPathComponent("out-nlk", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        defaults.set(false, forKey: MacPreflight.defaultsKey)
        store.home = temporary.path
        store.noLagKartPath = nlkTree
        store.outDir = outDir.path

        let mkw = temporary.appendingPathComponent("MarioKartWorld [0400C3F00006E000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: mkw)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [mkw.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }
        store.target = BuildTarget.mac

        XCTAssertEqual(store.recommendedTunedEngine, .noLagKart)
        store.selectUpstream(.noLagKart)
        XCTAssertEqual(store.buildUpstream, .noLagKart)
        XCTAssertTrue(store.isMacOnlyUpstreamSelected)

        // Switching target to iOS is coerced back to Mac for No Lag Kart.
        store.target = BuildTarget.ios
        XCTAssertEqual(store.target, BuildTarget.mac)

        runner.onStart = { launch in
            guard let idx = launch.arguments.firstIndex(of: "-o"), idx + 1 < launch.arguments.count else { return }
            let appURL = URL(fileURLWithPath: launch.arguments[idx + 1])
            let macos = appURL.appendingPathComponent("Contents/MacOS")
            try? FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(at: macos.appendingPathComponent("Game"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
            try? FileManager.default.createSymbolicLink(at: macos.appendingPathComponent("dmhost"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
            let info: [String: Any] = [
                "CFBundlePackageType": "APPL",
                "CFBundleExecutable": "Game",
                "CFBundleIdentifier": "org.nxnative.0400c3f00006e000",
                "CFBundleName": "Mario Kart World",
                "DMTitleID": "0400C3F00006E000",
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? data.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
            }
        }

        store.startBuild()
        XCTAssertTrue(waitUntil { store.done && !store.macAppPath.isEmpty })

        let launch = try XCTUnwrap(runner.launches.first)
        XCTAssertTrue(launch.arguments.contains("--progress"))
        let workIdx = try XCTUnwrap(launch.arguments.firstIndex(of: "--work-dir"))
        XCTAssertEqual(launch.arguments[workIdx + 1], outDir.path + "/0400C3F00006E000_nolagkart_build")

        let bundle = try MacGameBundle.read(URL(fileURLWithPath: store.macAppPath))
        XCTAssertEqual(bundle.upstream, .noLagKart)
    }

    func testAllowlistGuardsCoverSingleGameHeaderProbeAndBatchQueue() throws {
        let nlkTree = try makeVariantTree(name: "nlk-guard", flags: "\"--work-dir\"")
        let store = BuildStore(localizer: localizer, runner: RecordingRunner(), repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.noLagKartPath = nlkTree

        let keys = temporary.appendingPathComponent("prod.keys")
        let mkw = temporary.appendingPathComponent("MKW [0400C3F00006E000].nsp")
        let other = temporary.appendingPathComponent("Other [0100152000022000].nsp")
        let untagged = temporary.appendingPathComponent("Renamed.nsp")
        for f in [keys, mkw, other, untagged] { try Data([0]).write(to: f) }

        // Pure empty state permits selecting active variants while retired Kid with Sword stays blocked.
        XCTAssertTrue(store.isUpstreamBlockedByCurrentGame(.kidWithSword))
        store.selectUpstream(.noLagKart)
        XCTAssertEqual(store.buildUpstream, .noLagKart)

        // Default-Deny on untagged ROM reverts to nxnative.
        store.readPackageTitleID = { _, _ in nil }
        store.updateSlot("base") { $0.paths = [untagged.path] }
        XCTAssertTrue(store.isUpstreamBlockedByCurrentGame(.kidWithSword))
        XCTAssertTrue(store.isUpstreamBlockedByCurrentGame(.noLagKart))
        XCTAssertEqual(store.buildUpstream, .nxnative)

        // Switching to MKW unlocks No Lag Kart while Kid with Sword stays blocked.
        store.updateSlot("base") { $0.paths = [mkw.path] }
        XCTAssertFalse(store.isUpstreamBlockedByCurrentGame(.noLagKart))
        XCTAssertTrue(store.isUpstreamBlockedByCurrentGame(.kidWithSword))

        // Queue whitelist gate: enqueueing mixed games under No Lag Kart keeps MKW on No Lag Kart and downgrades others to nxnative.
        store.updateSlot("base") { $0.paths = [] }
        store.selectUpstream(.noLagKart)
        let queue = BuildQueueStore(file: nil, engineID: { "main" }, busy: { store.running }, start: { _ in nil })
        store.queue = queue
        queue.enqueue([
            QueueEntry(titleID: "0400C3F00006E000", name: "MKW", target: BuildTarget.mac, inputs: ["base": [mkw.path], "keys": [keys.path]], outputDirectory: temporary.path, engineID: "main"),
            QueueEntry(titleID: "0100152000022000", name: "MK8D", target: BuildTarget.mac, inputs: ["base": [other.path], "keys": [keys.path]], outputDirectory: temporary.path, engineID: "main"),
        ])
        XCTAssertEqual(queue.entries.first { $0.titleID == "0400C3F00006E000" }?.upstream, .noLagKart)
        XCTAssertEqual(queue.entries.first { $0.titleID == "0100152000022000" }?.upstream, .nxnative)
    }

    func testGameFolderUsesActiveVariantEngineRootAndEnforcesAllowlist() throws {
        let nlkTree = try makeVariantTree(name: "nlk-folder", flags: "\"--work-dir\"")
        // Add Switch 2 folder + profile support markers ONLY inside nlkTree (not in repo.path).
        let dmDir = URL(fileURLWithPath: nlkTree).appendingPathComponent("dm/games/0400C3F00006E000", isDirectory: true)
        try FileManager.default.createDirectory(at: dmDir, withIntermediateDirectories: true)
        try Data("title_id\t0400C3F00006E000\nname\tMario Kart World\n".utf8).write(to: dmDir.appendingPathComponent("game.tsv"))
        try Data("# \"--work-dir\" \"--romfs-dir\" \"provisional\"\n".utf8)
            .write(to: URL(fileURLWithPath: nlkTree).appendingPathComponent("scripts/build_ipa_from_nsp.py"))

        let store = BuildStore(localizer: localizer, runner: RecordingRunner(), repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.noLagKartPath = nlkTree
        store.selectUpstream(.noLagKart)

        let mkwContents = GameFolder.Contents(
            folder: temporary.path,
            titleID: 0x0400C3F00006E000,
            updates: [],
            dlc: [],
            nup: nil
        )
        // Negative check: without scripts/pack_dump.py in nlkTree, engineBuildsFolders fails even if repo.path differs.
        XCTAssertEqual(store.gameFolderEngineProblem(mkwContents), localizer.t("folder.engineOld"))
        try Data("# pack_dump\n".utf8).write(to: URL(fileURLWithPath: nlkTree).appendingPathComponent("scripts/pack_dump.py"))
        XCTAssertNil(store.gameFolderEngineProblem(mkwContents), "Variant folder check must probe active variant engine root")

        let otherContents = GameFolder.Contents(
            folder: temporary.path,
            titleID: 0x0100152000022000,
            updates: [],
            dlc: [],
            nup: nil
        )
        XCTAssertEqual(store.gameFolderEngineProblem(otherContents), localizer.t("upstream.noLagKartOnlyTitle"))
    }

    func testFastRefreshAfterVariantBuildResetsActiveUpstreamToNxnative() throws {
        let nlkTree = try makeVariantTree(name: "nlk-fast", flags: "\"--progress\" \"--work-dir\"")
        let nxRepo = temporary.appendingPathComponent("nx-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: nxRepo.appendingPathComponent("dm/tools/nx_extract"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nxRepo.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try Data("// cs\n".utf8).write(to: nxRepo.appendingPathComponent("dm/tools/nx_extract/Program.cs"))
        try Data("# \"--from-seed\" \"--work-dir\" \"--progress\"\n".utf8).write(to: nxRepo.appendingPathComponent("scripts/build_ipa_from_nsp.py"))
        let dmGame = nxRepo.appendingPathComponent("dm/games/0400C3F00006E000", isDirectory: true)
        try FileManager.default.createDirectory(at: dmGame, withIntermediateDirectories: true)
        try Data("title_id\t0400C3F00006E000\nname\tMario Kart World\n".utf8).write(to: dmGame.appendingPathComponent("game.tsv"))
        repo.path = nxRepo.path
        repo.isRepo = true

        let runner = RecordingRunner()
        let outDir = temporary.appendingPathComponent("out-fast", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        defaults.set(false, forKey: MacPreflight.defaultsKey)
        store.home = temporary.path
        store.noLagKartPath = nlkTree
        store.outDir = outDir.path

        let mkw = temporary.appendingPathComponent("MKW [0400C3F00006E000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: mkw)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [mkw.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }
        store.target = BuildTarget.mac
        store.selectUpstream(.noLagKart)

        func writeSyntheticMacApp(at appURL: URL) {
            let macos = appURL.appendingPathComponent("Contents/MacOS")
            try? FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            try? FileManager.default.createSymbolicLink(at: macos.appendingPathComponent("Game"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
            try? FileManager.default.createSymbolicLink(at: macos.appendingPathComponent("dmhost"), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
            let info: [String: Any] = [
                "CFBundlePackageType": "APPL",
                "CFBundleExecutable": "Game",
                "CFBundleIdentifier": "org.nxnative.0400c3f00006e000",
                "CFBundleName": "Mario Kart World",
                "DMTitleID": "0400C3F00006E000",
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0) {
                try? data.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
            }
        }

        runner.onStart = { launch in
            guard let idx = launch.arguments.firstIndex(of: "-o"), idx + 1 < launch.arguments.count else { return }
            writeSyntheticMacApp(at: URL(fileURLWithPath: launch.arguments[idx + 1]))
        }

        // 1. Build with No Lag Kart -> MacGameBundle reads .noLagKart from BuiltUpstreamRegistry.
        store.startBuild()
        XCTAssertTrue(waitUntil { store.done && !store.macAppPath.isEmpty })
        let builtAppPath = store.macAppPath
        XCTAssertEqual(store.activeBuildUpstream, .noLagKart)
        XCTAssertEqual(try MacGameBundle.read(URL(fileURLWithPath: builtAppPath)).upstream, .noLagKart)

        // 2. Next, perform a Fast Refresh on the same title (even with buildUpstream still on .nxnative or .noLagKart):
        // activeBuildUpstream MUST reset to .nxnative and clear the stale .noLagKart attribution.
        runner.launches.removeAll()
        let seedDir = URL(fileURLWithPath: store.seedCacheRoot).appendingPathComponent("0400C3F00006E000", isDirectory: true)
        try FileManager.default.createDirectory(at: seedDir, withIntermediateDirectories: true)
        try Data("seed".utf8).write(to: seedDir.appendingPathComponent("seed.json"))
        // Rewrite plist timestamp/size when refreshing so BuiltUpstreamRegistry must be updated by finishMacApp.
        runner.onStart = { launch in
            guard let idx = launch.arguments.firstIndex(of: "-o"), idx + 1 < launch.arguments.count else { return }
            let appURL = URL(fileURLWithPath: launch.arguments[idx + 1])
            writeSyntheticMacApp(at: appURL)
            let res = appURL.appendingPathComponent("Contents/Resources")
            try? FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
            try? Data("refreshed".utf8).write(to: res.appendingPathComponent("marker.txt"))
        }

        store.startFastRefresh(
            titleID: "0400C3F00006E000",
            targetName: BuildTarget.mac,
            outDir: outDir.path,
            gameName: "Mario Kart World",
            existingMacAppPath: builtAppPath
        )
        XCTAssertTrue(waitUntil { !runner.launches.isEmpty && store.done && !store.running })
        XCTAssertEqual(store.activeBuildUpstream, .nxnative, "Fast refresh must reset activeBuildUpstream to .nxnative")
        XCTAssertNotEqual(store.macAppPath, builtAppPath, "Fast refresh must produce/refresh nxnative bundle without overwriting tuned bundle")
        XCTAssertEqual(try MacGameBundle.read(URL(fileURLWithPath: store.macAppPath)).upstream, .nxnative)
        XCTAssertEqual(try MacGameBundle.read(URL(fileURLWithPath: builtAppPath)).upstream, .noLagKart, "Existing tuned bundle must stay untouched")
    }

    func testUnifiedRecommendationAndBlockedReasonRespectMNGNUPGuard() throws {
        let mngTree = temporary.appendingPathComponent("mng-legacy", isDirectory: true)
        try FileManager.default.createDirectory(at: mngTree.appendingPathComponent("games/totk"), withIntermediateDirectories: true)
        try Data("#!/usr/bin/env python3\n".utf8).write(to: mngTree.appendingPathComponent("build_app.py"))

        let runner = RecordingRunner()
        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        store.home = temporary.path
        store.macNativeGamesPath = mngTree.path
        store.target = BuildTarget.mac

        let pokopiaNUP = temporary.appendingPathComponent("Pokemon Pokopia [0400A3A01EE4C000].nup")
        try Data([0]).write(to: pokopiaNUP)
        store.updateSlot("base") { $0.paths = [pokopiaNUP.path] }

        // Legacy MNG blocks Pokopia .nup: unified recommendation must stay nil and blockedReasonKey(.macNativeGames) must report the dump-folder reason.
        XCTAssertNil(store.recommendedTunedEngine)
        XCTAssertEqual(store.tunedEnginesForCurrentGame, [])
        XCTAssertEqual(store.blockedReasonKey(for: .macNativeGames), "upstream.mngNeedsDumpFolder")

        // Installing tools/nup_input.py unlocks unified MNG recommendation immediately.
        let toolsDir = mngTree.appendingPathComponent("tools", isDirectory: true)
        try FileManager.default.createDirectory(at: toolsDir, withIntermediateDirectories: true)
        try Data("# nup_input\n".utf8).write(to: toolsDir.appendingPathComponent("nup_input.py"))
        store.macNativeGamesPath = mngTree.path
        XCTAssertEqual(store.recommendedTunedEngine, .macNativeGames)
        XCTAssertEqual(store.tunedEnginesForCurrentGame, [.macNativeGames])
    }

    func testNoLagKartMacBuildPatchesExistingTreeBeforeLaunchingScript() throws {
        let nlkTree = try makeVariantTree(name: "Application Support nlk-existing-mac", flags: "\"--work-dir\" \"--progress\"")
        let fm = FileManager.default
        let makefileURL = URL(fileURLWithPath: nlkTree).appendingPathComponent(NoLagKartCompat.hostMakefileRelativePath)
        try fm.createDirectory(at: makefileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let unpatchedMakefile = """
        ifeq ($(GAME),0400C3F00006E000)
        ifneq ($(wildcard ../../mkw/pgo/dmhost.profdata),)
        CFLAGS+=-fprofile-instr-use=$(abspath ../../mkw/pgo/dmhost.profdata) -Wno-profile-instr-out-of-date
        endif
        endif
        """
        try unpatchedMakefile.write(to: makefileURL, atomically: true, encoding: .utf8)

        let runner = RecordingRunner()
        let outDir = temporary.appendingPathComponent("out-nlk-mac", isDirectory: true)
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let store = BuildStore(localizer: localizer, runner: runner, repo: repo, deps: deps, engine: engine, devices: devices, defaults: defaults)
        defaults.set(false, forKey: MacPreflight.defaultsKey)
        store.home = temporary.path
        store.noLagKartPath = nlkTree
        store.outDir = outDir.path

        let mkw = temporary.appendingPathComponent("MarioKartWorld [0400C3F00006E000].nsp")
        let keys = temporary.appendingPathComponent("prod.keys")
        try Data([0]).write(to: mkw)
        try Data([0]).write(to: keys)
        store.updateSlot("base") { $0.paths = [mkw.path] }
        store.updateSlot("keys") { $0.paths = [keys.path] }
        store.target = BuildTarget.mac
        store.selectUpstream(.noLagKart)

        var makefileAtLaunch = ""
        runner.onStart = { _ in
            makefileAtLaunch = (try? String(contentsOf: makefileURL, encoding: .utf8)) ?? ""
        }

        store.startBuild()
        XCTAssertTrue(waitUntil { !runner.launches.isEmpty && !store.running })
        XCTAssertTrue(
            makefileAtLaunch.contains("CFLAGS+=-fprofile-instr-use=\"$(abspath ../../mkw/pgo/dmhost.profdata)\" -Wno-profile-instr-out-of-date"),
            "Existing No Lag Kart tree must be patched before launching Mac build"
        )
        XCTAssertTrue(makefileAtLaunch.contains("ifneq ($(wildcard ../../mkw/pgo/dmhost.profdata),)"))
    }
}
