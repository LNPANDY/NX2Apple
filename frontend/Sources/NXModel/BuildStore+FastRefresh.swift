import Foundation
import Combine
import NXCore

extension BuildStore {
    private func clearFastRefreshContext() {
        fastRefreshActive = false
        fastRefreshTitleID = nil
        fastRefreshBaseDir = nil
        fastRefreshGameName = nil
        fastRefreshExternalImgPath = nil
    }

    /// Starts a fast refresh build from a build seed without requiring NSPs or keys.
    package func startFastRefresh(
        titleID: String,
        target: Int,
        outDir: String? = nil,
        gameName: String? = nil,
        existingMacAppPath: String? = nil,
        externalImgPath: String? = nil,
        cheatsDir: String? = nil
    ) {
        startFastRefresh(
            titleID: titleID,
            targetName: target == 0 ? BuildTarget.mac : BuildTarget.ios,
            outDir: outDir,
            gameName: gameName,
            existingMacAppPath: existingMacAppPath,
            externalImgPath: externalImgPath,
            cheatsDir: cheatsDir
        )
    }

    /// Compatibility forwarder matching the original 4-parameter signature.
    package func startFastRefresh(
        titleID: String,
        target: Int,
        gameName: String?,
        existingMacAppPath: String?
    ) {
        startFastRefresh(
            titleID: titleID,
            target: target,
            outDir: nil,
            gameName: gameName,
            existingMacAppPath: existingMacAppPath,
            externalImgPath: nil,
            cheatsDir: nil
        )
    }

    /// Compatibility forwarder matching the named target 4-parameter signature.
    package func startFastRefresh(
        titleID: String,
        targetName: String,
        gameName: String?,
        existingMacAppPath: String?
    ) {
        startFastRefresh(
            titleID: titleID,
            targetName: targetName,
            outDir: nil,
            gameName: gameName,
            existingMacAppPath: existingMacAppPath,
            externalImgPath: nil,
            cheatsDir: nil
        )
    }

