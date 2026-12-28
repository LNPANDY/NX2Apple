import Foundation
import SwitchSaveSync

/// Pushes the redacted paired Switch manifest (no local IP/runtime cache) during Mac-to-iOS install/update
/// to `Documents/.nxsync-seed.json` via `xcrun devicectl device copy to --domain-type appDataContainer`.
/// - Never embeds private keys in `.app` bundles or `ShellExport` `.ipa` files.
/// - Never touches `Documents/games/`.
/// - Skips with zero commands when there are no devices or tombstones; logs failures redacted without breaking app installs.
package enum SwitchDeviceSeedSync {
    package enum SyncStatus: Equatable, Sendable {
        case skippedEmpty
        case synced(deviceCount: Int, tombstoneCount: Int)
        case failed(reason: String)
    }

    package static func defaultSwitchSyncRoot(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/NX2Apple/switch-sync", isDirectory: true)
    }

    /// Strictly limited to `Documents/.nxsync-seed.json` (never touches `Documents/games/`).
    package static func copySeedCommand(
        xcrun: String,
        device: String,
        bundleID: String,
        sourcePath: String
    ) -> [String] {
        [
            xcrun, "devicectl", "device", "copy", "to",
            "--device", device,
            "--source", sourcePath,
            "--destination", SwitchSyncedDeviceManifest.iosSeedRelativePath,
            "--domain-type", "appDataContainer",
            "--domain-identifier", bundleID,
        ]
    }

    /// Reads the local Switch registry, writes a redacted temp manifest (`0600`, deleted after copy), and pushes it to the iOS container.
    @discardableResult
    package static func syncToDeviceIfPresent(
        xcrun: String,
        device: String,
        bundleID: String,
        switchSyncRoot: URL,
        fileManager fm: FileManager = .default,
        runCommand: ([String]) -> Int32,
        log: (String) -> Void = { _ in }
    ) -> SyncStatus {
        guard !device.isEmpty, !bundleID.isEmpty else {
            return .skippedEmpty
        }
        let registryFile = switchSyncRoot.appendingPathComponent("registry.json", isDirectory: false)
        guard fm.fileExists(atPath: registryFile.path) else {
            return .skippedEmpty
        }
        guard let registry = try? SwitchDeviceRegistry(rootDirectory: switchSyncRoot, fileManager: fm) else {
            log("switch-seed: could not open Switch device registry\n")
            return .failed(reason: "Could not open Switch device registry")
        }
        let manifest = registry.exportSyncedManifest()
        guard !manifest.isEmpty else {
            return .skippedEmpty
        }

        let tempFile = fm.temporaryDirectory
            .appendingPathComponent("nx2apple-switch-seed-\(UUID().uuidString).json", isDirectory: false)
        defer { try? fm.removeItem(at: tempFile) }

        do {
            _ = try SwitchDeviceManifestSync.writeManifestFile(manifest, to: tempFile, fileManager: fm)
        } catch {
            let reason = "Could not stage Switch seed manifest: \(error.localizedDescription)"
            log("switch-seed: \(reason)\n")
            return .failed(reason: reason)
        }

        let cmd = copySeedCommand(
            xcrun: xcrun,
            device: device,
            bundleID: bundleID,
            sourcePath: tempFile.path
        )
        let status = runCommand(cmd)
        if status == 0 {
            log("switch-seed: synced \(manifest.devices.count) paired Switch console(s) to \(bundleID)\n")
            return .synced(deviceCount: manifest.devices.count, tombstoneCount: manifest.tombstones.count)
        } else {
            let why = "exit \(status)"
            log("switch-seed: skipped pushing Switch seed to \(bundleID) (\(why))\n")
            return .failed(reason: why)
        }
    }
}

extension ShellInstaller {
    /// Optional post-install step after installing/updating the shared iOS shell to seed paired Switch configs without local IPs.
    /// Runs only when the host explicitly passes `switchSyncRoot` so isolated tests never read the developer's registry.
    package func syncSwitchDeviceSeedIfPresent(bundleID: String) {
        guard let explicit = switchSyncRoot, !explicit.isEmpty else {
            return
        }
        let rootURL = URL(fileURLWithPath: explicit, isDirectory: true)
        _ = SwitchDeviceSeedSync.syncToDeviceIfPresent(
            xcrun: xcrun,
            device: device,
            bundleID: bundleID,
            switchSyncRoot: rootURL,
            runCommand: { cmd in
                let groupPython = python.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: python)
                    ? python : "/usr/bin/python3"
                let launch = ProcessLaunch(
                    executable: cmd[0], arguments: Array(cmd.dropFirst()),
                    environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home, "USER": NSUserName(), "LANG": "en_US.UTF-8"],
                    groupPython: ownGroup ? groupPython : nil
                )
                // The tool handles a file of credentials, so keep only its exit status.
                let result = runner.streamLines(launch, started: processStarted, line: { _ in })
                return result.started ? result.status : 127
            },
            log: log
        )
    }
}
