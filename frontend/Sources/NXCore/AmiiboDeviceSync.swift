import Foundation

/// Pushes local per-game Amiibo `.bin` files to paired iOS containers via `devicectl` (`DeviceControl`),
/// supporting both standalone per-game apps and the shared `DmShell` app container.
package enum AmiiboDeviceSync {
    package struct TargetApp: Equatable, Hashable, Sendable {
        package enum Kind: Equatable, Hashable, Sendable {
            case standalone
            case sharedShell
        }

        package let bundleID: String
        package let name: String
        package let kind: Kind

        package init(bundleID: String, name: String, kind: Kind) {
            self.bundleID = bundleID
            self.name = name
            self.kind = kind
        }

        /// Relative container directory where the iOS runtime expects Amiibo `.bin` files.
        package func destinationFolder(titleID: String) -> String {
            switch kind {
            case .standalone:
                return "Documents/amiibo"
            case .sharedShell:
                return "Documents/games/\(titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())/amiibo"
            }
        }

        /// Relative container destination path for one Amiibo `.bin` file.
        package func destinationPath(titleID: String, fileName: String) -> String {
            destinationFolder(titleID: titleID) + "/" + fileName
        }
    }

    package struct TargetFailure: Equatable, Sendable {
        package let bundleID: String
        package let reason: String

        package init(bundleID: String, reason: String) {
            self.bundleID = bundleID
            self.reason = reason
        }
    }

    package struct SyncOutcome: Equatable, Sendable {
        package let pushedFiles: Int
        package let targets: [TargetApp]
        package let failedTargets: [TargetFailure]

        package init(pushedFiles: Int, targets: [TargetApp], failedTargets: [TargetFailure] = []) {
            self.pushedFiles = pushedFiles
            self.targets = targets
            self.failedTargets = failedTargets
        }
    }

    package enum SyncError: Error, Equatable, LocalizedError {
        case noLocalFiles
        case noDevice
        case appListFailed(String)
        case noTargetApp
        case transferFailed(String)

        package var errorDescription: String? {
            switch self {
            case .noLocalFiles: return "No Amiibo .bin files to sync"
            case .noDevice: return "No connected iPhone found"
            case .appListFailed(let detail): return detail
            case .noTargetApp: return "Game app or shared NX2Apple shell is not installed on this device"
            case .transferFailed(let detail): return detail
            }
        }
    }

    /// Matches target iOS app containers for `titleID`:
    /// 1. Standalone app (`org.nxnative.<tid_lower>` or `org.nxnative.<tid_lower>.*`) -> `Documents/amiibo/<file>.bin`
    /// 2. Shared shell (`org.nxnative.shell` / `org.nxnative.shell.*` or valid `extraShellBundleIDs`) -> `Documents/games/<TITLE_ID>/amiibo/<file>.bin`
    /// When both are installed on the device, both targets are returned (standalone first, then shared shell).
    package static func matchTargets(
        in apps: [InstalledApp],
        titleID: String,
        extraShellBundleIDs: [String] = []
    ) -> [TargetApp] {
        let tidLower = titleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let standaloneExact = "org.nxnative.\(tidLower)"
        let standalonePrefix = standaloneExact + "."
        let shellPrefix = ShellInstall.shellBundlePrefix.lowercased()
        let customShells = extraShellBundleIDs.map(ShellInstall.normalizeCustomBundleID).filter(ShellInstall.isValidBundleID)

        var standalone: [TargetApp] = []
        var shared: [TargetApp] = []
        var seen = Set<String>()

        for app in apps {
            let lower = app.bundle.lowercased()
            if !tidLower.isEmpty, (lower == standaloneExact || lower.hasPrefix(standalonePrefix)) {
                if seen.insert(app.bundle).inserted {
                    standalone.append(TargetApp(bundleID: app.bundle, name: app.name, kind: .standalone))
                }
            } else if lower == shellPrefix
                        || lower.hasPrefix(shellPrefix + ".")
                        || customShells.contains(where: { ShellInstall.bundleMatchesPrefix(app.bundle, prefix: $0) }) {
                if seen.insert(app.bundle).inserted {
                    shared.append(TargetApp(bundleID: app.bundle, name: app.name, kind: .sharedShell))
                }
            }
        }

        standalone.sort { $0.bundleID < $1.bundleID }
        shared.sort { $0.bundleID < $1.bundleID }
        return standalone + shared
    }

    /// `devicectl` argument vector for copying one `.bin` file into an app container without wiping siblings.
    package static func copyFileCommand(
        device: String,
        bundleID: String,
        sourcePath: String,
        destinationPath: String
    ) -> [String] {
        [
            "device", "copy", "to",
            "--device", device,
            "--source", sourcePath,
            "--destination", destinationPath,
            "--domain-type", "appDataContainer",
            "--domain-identifier", bundleID,
        ]
    }

    /// Queries the device for matching game/shell containers and pushes every valid local Amiibo `.bin` file.
    package static func pushToDevice(
        files: AmiiboFiles,
        device: String,
        devicectl: DeviceControl,
        extraShellBundleIDs: [String] = [],
        scratch: URL = FileManager.default.temporaryDirectory,
        onProgress: ((Int, Int) -> Void)? = nil
    ) throws -> SyncOutcome {
        let trimmedDevice = device.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDevice.isEmpty else { throw SyncError.noDevice }

        let local = files.listLocal()
        guard !local.isEmpty else { throw SyncError.noLocalFiles }

        let listingJSON = scratch.appendingPathComponent("nxnative-amiibo-apps-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: listingJSON) }
        let listResult = devicectl.run(InstalledApps.listArguments(device: trimmedDevice, json: listingJSON.path))
        guard listResult.ok,
              let data = try? Data(contentsOf: listingJSON),
              let apps = InstalledApps.parse(data) else {
            throw SyncError.appListFailed(lastNonEmptyLine(listResult.output, fallback: "devicectl"))
        }

        let targets = matchTargets(in: apps, titleID: files.titleID, extraShellBundleIDs: extraShellBundleIDs)
        guard !targets.isEmpty else { throw SyncError.noTargetApp }

        let totalSteps = targets.count * local.count
        var completedSteps = 0
        var succeededTargets: [TargetApp] = []
        var failedTargets: [TargetFailure] = []

        for target in targets {
            var targetOK = true
            var targetError = ""
            for item in local {
                let dest = target.destinationPath(titleID: files.titleID, fileName: item.fileName)
                let cmd = copyFileCommand(
                    device: trimmedDevice,
                    bundleID: target.bundleID,
                    sourcePath: item.url.path,
                    destinationPath: dest
                )
                let copyResult = devicectl.run(cmd)
                completedSteps += 1
                onProgress?(completedSteps, totalSteps)
                if !copyResult.ok {
                    targetOK = false
                    targetError = lastNonEmptyLine(copyResult.output, fallback: "devicectl copy failed")
                    break
                }
            }
            if targetOK {
                succeededTargets.append(target)
            } else {
                failedTargets.append(TargetFailure(bundleID: target.bundleID, reason: targetError))
            }
        }

        if succeededTargets.isEmpty {
            let reason = failedTargets.first?.reason ?? "devicectl copy failed"
            throw SyncError.transferFailed(reason)
        }
        return SyncOutcome(pushedFiles: local.count, targets: succeededTargets, failedTargets: failedTargets)
    }

    private static func lastNonEmptyLine(_ output: String, fallback: String) -> String {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.last ?? fallback
    }
}

extension ShellInstaller {
    /// Best-effort post-install hook: if the game already has local Amiibo `.bin` files in
    /// `<home>/Library/Application Support/nxnative/<TITLE_ID>/amiibo/`, pushes them into the installed
    /// shared-shell container. Failures are logged only and never fail the main install or data sync.
    func syncLocalAmiiboIfPresent(titleID: String, bundleID: String) {
        let trimmedTID = titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmedTID.isEmpty, !bundleID.isEmpty, !device.isEmpty else { return }
        let support = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let files = AmiiboFiles(titleID: trimmedTID, support: support)
        let local = files.listLocal()
        guard !local.isEmpty else { return }

        let target = AmiiboDeviceSync.TargetApp(bundleID: bundleID, name: "", kind: .sharedShell)
        var synced = 0
        for item in local {
            let dest = target.destinationPath(titleID: trimmedTID, fileName: item.fileName)
            let cmd = [xcrun, "devicectl"] + AmiiboDeviceSync.copyFileCommand(
                device: device,
                bundleID: bundleID,
                sourcePath: item.url.path,
                destinationPath: dest
            )
            let r = run(cmd, env: nil, label: "amiibo", step: { _ in nil })
            if r.status == 0 {
                synced += 1
            } else {
                let why = r.lastError ?? "exit \(r.status)"
                log("amiibo: skipped \(item.fileName) for \(trimmedTID) (\(why))\n")
            }
        }
        if synced > 0 {
            log("amiibo: synced \(synced)/\(local.count) .bin file(s) for \(trimmedTID) into \(bundleID)\n")
        }
    }
}