    /// Starts a fast refresh build using a named build target ("mac-app" or "ios").
    package func startFastRefresh(
        titleID: String,
        targetName: String,
        outDir: String? = nil,
        gameName: String? = nil,
        existingMacAppPath: String? = nil,
        externalImgPath: String? = nil,
        cheatsDir: String? = nil,
        autoFetchCheats: Bool? = nil,
        knownArchivePath: String? = nil,
        forceShaderRebuildTrailer: Bool = false,
        separateRomfs: Bool? = nil
    ) {
        guard !running else { return }
        let tid = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !tid.isEmpty else { return }
        // Fast refresh is exclusive to nxnative; never run under MacNativeGames or an external builder's Python.
        if buildUpstream != .nxnative {
            buildUpstream = .nxnative
        }
        hintedTitleID = nil

        guard repo.isRepo else {
            fail(repo.path.isEmpty ? t("msg.repoInvalidEmpty") : String(format: t("msg.repoInvalid"), shortPath(repo.path)))
            return
        }
        guard RepoLayout.supportsBuildSeed(repo.path) else {
            fail(String(format: t("msg.toolsOld"), "scripts/build_ipa_from_nsp.py (--from-seed)"))
            return
        }

        let py = resolveBuildPython()
        let seedRoot = seedCacheRoot
        let trimmedExternalImg = externalImgPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validExternalImg: String? = (!trimmedExternalImg.isEmpty && FileManager.default.fileExists(atPath: trimmedExternalImg))
            ? trimmedExternalImg
            : nil

        let resolvedOutDir: String = {
            if let explicit = outDir, !explicit.isEmpty { return explicit }
            if !self.outDir.isEmpty { return self.outDir }
            if let archive = knownArchivePath, !archive.isEmpty {
                let archiveDir = archive.lowercased().hasSuffix(".img") ? (archive as NSString).deletingLastPathComponent : archive
                let parent = (archiveDir as NSString).deletingLastPathComponent
                if (parent as NSString).lastPathComponent == "games" {
                    let root = (parent as NSString).deletingLastPathComponent
                    if !root.isEmpty && root != "/" { return root }
                }
            }
            if let app = existingMacAppPath, !app.isEmpty {
                let parent = (app as NSString).deletingLastPathComponent
                if !parent.isEmpty && parent != "/" { return parent }
            }
            let sameGame = (gameFolder?.hasTitleID == true && gameFolder?.titleIDHex.caseInsensitiveCompare(tid) == .orderedSame)
                || (!basePath.isEmpty && TitleID.parse(basePath).map { String(format: "%016llX", $0) }?.caseInsensitiveCompare(tid) == .orderedSame)
            if sameGame && !inputFolder.isEmpty && inputFolder != "/" {
                return inputFolder
            }
            return self.refreshBuildsRoot
        }()

        try? FileManager.default.createDirectory(atPath: resolvedOutDir, withIntermediateDirectories: true)
        let selectedWorkRoot = BuildCacheRoots.workRoot(defaults: defaults)
        let workDir = selectedWorkRoot.map { ($0 as NSString).appendingPathComponent(tid + "_build") }
            ?? (resolvedOutDir + "/" + tid + "_build")

        // Configure store state for fast refresh (external image path is set after device verification succeeds)
        fastRefreshActive = true
        fastRefreshTitleID = tid
        fastRefreshBaseDir = resolvedOutDir
        fastRefreshGameName = (gameName?.isEmpty == false) ? gameName : nil
        fastRefreshExternalImgPath = nil
        self.target = BuildTarget.normalized(targetName)
        runningTarget = self.target

        let isMac = self.target == BuildTarget.mac
        if !isMac, !shellDeviceChecked, !exportsShell {
            guard installsDirectly else {
                doneNote = t("shell.needsDevice")
                done = false
                running = false
                clearFastRefreshContext()
                return
            }
            verifyShellDevice { [weak self] in
                self?.startFastRefresh(
                    titleID: tid,
                    targetName: targetName,
                    outDir: outDir,
                    gameName: gameName,
                    existingMacAppPath: existingMacAppPath,
                    externalImgPath: externalImgPath,
                    cheatsDir: cheatsDir,
                    autoFetchCheats: autoFetchCheats,
                    knownArchivePath: knownArchivePath,
                    forceShaderRebuildTrailer: forceShaderRebuildTrailer,
                    separateRomfs: separateRomfs
                )
            }
            return
        }
        shellDeviceChecked = false

        if cloudFolderCheck(workDir) {
            failure = BuildFailure(kind: .cloudFolder, gameName: nil, detail: workDir)
            fail(failureWhat(failure!))
            clearFastRefreshContext()
            return
        }

        if !isMac, !exportsOneGame, !exportsFramework {
            if exportsShell && devices.hasInvalidExportBundleID {
                fail(t("shell.invalidBundleID"))
                clearFastRefreshContext()
                return
            }
            if let why = shellRootProblem() {
                fail(why)
                clearFastRefreshContext()
                return
            }
        }
        if let why = seedRootProblem() {
            fail(why)
            clearFastRefreshContext()
            return
        }

        activeRunStartedAt = Date()
        activeRunRebuiltShaders = forceShaderRebuildTrailer
        stopping = false
        stoppedByPlayer = false
        archiveGeneration &+= 1
        buildingGame = true
        beginOperation(.building, game: self.gameName, titleID: self.gameTitleID, destination: .target)
        running = true
        done = false
        doneNote = ""
        stages = []
        resetOverallProgress()
        seedBuildPlan(fastRefresh: true)
        log.clear()
        staleShadersMessageKey = nil
        failure = nil
        installedOn = ""
        installedAppPath = ""
        shellUpdatedOnDevice = false
        exportedIPAPath = ""
        clearSeparateRomfsState()
        if !deferShellPackaging {
            needsReplaceOldImgReminder = false
            updatedImgPath = ""
        }
        send = .idle
        lastRunWasFastRefresh = true
        let romfsModeSupported = RepoLayout.supportsRomfsMode(repo.path)
        let useSeparateRomfs = !isMac && exportsOneGame
            && (separateRomfs ?? queuedSeparateRomfs ?? false)
            && romfsModeSupported
        activeSeparateRomfsBuild = useSeparateRomfs
        let effectiveAutoFetchCheats = autoFetchCheats ?? queuedAutoFetchCheats ?? self.autoFetchCheats
        installRecovery.lastFastRefresh = FastRefreshRequest(
            titleID: tid,
            targetName: targetName,
            outDir: outDir,
            gameName: gameName,
            existingMacAppPath: existingMacAppPath,
            externalImgPath: externalImgPath,
            cheatsDir: cheatsDir,
            autoFetchCheats: effectiveAutoFetchCheats,
            knownArchivePath: knownArchivePath,
            forceShaderRebuildTrailer: forceShaderRebuildTrailer,
            separateRomfs: useSeparateRomfs
        )
        activeBuildUpstream = .nxnative
        mngRun = false
        s2armRun = false
        s2armEventsPath = ""
        nxkitRun = false
        nxkitFeedback = nil

        if let message = preflightSpaceProblem() {
            doneNote = message
            done = false
            running = false
            clearFastRefreshContext()
            return
        }

        let engine = EngineLayout.root(repo.path)
        var args = [
            engine + "/" + RepoLayout.buildScript,
            "--from-seed",
            "--title-id", tid,
            "--seed-cache-dir", seedRoot,
            "--work-dir", workDir,
            "--progress", "json"
        ]

        let nxnativeExistingApp: String = {
            let candidate = existingMacAppPath ?? macAppPath
            guard !candidate.isEmpty,
                  let bundle = try? MacGameBundle.read(URL(fileURLWithPath: candidate)),
                  bundle.upstream == .nxnative else { return "" }
            return candidate
        }()
        let macOutput = isMac
            ? MacAppOutput(workDir: URL(fileURLWithPath: workDir), key: tid, titleID: tid, upstream: .nxnative, preferred: nxnativeExistingApp,
                           outputDirectory: URL(fileURLWithPath: resolvedOutDir))
            : nil
        oneGameIPAPath = ""

        var tempEnvURL: URL?
        if !isMac {
            let envURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("nspb-env-\(UUID().uuidString).txt")
            do {
                try GameMenuText.envFile(bcOnCPU: bcOnCPU, t).write(to: envURL, atomically: true, encoding: .utf8)
                tempEnvURL = envURL
                args += ["--env-file", envURL.path]
                if bcOnCPU { say(t("msg.bcOn")) }
            } catch {
                say(String(format: t("msg.bcEnvFailed"), error.localizedDescription))
            }
        }
        if exportsOneGame {
            oneGameIPAPath = OneGameIPA.path(folder: resolvedOutDir, titleID: tid, upstream: .nxnative)
            args += OneGameIPA.arguments(
                ipa: oneGameIPAPath,
                separateRomfs: useSeparateRomfs,
                includeRomfsFlag: romfsModeSupported
            )
            if !useSeparateRomfs {
                var oneGameRomfs: [String] = []
                var seenOneGameRomfs = Set<String>()
                func addOneGameRomfs(_ path: String) {
                    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
                    let key = BuildSeedCache.canonicalFileIdentityKey(atPath: path)
                    guard seenOneGameRomfs.insert(key).inserted else { return }
                    oneGameRomfs.append(path)
                }
                if !nxnativeExistingApp.isEmpty, let img = MacGameBundle.romfsImagePath(inApp: nxnativeExistingApp) {
                    addOneGameRomfs(img)
                }
                for img in RomFSArchive.reusableImages(
                    root: resolvedOutDir,
                    key: tid,
                    workDir: workDir,
                    macAppPath: nxnativeExistingApp.isEmpty ? nil : nxnativeExistingApp
                ) {
                    addOneGameRomfs(img)
                }
                addOneGameRomfs(OneGameIPA.separateRomfsImagePath(forIPA: oneGameIPAPath))
                if let extImg = validExternalImg {
                    addOneGameRomfs(extImg)
                }
                if RepoLayout.supportsRomfsFrom(repo.path) {
                    for img in oneGameRomfs {
                        args += ["--romfs-from", img]
                    }
                }
            }
        } else if isMac, let macOutput {
            macAppPath = ""
            args += ["--platform", "mac-app", "-o", macOutput.builderURL.path]
            if shouldPassSeenShaders(forTitleID: tid) {
                args += ["--seen-shaders"]
                say(t("msg.seenShadersOn"))
            }
            if RepoLayout.supportsFallbackIcon(repo.path) { args += macFallbackIconArguments(tid) }

            var romfsCandidates: [String] = []
            var seenRomfs = Set<String>()
            func addRomfs(_ path: String) {
                guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
                let key = BuildSeedCache.canonicalFileIdentityKey(atPath: path)
                guard seenRomfs.insert(key).inserted else { return }
                romfsCandidates.append(path)
            }
            let prefillApp = !nxnativeExistingApp.isEmpty ? nxnativeExistingApp : (FileManager.default.fileExists(atPath: macOutput.builderURL.path) ? macOutput.builderURL.path : nil)
            if let existingApp = prefillApp, let img = MacGameBundle.romfsImagePath(inApp: existingApp) {
                addRomfs(img)
            }
            for img in RomFSArchive.reusableImages(
                root: resolvedOutDir,
                key: tid,
                workDir: workDir,
                macAppPath: nxnativeExistingApp.isEmpty ? nil : nxnativeExistingApp
            ) {
                addRomfs(img)
            }
            if let extImg = validExternalImg {
                addRomfs(extImg)
            }
            for img in romfsCandidates {
                args += ["--romfs-from", img]
            }
        } else {
            args += ShellInstall.buildArguments(workDir: workDir, team: exportsShell ? "" : devices.signingTeam)
        }
        let fetchCheatsEnabled = effectiveAutoFetchCheats && RepoLayout.supportsFetchCheats(repo.path)
        if fetchCheatsEnabled {
            args += ["--fetch-cheats"]
            say(t("msg.fetchCheatsOn"))
        }
        if (fetchCheatsEnabled || !isMac),
           RepoLayout.supportsCheatDir(repo.path),
           let activeCheatsDir = RepoLayout.cheatsDirForBuild(
               titleID: tid,
               explicit: cheatsDir,
               autoFetchCheats: fetchCheatsEnabled,
               home: self.home
           ) {
            args += ["--cheat-dir", activeCheatsDir]
        }
        if !isMac, shouldPassIOSSeenShaders(forTitleID: tid, requested: queuedIOSSeenShaders) {
            args += ["--seen-shaders"]
            say(t("msg.iosSeenShadersOn"))
        }

        let repoPath = repo.path
        let prefillMacAppPath = nxnativeExistingApp.isEmpty ? nil : nxnativeExistingApp
        let initialInspection = BuildSeedCache.inspect(titleID: tid, seedRoot: seedRoot, repoPath: repoPath)
        let initialPrecheck = RefreshPrecheck.evaluate(
            titleID: tid,
            hasMacBuild: isMac,
            macAppPath: nxnativeExistingApp,
            hasIOSBuild: !isMac,
            hasReadableSourceInputs: false,
            outDir: resolvedOutDir,
            gameName: gameName,
            seedRoot: seedRoot,
            repoPath: repoPath,
            externalIOSImgPath: validExternalImg
        )
        let adoptTool = engine + "/" + RepoLayout.buildSeedTool
        let needsAdopt = !initialInspection.isUsable
            && FileManager.default.fileExists(atPath: adoptTool)
            && FileManager.default.fileExists(atPath: workDir)

        let syncCandidates = needsAdopt
            ? []
            : BuildSeedCache.prefillCandidates(
                titleID: tid,
                outDir: resolvedOutDir,
                gameName: gameName,
                macAppPath: prefillMacAppPath,
                workDir: workDir,
                archivePath: knownArchivePath
            )
        let driveFolder = devices.driveFolder
        let needsDriveScan = !isMac
            && validExternalImg == nil
            && syncCandidates.isEmpty
            && initialPrecheck.needsShaderRebuildIOS
            && !driveFolder.isEmpty
        let localAOCDir = SeedAOCFinder.collectLocalAOCDirectory(
            titleID: tid,
            outDir: resolvedOutDir,
            gameName: gameName,
            macAppPath: prefillMacAppPath,
            oneGameIPAPath: oneGameIPAPath.isEmpty ? nil : oneGameIPAPath,
            knownArchivePath: knownArchivePath,
            workDir: workDir
        )
        let existingIPACandidates = localAOCDir == nil
            ? SeedAOCFinder.existingIPACandidates(
                titleID: tid,
                outDir: resolvedOutDir,
                oneGameIPAPath: oneGameIPAPath.isEmpty ? nil : oneGameIPAPath
            )
            : []
        let needsIPAExtractAOC = localAOCDir == nil
            && !existingIPACandidates.isEmpty
            && (initialInspection.hasAOC || needsAdopt || !isMac || exportsOneGame)

        if !needsAdopt && !needsDriveScan && !needsIPAExtractAOC {
            if localAOCDir == nil && initialInspection.hasAOC {
                if let tempEnvURL { try? FileManager.default.removeItem(at: tempEnvURL) }
                clearFastRefreshContext()
                clearSeparateRomfsState()
                fail(t("msg.fastRefreshMissingAoc"))
                return
            }
        }

        if needsAdopt || needsDriveScan || needsIPAExtractAOC {
            let runner = self.runner
            let adoptEnv = ["PATH": BuildCommands.toolPath(python: py), "HOME": self.home]
                .merging(BundledTools.environment(for: py)) { $1 }
                .merging(seedEnvironment) { $1 }
            let prepGeneration = archiveGeneration
            let immutableBaseArgs = args
            let immutableEnvURL = tempEnvURL
            let immutableOneGameIPA = oneGameIPAPath
            effectiveWorkDir = workDir
            installPhaseActive = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var inspection = initialInspection
                if needsAdopt {
                    var adoptArgs = [adoptTool, "adopt", "--seed-cache-dir", seedRoot, "--title-id", tid, "--work-dir", workDir]
                    if !nxnativeExistingApp.isEmpty, FileManager.default.fileExists(atPath: nxnativeExistingApp) {
                        adoptArgs += ["--app-path", nxnativeExistingApp]
                    }
                    let adoptCandidates = BuildSeedCache.prefillCandidates(
                        titleID: tid,
                        outDir: resolvedOutDir,
                        gameName: gameName,
                        macAppPath: prefillMacAppPath,
                        workDir: workDir,
                        archivePath: knownArchivePath
                    )
                    let imgCandidate = adoptCandidates.first {
                        $0.lowercased().hasSuffix(".img") && !$0.contains(".app") && RomFSArchive.isValidPrimaryRomFSImage(atPath: $0)
                    }
                        ?? validExternalImg
                        ?? (resolvedOutDir + "/games/" + tid + "/romfs.img")
                    if FileManager.default.fileExists(atPath: imgCandidate),
                       RomFSArchive.isValidPrimaryRomFSImage(atPath: imgCandidate) {
                        adoptArgs += ["--img-path", imgCandidate]
                    }
                    _ = runner.runCaptured([py] + adoptArgs, env: adoptEnv) { _ in }
                    inspection = BuildSeedCache.inspect(titleID: tid, seedRoot: seedRoot, repoPath: repoPath)
                }

                let finalCandidates = needsAdopt
                    ? BuildSeedCache.prefillCandidates(
                        titleID: tid,
                        outDir: resolvedOutDir,
                        gameName: gameName,
                        macAppPath: prefillMacAppPath,
                        workDir: workDir,
                        archivePath: knownArchivePath
                    )
                    : syncCandidates

                let currentPrecheck = needsAdopt
                    ? RefreshPrecheck.evaluate(
                        titleID: tid,
                        hasMacBuild: isMac,
                        macAppPath: nxnativeExistingApp,
                        hasIOSBuild: !isMac,
                        hasReadableSourceInputs: false,
                        outDir: resolvedOutDir,
                        gameName: gameName,
                        seedRoot: seedRoot,
                        repoPath: repoPath,
                        externalIOSImgPath: validExternalImg
                    )
                    : initialPrecheck

                var matchedDriveImg: String?
                if !isMac,
                   validExternalImg == nil,
                   finalCandidates.isEmpty,
                   currentPrecheck.needsShaderRebuildIOS,
                   !driveFolder.isEmpty {
                    matchedDriveImg = RomfsImageIdentity.scanExternalDriveForMatchingImage(
                        driveFolder: driveFolder,
                        titleID: tid,
                        expectedIdentity: inspection.record?.romfsIdentity
                    )
                }

                var effectiveAOCDir = localAOCDir ?? SeedAOCFinder.collectLocalAOCDirectory(
                    titleID: tid,
                    outDir: resolvedOutDir,
                    gameName: gameName,
                    macAppPath: prefillMacAppPath,
                    oneGameIPAPath: immutableOneGameIPA.isEmpty ? nil : immutableOneGameIPA,
                    knownArchivePath: knownArchivePath,
                    workDir: workDir
                )
                var tempAOCDir: String?
                if effectiveAOCDir == nil && !existingIPACandidates.isEmpty {
                    let stageDir = workDir + "/tmp/ipa-aoc-" + UUID().uuidString.prefix(8)
                    if let extracted = SeedAOCFinder.extractAOCFromExistingIPAs(
                        ipaPaths: existingIPACandidates,
                        stageDir: stageDir,
                        pythonPath: py,
                        workDir: workDir
                    ) {
                        effectiveAOCDir = extracted
                        tempAOCDir = stageDir
                    }
                }

                hop {
                    guard let self else {
                        if let immutableEnvURL { try? FileManager.default.removeItem(at: immutableEnvURL) }
                        if let tempAOCDir { try? FileManager.default.removeItem(atPath: tempAOCDir) }
                        return
                    }
                    guard self.archiveGeneration == prepGeneration else {
                        if let immutableEnvURL { try? FileManager.default.removeItem(at: immutableEnvURL) }
                        if let tempAOCDir { try? FileManager.default.removeItem(atPath: tempAOCDir) }
                        return
                    }
                    self.installPhaseActive = false
                    if self.stopping {
                        if let immutableEnvURL { try? FileManager.default.removeItem(at: immutableEnvURL) }
                        if let tempAOCDir { try? FileManager.default.removeItem(atPath: tempAOCDir) }
                        self.clearFastRefreshContext()
                        self.clearSeparateRomfsState()
                        self.stopping = false
                        self.running = false
                        self.resetProgress()
                        self.doneNote = self.t("msg.stopped")
                        self.cleanupStaging()
                        return
                    }
                    if effectiveAOCDir == nil && inspection.hasAOC {
                        if let immutableEnvURL { try? FileManager.default.removeItem(at: immutableEnvURL) }
                        if let tempAOCDir { try? FileManager.default.removeItem(atPath: tempAOCDir) }
                        self.clearFastRefreshContext()
                        self.clearSeparateRomfsState()
                        self.fail(self.t("msg.fastRefreshMissingAoc"))
                        return
                    }
                    var launchArgs = immutableBaseArgs
                    if let effectiveAOCDir {
                        launchArgs += ["--aoc-dir", effectiveAOCDir]
                    }
                    var seenPrefill = Set<String>()
                    func appendPrefill(_ path: String) {
                        guard !path.isEmpty else { return }
                        let key = BuildSeedCache.canonicalFileIdentityKey(atPath: path)
                        guard seenPrefill.insert(key).inserted else { return }
                        launchArgs += ["--prefill-msl", path]
                    }
                    for cand in finalCandidates {
                        appendPrefill(cand)
                    }
                    if !isMac {
                        if let extImg = validExternalImg {
                            self.fastRefreshExternalImgPath = extImg
                            appendPrefill(extImg)
                        } else if let driveImg = matchedDriveImg {
                            self.fastRefreshExternalImgPath = driveImg
                            appendPrefill(driveImg)
                            self.say(String(format: self.t("imgGuide.driveReused"), (driveImg as NSString).lastPathComponent))
                        }
                    }
                    self.launchFastRefreshProcess(
                        py: py,
                        args: launchArgs,
                        engine: engine,
                        workDir: workDir,
                        macOutput: macOutput,
                        tempEnvURL: immutableEnvURL,
                        tempCleanupDirs: tempAOCDir.map { [$0] } ?? []
                    )
                }
            }
            return
        }

