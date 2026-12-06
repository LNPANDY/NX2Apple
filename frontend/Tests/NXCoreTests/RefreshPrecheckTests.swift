import Foundation
import XCTest
@testable import NXCore

final class RefreshPrecheckTests: XCTestCase {
    private var tempDir: URL!
    private let fm = FileManager.default
    private let stardewTID = "0100E65002BB8000"

    override func setUpWithError() throws {
        tempDir = fm.temporaryDirectory.appendingPathComponent("nx-refresh-precheck-" + UUID().uuidString)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: tempDir)
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func engineRoot() throws -> URL {
        let url = repoRoot.appendingPathComponent("engine")
        XCTAssertTrue(fm.fileExists(atPath: url.appendingPathComponent("dm/tools/shader_lib.py").path))
        return url
    }

    private func runPython(_ script: String, args: [String], env: [String: String] = [:]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script] + args
        var merged = ProcessInfo.processInfo.environment
        for (k, v) in env { merged[k] = v }
        p.environment = merged
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(p.terminationStatus, 0, "python \(script) \(args) failed: stdout=\(stdout) stderr=\(stderr)")
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func copyProfile(tid: String, to repo: URL) throws -> URL {
        let src = try engineRoot().appendingPathComponent("dm/games/" + tid.lowercased())
        let dst = repo.appendingPathComponent("dm/games/" + tid.lowercased())
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: src, to: dst)
        return dst
    }

    private func makeMockRepo(chain: String, copyTIDs: [String] = []) throws -> URL {
        let repo = tempDir.appendingPathComponent("repo-" + UUID().uuidString)
        let nvnDir = repo.appendingPathComponent("dm/gfx/nvn")
        let toolsDir = repo.appendingPathComponent("dm/gfx/tools")
        try fm.createDirectory(at: nvnDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: toolsDir, withIntermediateDirectories: true)
        try "#define DMSH_CHAIN \"\(chain)\"\n".write(
            to: nvnDir.appendingPathComponent("dmsh_chain.h"),
            atomically: true,
            encoding: .utf8
        )
        for tid in copyTIDs {
            _ = try copyProfile(tid: tid, to: repo)
        }
        return repo
    }

    private func packShaderLibDirect(
        at libDir: URL,
        gameID: String,
        inputsDigest: String,
        leaveOutPulling: Bool = false
    ) throws {
        try fm.createDirectory(at: libDir, withIntermediateDirectories: true)
        try Data("metallib".utf8).write(to: libDir.appendingPathComponent("0000000000000001_b.metallib"))
        if leaveOutPulling {
            try Data("pull".utf8).write(to: libDir.appendingPathComponent("0000000000000001_bp.metallib"))
        }
        let stamp = "game\t\(gameID)\ninputs\t\(inputsDigest)\n"
        try Data(stamp.utf8).write(to: libDir.appendingPathComponent("inputs.tsv"))
        let toolsDir = try engineRoot().appendingPathComponent("dm/tools").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [
            "-c",
            "import sys; sys.path.insert(0, sys.argv[1]); import shader_lib; assert shader_lib.pack(sys.argv[2], leave_out=(sys.argv[3]=='1'))",
            toolsDir,
            libDir.path,
            leaveOutPulling ? "1" : "0",
        ]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    @discardableResult
    private func writeNVNSeed(
        seedRoot: URL,
        tid: String,
        chain: String,
        profileDirForDigest: String? = nil,
        inputsDigest: String? = nil,
        tableChain: String? = nil,
        tableInputs: String? = nil,
        leaveOutPulling: Bool = false,
        withMetalSources: Bool = true,
        pkgKeyByte: UInt8 = 1,
        extraMapLines: String = ""
    ) throws -> (seedDir: URL, inputsDigest: String) {
        let seedDir = URL(fileURLWithPath: BuildSeedCache.seedDirectory(for: tid, seedRoot: seedRoot.path))
        let pkgDir = seedDir.appendingPathComponent("shader/pkg")
        let tablesDir = seedDir.appendingPathComponent("shader/tables")
        try fm.createDirectory(at: seedDir.appendingPathComponent("ExeFS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tablesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: seedDir.appendingPathComponent("shader/ios"), withIntermediateDirectories: true)
        if withMetalSources {
            try fm.createDirectory(at: seedDir.appendingPathComponent("metal-sources"), withIntermediateDirectories: true)
        }
        try Data("exefs".utf8).write(to: seedDir.appendingPathComponent("ExeFS/main"))

        var binBytes = Array("BTCDBTCD".utf8)
        binBytes.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, pkgKeyByte])
        try Data(binBytes).write(to: pkgDir.appendingPathComponent("p0.bin"))

        let hexKey = String(format: "%016x", UInt64(pkgKeyByte))
        let mapText = "package\tindex\tstage\tkey\tsource\np0.bin\t0\tvs\t\(hexKey)\tsrc\n" + extraMapLines
        try Data(mapText.utf8).write(to: tablesDir.appendingPathComponent("shader_map.tsv"))
        try Data("\(hexKey)\tvs\t0\n".utf8).write(to: tablesDir.appendingPathComponent("shader_facts.tsv"))
        try Data("\(hexKey)\t\(hexKey)\n".utf8).write(to: tablesDir.appendingPathComponent("shader_pairs.tsv"))

        let resolvedDigest: String
        if let inputsDigest {
            resolvedDigest = inputsDigest
        } else if let profileDirForDigest {
            resolvedDigest = try XCTUnwrap(
                RefreshPrecheck.computeProfileInputsDigest(
                    profileDir: profileDirForDigest,
                    fallbackTablesDir: tablesDir.path
                )
            )
        } else {
            resolvedDigest = "deadbeef0001"
        }

        let tChain = tableChain ?? chain
        let tInputs = tableInputs ?? resolvedDigest
        let head = "# chain b-\(tChain) inputs \(tInputs) fixture\n"
        try Data(head.utf8).write(to: tablesDir.appendingPathComponent("c1_full.tsv"))
        try Data(head.utf8).write(to: tablesDir.appendingPathComponent("cb_extent.tsv"))

        let libDir = seedDir.appendingPathComponent("shader/ios/b-" + chain)
        try packShaderLibDirect(at: libDir, gameID: tid.lowercased(), inputsDigest: resolvedDigest, leaveOutPulling: leaveOutPulling)

        let record = BuildSeedRecord(
            titleID: tid,
            baseTitleID: tid,
            appName: "Test Game",
            gfxAPI: "nvn",
            chain: chain,
            profileID: tid.lowercased(),
            profileKind: "registered",
            romfsIdentity: "DMROMFSID1 title=\(tid) size=64 index=deadbeef"
        )
        try JSONEncoder().encode(record).write(to: seedDir.appendingPathComponent("seed.json"))
        return (seedDir, resolvedDigest)
    }

    func testProfileInputsDigestMatchesRealDmshChainTool() throws {
        let engine = try engineRoot()
        let dmshChainTool = engine.appendingPathComponent("dm/gfx/tools/dmsh_chain.py").path
        for tid in [stardewTID, "0100152000022000", "01007ef00011e000"] {
            let profileDir = engine.appendingPathComponent("dm/games/" + tid.lowercased()).path
            let swiftDigest = try XCTUnwrap(RefreshPrecheck.computeProfileInputsDigest(profileDir: profileDir))
            let pyDigest = try runPython(dmshChainTool, args: ["--inputs"], env: ["DM_GAME": tid.lowercased()])
            XCTAssertEqual(swiftDigest, pyDigest, "Inputs digest must match dmsh_chain.py --inputs for \(tid)")
        }
    }

    func testStardewPathBChainChangeWithLocalImgIsNeverFastAndReportsChainChanged() throws {
        let oldChain = "111122223333"
        let newChain = "108c5f92c3c4"
        let repo = try makeMockRepo(chain: newChain, copyTIDs: [stardewTID])
        let profileDir = repo.appendingPathComponent("dm/games/" + stardewTID.lowercased()).path

        let seedRoot = tempDir.appendingPathComponent("seeds")
        let outDir = tempDir.appendingPathComponent("out")
        _ = try writeNVNSeed(seedRoot: seedRoot, tid: stardewTID, chain: oldChain, profileDirForDigest: profileDir)

        let localImg = outDir.appendingPathComponent("games/Stardew Valley/Stardew Valley.img")
        try fm.createDirectory(at: localImg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("img".utf8).write(to: localImg)

        let assessment = GameUpdateCatalog.assess(
            titleID: stardewTID,
            isMarkedOlder: true,
            hasMacBuild: false,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            appVersion: "1.5.1",
            gitSpecificChanged: false,
            seedRoot: seedRoot.path,
            repoPath: repo.path
        )

        XCTAssertFalse(assessment.canFastRefreshIOS, "Path B chain mismatch must never be marked fast refresh")
        XCTAssertTrue(assessment.canSeedRefreshIOS, "Local .img still allows --from-seed prefill refresh without original NSP")
        XCTAssertTrue(assessment.needsShaderRebuildIOS)
        XCTAssertEqual(assessment.shaderRebuildReasonIOS, .chainChanged)
        XCTAssertFalse(assessment.missingOriginalPackage)
        XCTAssertEqual(assessment.heroState, .generalSync(fast: false))
    }

    func testMatchingChainButChangedProfileInputsRequiresShaderRebuild() throws {
        let chain = "108c5f92c3c4"
        let repo = try makeMockRepo(chain: chain, copyTIDs: [stardewTID])
        let profileDir = repo.appendingPathComponent("dm/games/" + stardewTID.lowercased())

        let seedRoot = tempDir.appendingPathComponent("seeds-inputs")
        let outDir = tempDir.appendingPathComponent("out-inputs")
        let seedInfo = try writeNVNSeed(seedRoot: seedRoot, tid: stardewTID, chain: chain, profileDirForDigest: profileDir.path)
        let seedMap = try String(contentsOf: seedInfo.seedDir.appendingPathComponent("shader/tables/shader_map.tsv"), encoding: .utf8)

        let localImg = outDir.appendingPathComponent("games/Stardew Valley/Stardew Valley.img")
        try fm.createDirectory(at: localImg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("img".utf8).write(to: localImg)

        // Mutate shader_map.tsv with an extra comment in repo profile so shader rows match seed_map while input bytes digest changes
        let shaderMap = profileDir.appendingPathComponent("shader_map.tsv")
        try (seedMap + "# simulated shader table tweak\n").write(to: shaderMap, atomically: true, encoding: .utf8)

        let plan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: false,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            seedRoot: seedRoot.path,
            repoPath: repo.path
        )

        XCTAssertFalse(plan.canFastRefreshIOS)
        XCTAssertTrue(plan.canSeedRefreshIOS)
        XCTAssertTrue(plan.needsShaderRebuildIOS)
        XCTAssertEqual(plan.shaderRebuildReasonIOS, .inputsChanged)
    }

    func testPlatformDimensionMacCacheMissingVsPresentWithMatchingIOSPathA() throws {
        let chain = "108c5f92c3c4"
        let repo = try makeMockRepo(chain: chain, copyTIDs: [stardewTID])
        let profileDir = repo.appendingPathComponent("dm/games/" + stardewTID.lowercased()).path

        let seedRoot = tempDir.appendingPathComponent("seeds-mac")
        let outDir = tempDir.appendingPathComponent("out-mac")
        let seedInfo = try writeNVNSeed(seedRoot: seedRoot, tid: stardewTID, chain: chain, profileDirForDigest: profileDir)

        let macApp = outDir.appendingPathComponent("Stardew Valley.app")
        try fm.createDirectory(at: macApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)

        // No workDir/shader/cache/b-<chain> yet -> iOS is fastReuse, Mac must rebuild from metal-sources
        let withoutMacCache = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: true,
            macAppPath: macApp.path,
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            seedRoot: seedRoot.path,
            repoPath: repo.path
        )
        XCTAssertTrue(withoutMacCache.canFastRefreshIOS)
        XCTAssertFalse(withoutMacCache.needsShaderRebuildIOS)
        XCTAssertFalse(withoutMacCache.canFastRefreshMac)
        XCTAssertTrue(withoutMacCache.canSeedRefreshMac)
        XCTAssertTrue(withoutMacCache.needsShaderRebuildMac)
        XCTAssertEqual(withoutMacCache.shaderRebuildReasonMac, .cacheMissing)

        // Create real packed Mac shader cache b-<chain>.img -> Mac becomes fastReuse too
        let macCacheLib = outDir.appendingPathComponent("\(stardewTID)_build/shader/cache/b-" + chain)
        try packShaderLibDirect(at: macCacheLib, gameID: stardewTID.lowercased(), inputsDigest: seedInfo.inputsDigest)

        let withMacCache = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: true,
            macAppPath: macApp.path,
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            seedRoot: seedRoot.path,
            repoPath: repo.path
        )
        XCTAssertTrue(withMacCache.canFastRefreshMac)
        XCTAssertFalse(withMacCache.needsShaderRebuildMac)
        XCTAssertTrue(withMacCache.canFastRefreshIOS)
        XCTAssertFalse(withMacCache.needsShaderRebuildIOS)
    }

    func testPullingLeftOutAndTablesMismatchPreventFastRefresh() throws {
        let chain = "108c5f92c3c4"
        let repo = try makeMockRepo(chain: chain, copyTIDs: [stardewTID])
        let profileDir = repo.appendingPathComponent("dm/games/" + stardewTID.lowercased()).path

        let outDir = tempDir.appendingPathComponent("out-edge")
        let localImg = outDir.appendingPathComponent("games/Stardew Valley/Stardew Valley.img")
        try fm.createDirectory(at: localImg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("img".utf8).write(to: localImg)

        let pullSeeds = tempDir.appendingPathComponent("seeds-pull")
        _ = try writeNVNSeed(
            seedRoot: pullSeeds,
            tid: stardewTID,
            chain: chain,
            profileDirForDigest: profileDir,
            leaveOutPulling: true
        )
        let pullPlan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: false,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            seedRoot: pullSeeds.path,
            repoPath: repo.path
        )
        XCTAssertFalse(pullPlan.canFastRefreshIOS)
        XCTAssertEqual(pullPlan.shaderRebuildReasonIOS, .pullingMissing)

        let tableSeeds = tempDir.appendingPathComponent("seeds-tables")
        _ = try writeNVNSeed(
            seedRoot: tableSeeds,
            tid: stardewTID,
            chain: chain,
            profileDirForDigest: profileDir,
            tableInputs: "000000000000"
        )
        let tablePlan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: false,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            seedRoot: tableSeeds.path,
            repoPath: repo.path
        )
        XCTAssertFalse(tablePlan.canFastRefreshIOS)
        XCTAssertEqual(tablePlan.shaderRebuildReasonIOS, .tablesMismatch)
    }

    func testPost9b1d34a8NoStaticShaderMapFallsBackToSeedTablesAndReturnsFastReuse() throws {
        let chain = "108c5f92c3c4"
        let repo = try makeMockRepo(chain: chain, copyTIDs: [stardewTID])
        let profileDir = repo.appendingPathComponent("dm/games/" + stardewTID.lowercased())
        // Ensure static shader_map.tsv is absent in repo profile (post-9b1d34a8 layout) while hand-written geo_mesh.tsv lives in repo
        try? fm.removeItem(at: profileDir.appendingPathComponent("shader_map.tsv"))
        try Data("0000000000000001\t0000000000000002\n".utf8).write(to: profileDir.appendingPathComponent("geo_mesh.tsv"))

        let seedRoot = tempDir.appendingPathComponent("seeds-9b1d34a8")
        let outDir = tempDir.appendingPathComponent("out-9b1d34a8")
        let seedInfo = try writeNVNSeed(seedRoot: seedRoot, tid: stardewTID, chain: chain, profileDirForDigest: profileDir.path)

        // Compare computeProfileInputsDigest(profileDir, fallbackTablesDir) against real dmsh_chain.py --inputs on merged copy
        let mergedProfile = tempDir.appendingPathComponent("merged-profile/\(stardewTID.lowercased())")
        try fm.createDirectory(at: mergedProfile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: profileDir, to: mergedProfile)
        for name in ["shader_map.tsv", "shader_facts.tsv", "shader_pairs.tsv"] {
            try fm.copyItem(
                at: seedInfo.seedDir.appendingPathComponent("shader/tables/" + name),
                to: mergedProfile.appendingPathComponent(name)
            )
        }
        let dmshChainTool = try engineRoot().appendingPathComponent("dm/gfx/tools/dmsh_chain.py").path
        let pyDigest = try runPython(dmshChainTool, args: ["--inputs"], env: ["DM_GAME": mergedProfile.path])
        XCTAssertEqual(seedInfo.inputsDigest, pyDigest)

        let macApp = outDir.appendingPathComponent("Stardew Valley.app")
        try fm.createDirectory(at: macApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let macCacheLib = outDir.appendingPathComponent("\(stardewTID)_build/shader/cache/b-" + chain)
        try packShaderLibDirect(at: macCacheLib, gameID: stardewTID.lowercased(), inputsDigest: seedInfo.inputsDigest)

        let plan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: true,
            macAppPath: macApp.path,
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outDir.path,
            gameName: "Stardew Valley",
            seedRoot: seedRoot.path,
            repoPath: repo.path
        )
        XCTAssertEqual(plan.iosPlan, .fastReuse)
        XCTAssertEqual(plan.macPlan, .fastReuse)
    }

    func testMissingOrStaleSplitTablesAndPkgRouteToRebuildOrImgRecovery() throws {
        let chain = "108c5f92c3c4"
        let repo = try makeMockRepo(chain: chain, copyTIDs: [stardewTID])
        let profileDir = repo.appendingPathComponent("dm/games/" + stardewTID.lowercased()).path

        // 1. Stale shader_map.tsv (pkg carries key 0000000000000002 not listed in shader_map.tsv)
        let staleSeeds = tempDir.appendingPathComponent("seeds-stale-map")
        let staleInfo = try writeNVNSeed(seedRoot: staleSeeds, tid: stardewTID, chain: chain, profileDirForDigest: profileDir)
        var twoKeyPkg = Array("BTCDBTCD".utf8)
        twoKeyPkg.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 1])
        twoKeyPkg.append(contentsOf: Array("BTCDBTCD".utf8))
        twoKeyPkg.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 2])
        try Data(twoKeyPkg).write(to: staleInfo.seedDir.appendingPathComponent("shader/pkg/p0.bin"))

        let outNoImg = tempDir.appendingPathComponent("out-no-img")
        let noImgPlan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: true,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outNoImg.path,
            gameName: "Stardew Valley",
            seedRoot: staleSeeds.path,
            repoPath: repo.path
        )
        XCTAssertEqual(noImgPlan.iosPlan, .needsImgRecovery(rebuildsShaders: true))
        XCTAssertEqual(noImgPlan.macPlan, .fullRebuild(missingPackage: true))

        // With local .img on disk -> iOS & Mac guide/trigger shader resplit rebuild (.tablesMismatch)
        let outWithImg = tempDir.appendingPathComponent("out-with-img")
        let localImg = outWithImg.appendingPathComponent("games/Stardew Valley/Stardew Valley.img")
        try fm.createDirectory(at: localImg.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("DMROMFS1img".utf8).write(to: localImg)
        let macApp = outWithImg.appendingPathComponent("Stardew Valley.app")
        try fm.createDirectory(at: macApp.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try Data("DMROMFS1app".utf8).write(to: macApp.appendingPathComponent("Contents/Resources/romfs.img"))
        let withImgPlan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: true,
            macAppPath: macApp.path,
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outWithImg.path,
            gameName: "Stardew Valley",
            seedRoot: staleSeeds.path,
            repoPath: repo.path
        )
        XCTAssertEqual(withImgPlan.iosPlan, .seedRebuildShaders(.tablesMismatch))
        XCTAssertEqual(withImgPlan.macPlan, .seedRebuildShaders(.tablesMismatch))

        // 2. Missing shader_facts.tsv also blocks fastReuse
        let factsSeeds = tempDir.appendingPathComponent("seeds-missing-facts")
        let factsInfo = try writeNVNSeed(seedRoot: factsSeeds, tid: stardewTID, chain: chain, profileDirForDigest: profileDir)
        try fm.removeItem(at: factsInfo.seedDir.appendingPathComponent("shader/tables/shader_facts.tsv"))
        let factsPlan = RefreshPrecheck.evaluate(
            titleID: stardewTID,
            hasMacBuild: false,
            macAppPath: "",
            hasIOSBuild: true,
            hasReadableSourceInputs: false,
            outDir: outNoImg.path,
            gameName: "Stardew Valley",
            seedRoot: factsSeeds.path,
            repoPath: repo.path
        )
        XCTAssertEqual(factsPlan.iosPlan, .needsImgRecovery(rebuildsShaders: true))
    }

    func testSeedAOCFinderResolvesRealMacAppAddOnContentBundleAlongsideSymlinkedResourcesAOC() throws {
        let outDir = tempDir.appendingPathComponent("out-mac-aoc-plugin")
        let macApp = outDir.appendingPathComponent("Dead Cells.app")
        let pluginAOC = macApp.appendingPathComponent("Contents/PlugIns/AddOnContent.bundle/Contents/Resources/aoc")
        try fm.createDirectory(at: pluginAOC, withIntermediateDirectories: true)
        try Data("DMROMFS1dlc1".utf8).write(to: pluginAOC.appendingPathComponent("1.img"))
        let resDir = macApp.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: resDir.appendingPathComponent("aoc").path,
            withDestinationPath: "../PlugIns/AddOnContent.bundle/Contents/Resources/aoc"
        )

        let found = SeedAOCFinder.collectLocalAOCDirectory(
            titleID: "0100646009FBE000",
            outDir: outDir.path,
            gameName: "Dead Cells",
            macAppPath: macApp.path,
            oneGameIPAPath: nil,
            knownArchivePath: nil,
            workDir: nil
        )
        XCTAssertEqual(found, pluginAOC.path)

        // Ensure an external symlinked Resources/aoc without AddOnContent.bundle is still rejected.
        let escapeTarget = tempDir.appendingPathComponent("outside-aoc")
        try fm.createDirectory(at: escapeTarget, withIntermediateDirectories: true)
        try Data("DMROMFS1esc".utf8).write(to: escapeTarget.appendingPathComponent("1.img"))
        let badApp = tempDir.appendingPathComponent("bad-out/Evil.app")
        let badRes = badApp.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: badRes, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: badRes.appendingPathComponent("aoc").path, withDestinationPath: escapeTarget.path)
        let badFound = SeedAOCFinder.collectLocalAOCDirectory(
            titleID: "0100646009FBE000",
            outDir: badApp.deletingLastPathComponent().path,
            gameName: "Evil",
            macAppPath: badApp.path,
            oneGameIPAPath: nil,
            knownArchivePath: nil,
            workDir: nil
        )
        XCTAssertNil(badFound)
    }
}
