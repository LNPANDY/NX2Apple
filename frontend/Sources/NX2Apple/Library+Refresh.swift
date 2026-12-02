import Foundation
import NXCore

extension GameLibrary {
    /// Merges newly discovered source paths into an existing library entry, replacing dead paths on mounted volumes.
    func reconcileSourceInputs(existing: inout LibraryGame, with source: LibraryGame, volumes: String = "/Volumes") {
        func isDeadOnMounted(_ path: String) -> Bool {
            !path.isEmpty && !Self.onUnmountedVolume(path, volumes: volumes) && !FileManager.default.fileExists(atPath: path)
        }

        let liveBase = (existing.inputs["base"] ?? []).filter { !isDeadOnMounted($0) }
        if liveBase.isEmpty {
            existing.inputs = source.inputs
            if !source.sourceFolder.isEmpty {
                existing.sourceFolder = source.sourceFolder
            } else if isDeadOnMounted(existing.sourceFolder) {
                existing.sourceFolder = ""
            }
            if !source.outputDirectory.isEmpty {
                existing.outputDirectory = source.outputDirectory
            } else if isDeadOnMounted(existing.outputDirectory) {
                existing.outputDirectory = ""
            }
        } else {
            existing.inputs["base"] = liveBase
            for slot in ["update", "dlc", "keys", GameLibrary.folderInput] {
                let live = (existing.inputs[slot] ?? []).filter { !isDeadOnMounted($0) }
                existing.inputs[slot] = live.isEmpty ? (source.inputs[slot] ?? []) : live
            }
            let existingReal = URL(fileURLWithPath: existing.sourceFolder).resolvingSymlinksInPath().path
            let sourceReal = URL(fileURLWithPath: source.sourceFolder).resolvingSymlinksInPath().path
            if existing.sourceFolder.isEmpty
                || isDeadOnMounted(existing.sourceFolder)
                || (!source.sourceFolder.isEmpty && existingReal.hasPrefix(sourceReal + "/")) {
                existing.sourceFolder = source.sourceFolder
            }
        }

        if existing.name != source.name, LibraryGame.needsBetterName(existing) {
            existing.name = source.name
        }
    }

    /// Removes dead source paths on mounted volumes after a scan and drops unbuilt entries whose files in scanned roots were deleted.
    @discardableResult
    func pruneStaleSources(
        scannedRoots: [URL],
        prePrunedPathsByGameID: [UUID: [String]] = [:],
        volumes: String = "/Volumes"
    ) -> Bool {
        let fm = FileManager.default
        func isDeadOnMounted(_ path: String) -> Bool {
            !path.isEmpty && !Self.onUnmountedVolume(path, volumes: volumes) && !fm.fileExists(atPath: path)
        }

        var changed = false
        var removedIDs: [(id: UUID, titleID: String)] = []
        var kept: [LibraryGame] = []
        kept.reserveCapacity(games.count)

        for var game in games {
            var trackedPaths = prePrunedPathsByGameID[game.id] ?? []
            for slot in ["base", "update", "dlc", "keys", GameLibrary.folderInput] {
                if let list = game.inputs[slot] {
                    trackedPaths.append(contentsOf: list)
                    let live = list.filter { !isDeadOnMounted($0) }
                    if live != list {
                        game.inputs[slot] = live
                        changed = true
                    }
                }
            }
            if !game.sourceFolder.isEmpty {
                trackedPaths.append(game.sourceFolder)
                if isDeadOnMounted(game.sourceFolder) {
                    game.sourceFolder = ""
                    changed = true
                }
            }

            let hasBuildArtifact = !game.appPath.isEmpty
                || !game.macBuilds.isEmpty
                || !game.ipaPath.isEmpty
                || !game.ipaBuilds.isEmpty
                || !game.iosAppPath.isEmpty
                || game.hasShellFramework
                || game.installedViaShellReceipt
                || game.shellIPAExists
            let hasSourceInput = !(game.inputs["base"] ?? []).isEmpty
                || !(game.inputs[GameLibrary.folderInput] ?? []).isEmpty
            if !hasSourceInput && !game.sourceFolder.isEmpty {
                game.sourceFolder = ""
                changed = true
            }
            let hadFilesInScannedRoots = trackedPaths.contains { Self.isPath($0, insideAnyOf: scannedRoots) }

            if !hasBuildArtifact && !hasSourceInput && hadFilesInScannedRoots {
                removedIDs.append((game.id, game.titleID))
                changed = true
            } else {
                kept.append(game)
            }
        }

        if changed {
            games = kept
            for removed in removedIDs {
                if let preferenceDefaults {
                    DefaultBuildPreference.set(nil, titleID: removed.titleID, defaults: preferenceDefaults)
                }
                invalidateArtworkStates(for: removed.id)
                try? fm.removeItem(at: ArtworkStore.customDirectory(for: removed.id, in: artworkDirectory))
            }
            invalidateArtworkStates()
            save()
        }
        return changed
    }

    /// Runs automatic background rediscovery if no scan is running and enough time has passed since the last completed scan.
    func discoverIfStale(minInterval: TimeInterval = 3.0, now: Date = Date(), repo: String = RepoLayout.find()) {
        guard !scanning, shouldAutoRescan(), !LibraryRoots.scannable(folders).isEmpty else { return }
        if let lastScanCompletedAt, now.timeIntervalSince(lastScanCompletedAt) < minInterval { return }
        discover(repo: repo)
    }

    /// Starts FSEvents watching on all connected library roots so Finder additions, moves, and deletions refresh automatically.
    func enableFolderWatching(debounce: TimeInterval = 1.0, shouldRescan: @escaping () -> Bool = { true }) {
        shouldAutoRescan = shouldRescan
        autoRescanEnabled = true
        if folderWatcher == nil {
            folderWatcher = LibraryFolderWatcher(debounce: debounce) { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.autoRescanEnabled, self.shouldAutoRescan() else { return }
                    self.discover()
                }
            }
        }
        syncFolderWatcher()
    }

    /// Stops FSEvents watching on library folders.
    func stopFolderWatching() {
        autoRescanEnabled = false
        folderWatcher?.stop()
        folderWatcher = nil
    }

    /// Updates watched paths when library folders change.
    func syncFolderWatcher() {
        guard autoRescanEnabled, let folderWatcher else { return }
        folderWatcher.update(paths: LibraryRoots.scannable(folders))
    }

    /// Configures library folders and scanning indicator state for DesignGallery scenes without running disk scans or watchers.
    func setFoldersForGallery(_ paths: [String], scanning: Bool = false) {
        folders = paths
        self.scanning = scanning
    }

    static func title(for path: String, repo: String, titleID: String) -> String {
        if let text = try? String(contentsOfFile: EngineLayout.root(repo) + "/dm/games/" + titleID + "/game.tsv", encoding: .utf8),
           let row = text.split(separator: "\n").first(where: { $0.hasPrefix("name\t") }) {
            return String(row.dropFirst(5))
        }
        return LibraryGame.cleanedName(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
    }

    private static func isPath(_ path: String, insideAnyOf roots: [URL]) -> Bool {
        guard !path.isEmpty else { return false }
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let realPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        for root in roots {
            let rootCandidates = [root.standardizedFileURL.path, root.resolvingSymlinksInPath().path]
            for rootPath in rootCandidates where !rootPath.isEmpty {
                let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                if stdPath == rootPath || stdPath.hasPrefix(prefix) || realPath == rootPath || realPath.hasPrefix(prefix) {
                    return true
                }
            }
        }
        return false
    }
}