        if let localAOCDir {
            args += ["--aoc-dir", localAOCDir]
        }

        var seenSyncPrefill = Set<String>()
        func appendSyncPrefill(_ path: String) {
            guard !path.isEmpty else { return }
            let key = BuildSeedCache.canonicalFileIdentityKey(atPath: path)
            guard seenSyncPrefill.insert(key).inserted else { return }
            args += ["--prefill-msl", path]
        }
        for cand in syncCandidates {
            appendSyncPrefill(cand)
        }
        if !isMac, let extImg = validExternalImg {
            fastRefreshExternalImgPath = extImg
            appendSyncPrefill(extImg)
            if initialInspection.record?.romfsIdentity?.isEmpty != false,
               RepoLayout.supportsRomfsFrom(repoPath) {
                args += ["--romfs-from", extImg]
            }
        }

        launchFastRefreshProcess(
            py: py,
            args: args,
            engine: engine,
            workDir: workDir,
            macOutput: macOutput,
            tempEnvURL: tempEnvURL,
            tempCleanupDirs: []
        )
    }

    private func launchFastRefreshProcess(
        py: String,
        args: [String],
        engine: String,
        workDir: String,
        macOutput: MacAppOutput?,
        tempEnvURL: URL?,
        tempCleanupDirs: [String] = []
    ) {
        effectiveWorkDir = workDir
        say(String(format: t("msg.running"), py) + " " + args.joined(separator: " "))
        lastBuildCommand = [py] + args

        var denv = toolEnvironment(python: py)
        if !oneGameIPAPath.isEmpty { denv.merge(OneGameIPA.environment(separateRomfs: activeSeparateRomfsBuild)) { $1 } }
        let launch = ProcessLaunch(executable: py, arguments: args, environment: denv, directory: engine, groupPython: py)
        let envCleanup = tempEnvURL
        let dirCleanups = tempCleanupDirs
        let utf8 = UTF8StreamDecoder.Locked()

        let onExit: @Sendable (Int32) -> Void = { [weak self] status in
            if let envCleanup { try? FileManager.default.removeItem(at: envCleanup) }
            for dir in dirCleanups { try? FileManager.default.removeItem(atPath: dir) }
            hop {
                guard let self else { return }
                let name = self.gameName
                let tail = utf8.finish()
                if !tail.isEmpty { self.ingest(tail) }
                self.flushLines()
                if status == 0, !self.stopping, let macOutput {
                    self.clearFastRefreshContext()
                    self.markAllDone()
                    self.finishMacApp(macOutput)
                    return
                }
                self.running = false
                if self.stopping {
                    self.clearFastRefreshContext()
                    self.stopping = false
                    self.resetProgress()
                    self.doneNote = self.t("msg.stopped")
                    self.cleanupStaging()
                    return
                }
                if status == 0 {
                    self.markAllDone()
                    if !self.oneGameIPAPath.isEmpty {
                        self.clearFastRefreshContext()
                        self.finishOneGameIPA()
                    } else {
                        let key = self.buildKey
                        let fw = ShellInstall.builtFramework(workDir: self.effectiveWorkDir)
                            ?? ShellInstall.frameworkPath(workDir: self.effectiveWorkDir, titleID: key)
                        let outTID = ShellInstall.titleID(ofFramework: fw)
                        self.packArchiveWithOutcome(workDir: self.effectiveWorkDir, titleID: outTID, isFastRefresh: true) { outcome in
                            if self.deferShellPackaging {
                                self.deferShellPackage(
                                    framework: fw, titleID: outTID, name: name, archive: outcome.archiveDir,
                                    didUpdateImg: outcome.didUpdateImg, updatedImgPath: outcome.primaryImgPath
                                )
                            } else if self.exportsFramework {
                                let exportNote = self.t("refreshDone.exportManualReason")
                                self.needsReplaceOldImgReminder = outcome.didUpdateImg
                                self.updatedImgPath = outcome.didUpdateImg ? outcome.primaryImgPath : ""
                                let imgStatus: QueueEntryImgStatus = outcome.didUpdateImg
                                    ? .manualReplace(imgPath: outcome.primaryImgPath, reason: exportNote)
                                    : .unchanged
                                self.queue?.updateImgStatus(entryID: self.activeQueuedEntryID, titleID: outTID, imgStatus: imgStatus)
                                self.exportFrameworkBundle(framework: fw, titleID: outTID, name: name)
                            } else if self.exportsShell {
                                let exportNote = self.t("refreshDone.exportManualReason")
                                self.needsReplaceOldImgReminder = outcome.didUpdateImg
                                self.updatedImgPath = outcome.didUpdateImg ? outcome.primaryImgPath : ""
                                let imgStatus: QueueEntryImgStatus = outcome.didUpdateImg
                                    ? .manualReplace(imgPath: outcome.primaryImgPath, reason: exportNote)
                                    : .unchanged
                                self.queue?.updateImgStatus(entryID: self.activeQueuedEntryID, titleID: outTID, imgStatus: imgStatus)
                                self.exportShell(framework: fw, titleID: outTID, name: name)
                            } else {
                                self.installShell(
                                    framework: fw, titleID: outTID, name: name, archive: outcome.archiveDir,
                                    didUpdateImg: outcome.didUpdateImg, updatedImgPath: outcome.primaryImgPath
                                )
                            }
                        }
                        self.clearFastRefreshContext()
                    }
                } else {
                    self.clearFastRefreshContext()
                    self.clearSeparateRomfsState()
                    if let i = self.stages.lastIndex(where: { $0.state == .running }) {
                        self.stages[i].state = .failed
                        self.stages[i].detail = String(format: self.t("msg.exitCode"), status)
                        self.noteFailure()
                    } else {
                        self.doneNote = String(format: self.t("msg.buildFailed"), status)
                        if let last = BuildProgress.lastMeaningfulLine(self.logTail) {
                            self.doneNote = String(format: self.t("msg.buildFailedReason"), last)
                        }
                        self.noteFailure()
                    }
                    self.cleanupStaging()
                }
            }
        }

        do {
            proc = try runner.start(launch, onOutput: { @Sendable [weak self] d in
                hop {
                    guard let self else { return }
                    let s = utf8.decode(d)
                    if !s.isEmpty { self.ingest(s) }
                }
            }, onExit: onExit)
        } catch {
            if let envCleanup { try? FileManager.default.removeItem(at: envCleanup) }
            for dir in dirCleanups { try? FileManager.default.removeItem(atPath: dir) }
            clearFastRefreshContext()
            fail(String(format: t("msg.launchFailed"), error.localizedDescription))
        }
    }
}
