import CryptoKit
import Foundation
import SwitchSaveSync

/// Overlay dependency check result on the Switch SD card (install missing only; never overwrite existing).
package struct SwitchOverlayPresence: Equatable, Sendable {
    package var hasOvlLoader: Bool
    package var hasUltrahand: Bool

    package init(hasOvlLoader: Bool, hasUltrahand: Bool) {
        self.hasOvlLoader = hasOvlLoader
        self.hasUltrahand = hasUltrahand
    }

    package var needsAnyInstall: Bool { !hasOvlLoader || !hasUltrahand }
}

/// Separates provisioning a brand-new Switch from updating an existing paired device (CR-01).
package enum SwitchDeployMode: Equatable, Sendable {
    /// Generates fresh identity/key for a new Switch; MTP refuses to overwrite an existing identity by default.
    case newDevice
    /// Updates an explicitly selected paired device (program files only by default unless `overwriteIdentityConfig == true`).
    case updateExisting(deviceID: String, overwriteIdentityConfig: Bool = false)
}

/// Single deployment entry mapping local file or memory bytes to an SD card destination path.
package struct SwitchDeployEntry: Equatable, Sendable {
    package var remotePath: String
    package var data: Data
    package var skipIfExists: Bool

    package init(remotePath: String, data: Data, skipIfExists: Bool = false) {
        self.remotePath = remotePath
        self.data = data
        self.skipIfExists = skipIfExists
    }
}

package struct SwitchDeployOptions: Equatable, Sendable {
    package var mode: SwitchDeployMode
    package var deviceID: String?
    package var deviceName: String
    package var linkKeyHex: String
    package var udpPort: UInt16
    package var tcpPort: UInt16
    package var sysmoduleNSP: URL
    package var toolboxJSON: URL
    package var overlayOVL: URL?
    package var installMissingUltrahand: Bool
    package var localUltrahandPackageRoot: URL?

    package init(
        mode: SwitchDeployMode = .newDevice,
        deviceID: String? = nil,
        deviceName: String,
        linkKeyHex: String,
        udpPort: UInt16 = NXSyncConstants.defaultUDPPort,
        tcpPort: UInt16 = NXSyncConstants.defaultTCPPort,
        sysmoduleNSP: URL,
        toolboxJSON: URL,
        overlayOVL: URL? = nil,
        installMissingUltrahand: Bool = false,
        localUltrahandPackageRoot: URL? = nil
    ) {
        self.mode = mode
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.linkKeyHex = linkKeyHex
        self.udpPort = udpPort
        self.tcpPort = tcpPort
        self.sysmoduleNSP = sysmoduleNSP
        self.toolboxJSON = toolboxJSON
        self.overlayOVL = overlayOVL
        self.installMissingUltrahand = installMissingUltrahand
        self.localUltrahandPackageRoot = localUltrahandPackageRoot
    }
}

package struct SwitchDeployReport: Equatable, Sendable {
    package var writtenPaths: [String]
    package var skippedPaths: [String]
    package var overlayPresence: SwitchOverlayPresence
    package var installedOvlLoader: Bool
    package var installedUltrahand: Bool
    package var missingUltrahandPackageHint: Bool

    package init(
        writtenPaths: [String],
        skippedPaths: [String],
        overlayPresence: SwitchOverlayPresence,
        installedOvlLoader: Bool,
        installedUltrahand: Bool,
        missingUltrahandPackageHint: Bool
    ) {
        self.writtenPaths = writtenPaths
        self.skippedPaths = skippedPaths
        self.overlayPresence = overlayPresence
        self.installedOvlLoader = installedOvlLoader
        self.installedUltrahand = installedUltrahand
        self.missingUltrahandPackageHint = missingUltrahandPackageHint
    }
}

package enum SwitchDeployFailure: Error, Equatable, Sendable {
    case invalidLinkKey
    case missingSysmoduleNSP(String)
    case mtpLibraryUnavailable(String)
    case mtpConnectionFailed(String)
    case mtpOperationFailed(String)
    case targetIdentityMismatch(expected: String, found: String)
    case targetAlreadyProvisioned(existingDeviceID: String?)
    case targetNotProvisioned(expected: String)
    case exportFailed(String)
}

/// One-click DBI MTP deployer and `.zip` fallback exporter.
package enum SwitchDeployer {
    package static let sysmoduleTitleID = "4200000000535359"
    package static let ovlLoaderPath = "/atmosphere/contents/420000000007E51A/exefs.nsp"
    package static let ovlLoaderBootFlagPath = "/atmosphere/contents/420000000007E51A/flags/boot2.flag"
    package static let ultrahandPath = "/switch/.overlays/ovlmenu.ovl"

    package static let sysmoduleRemoteNSP = "/atmosphere/contents/\(sysmoduleTitleID)/exefs.nsp"
    package static let sysmoduleRemoteToolbox = "/atmosphere/contents/\(sysmoduleTitleID)/toolbox.json"
    package static let sysmoduleRemoteBootFlag = "/atmosphere/contents/\(sysmoduleTitleID)/flags/boot2.flag"
    package static let overlayRemoteOVL = "/switch/.overlays/nxsync.ovl"
    package static let configRemoteKey = "/config/nxsync/link.key"
    package static let configRemoteDeviceID = "/config/nxsync/device_id"
    package static let configRemoteJSON = "/config/nxsync/config.json"

    /// Generates a random 16-char lowercase hex `device_id` for a newly paired Switch (CR-01).
    package static func generateRandomDeviceID() -> String {
        LinkAuth.lowerHex(from: LinkAuth.randomBytes(count: 8))
    }

    /// Validates that an `.ovl` contains an `NRO0` header plus trailing `ASET` and `NACP` metadata required by Ultrahand/Tesla.
    package static func hasEmbeddedOverlayNACP(_ data: Data) -> Bool {
        guard data.count >= 0x20 else { return false }
        guard Array(data[0x10..<0x14]) == Array("NRO0".utf8) else { return false }
        let nroSize = Int(data[0x18])
            | (Int(data[0x19]) << 8)
            | (Int(data[0x1A]) << 16)
            | (Int(data[0x1B]) << 24)
        guard nroSize > 0, data.count >= nroSize + 0x38 else { return false }
        guard Array(data[nroSize..<(nroSize + 4)]) == Array("ASET".utf8) else { return false }
        let nacpSizeOffset = nroSize + 32
        var nacpSize: UInt64 = 0
        for i in 0..<8 {
            nacpSize |= UInt64(data[nacpSizeOffset + i]) << (i * 8)
        }
        return nacpSize >= 0x4000 && UInt64(data.count - nroSize) >= nacpSize
    }

    /// Locates `switch-sync/sysmodule/exefs.nsp`, `toolbox.json`, and optional `nxsync.ovl` (repo checkout first, then app bundle resources).
    package static func locateLocalArtifacts(repoPath: String, fm: FileManager = .default) -> (nsp: URL, toolbox: URL, ovl: URL?)? {
        var candidates: [URL] = []
        if !repoPath.isEmpty {
            candidates.append(URL(fileURLWithPath: repoPath, isDirectory: true).appendingPathComponent("switch-sync", isDirectory: true))
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("switch-sync", isDirectory: true))
        }
        for base in candidates {
            let nsp = base.appendingPathComponent("sysmodule/exefs.nsp")
            let toolbox = base.appendingPathComponent("sysmodule/toolbox.json")
            if fm.fileExists(atPath: nsp.path), fm.fileExists(atPath: toolbox.path) {
                let ovl = base.appendingPathComponent("overlay/nxsync.ovl")
                return (nsp, toolbox, fm.fileExists(atPath: ovl.path) ? ovl : nil)
            }
        }
        return nil
    }

    package static func makeConfigJSON(
        deviceID: String? = nil,
        deviceName: String,
        linkKeyHex: String,
        udpPort: UInt16,
        tcpPort: UInt16
    ) -> Data {
        var obj: [String: Any] = [
            "device_name": deviceName,
            "udp_port": Int(udpPort),
            "tcp_port": Int(tcpPort),
            "link_key": linkKeyHex.lowercased(),
        ]
        if let cleanID = deviceID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           cleanID.count == 16, DMSyncArchive.isLowerHexString(cleanID) {
            obj["device_id"] = cleanID
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            return data
        }
        return Data("{\"udp_port\":\(udpPort),\"tcp_port\":\(tcpPort),\"link_key\":\"\(linkKeyHex.lowercased())\"}\n".utf8)
    }

    /// Builds the deployment manifest (excluding existing skipped overlay deps) and enforces CR-01 identity protection.
    package static func buildCoreEntries(
        options: SwitchDeployOptions,
        forZipExport: Bool = false,
        fm: FileManager = .default
    ) throws -> [SwitchDeployEntry] {
        guard fm.fileExists(atPath: options.sysmoduleNSP.path) else {
            throw SwitchDeployFailure.missingSysmoduleNSP(options.sysmoduleNSP.path)
        }
        let nspData = try Data(contentsOf: options.sysmoduleNSP)
        // CR-21: Reject 0-byte local program files before connecting (only boot2.flag may be 0 bytes).
        guard !nspData.isEmpty else {
            throw SwitchDeployFailure.mtpOperationFailed("Local sysmodule exefs.nsp is empty (0 bytes); refusing deployment.")
        }
        let toolboxData: Data
        if fm.fileExists(atPath: options.toolboxJSON.path) {
            let loaded = try Data(contentsOf: options.toolboxJSON)
            guard !loaded.isEmpty else {
                throw SwitchDeployFailure.mtpOperationFailed("Local toolbox.json is empty (0 bytes); refusing deployment.")
            }
            toolboxData = loaded
        } else {
            toolboxData = Data("{\"name\":\"NXSaveSync\",\"tid\":\"\(sysmoduleTitleID)\",\"requires_reboot\":false}\n".utf8)
        }

        var entries: [SwitchDeployEntry] = [
            SwitchDeployEntry(remotePath: sysmoduleRemoteNSP, data: nspData),
            SwitchDeployEntry(remotePath: sysmoduleRemoteToolbox, data: toolboxData),
        ]
        // CR-25: Create boot2.flag by default only on new installs; in-place upgrades preserve the user's auto-start choice.
        if case .newDevice = options.mode {
            entries.append(SwitchDeployEntry(remotePath: sysmoduleRemoteBootFlag, data: Data()))
        }
        if let ovl = options.overlayOVL, fm.fileExists(atPath: ovl.path) {
            let ovlData = try Data(contentsOf: ovl)
            guard !ovlData.isEmpty else {
                throw SwitchDeployFailure.mtpOperationFailed("Local overlay nxsync.ovl is empty (0 bytes); refusing deployment.")
            }
            entries.append(SwitchDeployEntry(remotePath: overlayRemoteOVL, data: ovlData))
        }

        let includeIdentityFiles: Bool
        let identitySkipIfExists: Bool
        let effectiveDeviceID: String?

        switch options.mode {
        case .newDevice:
            guard LinkKey(hex: options.linkKeyHex) != nil else {
                throw SwitchDeployFailure.invalidLinkKey
            }
            includeIdentityFiles = true
            identitySkipIfExists = true // Preserve any existing identity on the target SD card by default
            effectiveDeviceID = options.deviceID

        case .updateExisting(let targetID, let overwriteIdentityConfig):
            if overwriteIdentityConfig {
                guard LinkKey(hex: options.linkKeyHex) != nil else {
                    throw SwitchDeployFailure.invalidLinkKey
                }
                includeIdentityFiles = true
                identitySkipIfExists = false
                effectiveDeviceID = targetID
            } else {
                // Update mode upgrades program binaries only and never writes identity/key/config files.
                includeIdentityFiles = false
                identitySkipIfExists = true
                effectiveDeviceID = targetID
            }
        }

        if includeIdentityFiles {
            let cleanKeyHex = options.linkKeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            entries.append(SwitchDeployEntry(
                remotePath: configRemoteKey,
                data: Data((cleanKeyHex + "\n").utf8),
                skipIfExists: identitySkipIfExists
            ))
            entries.append(SwitchDeployEntry(
                remotePath: configRemoteJSON,
                data: makeConfigJSON(
                    deviceID: effectiveDeviceID,
                    deviceName: options.deviceName,
                    linkKeyHex: cleanKeyHex,
                    udpPort: options.udpPort,
                    tcpPort: options.tcpPort
                ),
                skipIfExists: identitySkipIfExists
            ))
            if let cleanID = effectiveDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               cleanID.count == 16, DMSyncArchive.isLowerHexString(cleanID) {
                entries.append(SwitchDeployEntry(
                    remotePath: configRemoteDeviceID,
                    data: Data((cleanID + "\n").utf8),
                    skipIfExists: identitySkipIfExists
                ))
            }
        }

        return entries
    }

    private static let maxDeviceIDFileBytes: UInt64 = 64
    private static let maxLinkKeyFileBytes: UInt64 = 256
    private static let maxConfigJSONFileBytes: UInt64 = 8192

    private struct RemoteIdentityProbe {
        let hasDeviceIDFile: Bool
        let hasLinkKeyFile: Bool
        let hasConfigJSONFile: Bool
        let verifiedDeviceID: String?
        let configJSONObject: [String: Any]?
    }

    private static func isValidDeviceID(_ raw: String) -> Bool {
        raw.count == 16 && DMSyncArchive.isLowerHexString(raw)
    }

    /// Pure ASCII whitespace trim matching Switch `config.cpp` scalar-by-scalar (avoids merging `\r\n`).
    private static func trimASCIIWhitespace(_ raw: String) -> String {
        func isASCIIWhitespace(_ scalar: UnicodeScalar) -> Bool {
            switch scalar.value {
            case 0x20, 0x09, 0x0A, 0x0B, 0x0C, 0x0D:
                return true
            default:
                return false
            }
        }
        var view = raw.unicodeScalars[...]
        while let first = view.first, isASCIIWhitespace(first) {
            view = view.dropFirst()
        }
        while let last = view.last, isASCIIWhitespace(last) {
            view = view.dropLast()
        }
        return String(view)
    }

    /// CR-26: Remote identity probe strictly aligned with Switch `config.cpp`:
    /// - Enforces strict raw byte limits (`device_id` <= 64B, `config.json` <= 8192B).
    /// - If standalone `device_id` exists, it must parse as valid 16-hex or throw immediately without falling back to `config.json`.
    /// - Falls back to `config.json` only when standalone `device_id` is absent.
    private static func probeRemoteIdentity(transport: any SwitchMTPTransport) throws -> RemoteIdentityProbe {
        let hasDeviceIDFile = try transport.fileExists(remotePath: configRemoteDeviceID)
        let hasLinkKeyFile = try transport.fileExists(remotePath: configRemoteKey)
        let hasConfigJSONFile = try transport.fileExists(remotePath: configRemoteJSON)

        if hasDeviceIDFile {
            guard let rawData = try transport.readRemoteFileData(remotePath: configRemoteDeviceID, maxBytes: maxDeviceIDFileBytes) else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteDeviceID) exists but could not be read.")
            }
            guard let rawText = String(data: rawData, encoding: .utf8) else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteDeviceID) is not valid UTF-8.")
            }
            let trimmed = trimASCIIWhitespace(rawText).lowercased()
            guard isValidDeviceID(trimmed) else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteDeviceID) contains an invalid device_id; refusing to fall back to config.json.")
            }
            return RemoteIdentityProbe(
                hasDeviceIDFile: true,
                hasLinkKeyFile: hasLinkKeyFile,
                hasConfigJSONFile: hasConfigJSONFile,
                verifiedDeviceID: trimmed,
                configJSONObject: nil
            )
        }

        var verifiedID: String? = nil
        var parsedJSON: [String: Any]? = nil
        if hasConfigJSONFile {
            guard let rawData = try transport.readRemoteFileData(remotePath: configRemoteJSON, maxBytes: maxConfigJSONFileBytes),
                  let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteJSON) exists but could not be parsed.")
            }
            parsedJSON = obj
            if let rawID = obj["device_id"] as? String {
                let trimmed = trimASCIIWhitespace(rawID).lowercased()
                if isValidDeviceID(trimmed),
                   OpenMTPKalamTransport.hasUniqueTopLevelPlainJSONString(in: rawData, key: "device_id", expectedLowercaseTrimmed: trimmed) {
                    verifiedID = trimmed
                }
            }
        }

        return RemoteIdentityProbe(
            hasDeviceIDFile: false,
            hasLinkKeyFile: hasLinkKeyFile,
            hasConfigJSONFile: hasConfigJSONFile,
            verifiedDeviceID: verifiedID,
            configJSONObject: parsedJSON
        )
    }

    /// Read-only MTP sync of a paired Switch's actual `link.key` to Mac (fixes auth mismatch without touching Switch files).
    /// - CR-26: Verifies remote `device_id == expectedDeviceID`.
    /// - CR-27: Parses raw `link.key` Data: checks `count == 32` as raw bytes first, otherwise strict 64-char ASCII hex.
    ///   Rejects invalid or oversize standalone `link.key` without falling back to stale `config.json`.
    package static func readLinkKeyViaMTP(
        expectedDeviceID: String,
        transport: any SwitchMTPTransport
    ) throws -> String {
        let cleanExpected = trimASCIIWhitespace(expectedDeviceID).lowercased()
        guard isValidDeviceID(cleanExpected) else {
            throw SwitchDeployFailure.mtpOperationFailed("Expected Switch device_id is invalid.")
        }

        try transport.connect()
        defer { transport.disconnect() }

        let probe = try probeRemoteIdentity(transport: transport)
        if !probe.hasDeviceIDFile && !probe.hasLinkKeyFile && !probe.hasConfigJSONFile {
            throw SwitchDeployFailure.targetNotProvisioned(expected: cleanExpected)
        }
        guard let remoteID = probe.verifiedDeviceID else {
            throw SwitchDeployFailure.mtpOperationFailed("Cannot verify target Switch device_id before reading link key.")
        }
        guard remoteID == cleanExpected else {
            throw SwitchDeployFailure.targetIdentityMismatch(expected: cleanExpected, found: remoteID)
        }

        if probe.hasLinkKeyFile {
            guard let rawKeyData = try transport.readRemoteFileData(remotePath: configRemoteKey, maxBytes: maxLinkKeyFileBytes) else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteKey) exists but could not be read.")
            }
            // CR-27: Match Switch config.cpp:135 by checking exact 32 raw bytes before attempting UTF-8 hex parsing.
            if rawKeyData.count == 32 {
                return rawKeyData.map { String(format: "%02x", $0) }.joined()
            }
            guard let text = String(data: rawKeyData, encoding: .utf8) else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteKey) is invalid binary/text key; refusing to fall back to config.json.")
            }
            let trimmed = trimASCIIWhitespace(text).lowercased()
            guard trimmed.count == 64, DMSyncArchive.isLowerHexString(trimmed), let valid = LinkKey(hex: trimmed) else {
                throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteKey) is not a valid 32-byte or 64-hex key; refusing to fall back to config.json.")
            }
            return valid.hexString
        }

        // Fall back to config.json link_key only when standalone link.key does not exist
        if probe.hasConfigJSONFile {
            let jsonObj: [String: Any]
            if let cached = probe.configJSONObject {
                jsonObj = cached
            } else {
                guard let rawJSONData = try transport.readRemoteFileData(remotePath: configRemoteJSON, maxBytes: maxConfigJSONFileBytes),
                      let parsed = try? JSONSerialization.jsonObject(with: rawJSONData) as? [String: Any] else {
                    throw SwitchDeployFailure.mtpOperationFailed("Remote \(configRemoteJSON) exists but could not be parsed.")
                }
                jsonObj = parsed
            }
            if let rawJsonKey = jsonObj["link_key"] as? String {
                let trimmed = trimASCIIWhitespace(rawJsonKey).lowercased()
                if trimmed.count == 64, DMSyncArchive.isLowerHexString(trimmed), let valid = LinkKey(hex: trimmed) {
                    return valid.hexString
                }
            }
        }
        throw SwitchDeployFailure.mtpOperationFailed("No valid 32-byte or 64-hex link_key was found on the connected Switch.")
    }

    /// One-click write to SD card over DBI MTP:
    /// - CR-01 / EXT-02: New mode refuses to overwrite existing identities; update mode verifies non-empty remote `device_id` matches target.
    /// - CR-21: Strictly validates `fileExists` and transfer responses; verifies uploaded files (and sizes/digests when available).
    package static func deployViaMTP(
        options: SwitchDeployOptions,
        transport: any SwitchMTPTransport,
        fm: FileManager = .default
    ) throws -> SwitchDeployReport {
        let coreEntries = try buildCoreEntries(options: options, forZipExport: false, fm: fm)

        try transport.connect()
        defer { transport.disconnect() }

        let probe = try probeRemoteIdentity(transport: transport)
        let hasAnyRemoteIdentityFile = probe.hasDeviceIDFile || probe.hasLinkKeyFile || probe.hasConfigJSONFile

        switch options.mode {
        case .newDevice:
            if hasAnyRemoteIdentityFile {
                let wantedID = options.deviceID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if probe.verifiedDeviceID == nil || probe.verifiedDeviceID != wantedID {
                    throw SwitchDeployFailure.targetAlreadyProvisioned(existingDeviceID: probe.verifiedDeviceID)
                }
            }
        case .updateExisting(let expectedID, let overwriteIdentityConfig):
            let cleanExpected = expectedID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !overwriteIdentityConfig && !hasAnyRemoteIdentityFile {
                throw SwitchDeployFailure.targetNotProvisioned(expected: cleanExpected)
            }
            // EXT-02: Update mode requires a valid remote device_id matching the target;
            // reject link.key-only or missing-device_id config.json with zero mkdir/uploads.
            guard let remoteID = probe.verifiedDeviceID else {
                throw SwitchDeployFailure.mtpOperationFailed("Cannot verify target Switch device_id before updating.")
            }
            guard remoteID == cleanExpected else {
                throw SwitchDeployFailure.targetIdentityMismatch(expected: cleanExpected, found: remoteID)
            }
        }

        // CR-21: Abort immediately on any fileExists error instead of swallowing it as false.
        let hasOvlLoader = try transport.fileExists(remotePath: ovlLoaderPath)
        let hasUltrahand = try transport.fileExists(remotePath: ultrahandPath)
        let presence = SwitchOverlayPresence(hasOvlLoader: hasOvlLoader, hasUltrahand: hasUltrahand)

        var entries = coreEntries
        var skipped: [String] = []
        var installedOvlLoader = false
        var installedUltrahand = false
        var missingHint = false

        if hasOvlLoader {
            skipped.append(ovlLoaderPath)
        } else if options.installMissingUltrahand {
            if let root = options.localUltrahandPackageRoot,
               let loaderData = try? Data(contentsOf: root.appendingPathComponent("atmosphere/contents/420000000007E51A/exefs.nsp")),
               !loaderData.isEmpty {
                entries.append(SwitchDeployEntry(remotePath: ovlLoaderPath, data: loaderData, skipIfExists: true))
                entries.append(SwitchDeployEntry(remotePath: ovlLoaderBootFlagPath, data: Data(), skipIfExists: true))
                installedOvlLoader = true
            } else {
                missingHint = true
            }
        }

        if hasUltrahand {
            skipped.append(ultrahandPath)
        } else if options.installMissingUltrahand {
            if let root = options.localUltrahandPackageRoot,
               let menuData = try? Data(contentsOf: root.appendingPathComponent("switch/.overlays/ovlmenu.ovl")),
               !menuData.isEmpty {
                entries.append(SwitchDeployEntry(remotePath: ultrahandPath, data: menuData, skipIfExists: true))
                installedUltrahand = true
            } else {
                missingHint = true
            }
        }

        let stageRoot = fm.temporaryDirectory.appendingPathComponent("nxsync-mtp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageRoot) }

        var written: [String] = []
        var createdDirs: Set<String> = []

        for entry in entries {
            let trimmed = entry.remotePath.hasPrefix("/") ? entry.remotePath : "/" + entry.remotePath
            if entry.skipIfExists {
                let exists = try transport.fileExists(remotePath: trimmed)
                if exists {
                    skipped.append(trimmed)
                    continue
                }
            }
            try ensureRemoteParents(for: trimmed, transport: transport, cache: &createdDirs)
            let localFile = stageRoot.appendingPathComponent(UUID().uuidString)
                .appendingPathComponent((trimmed as NSString).lastPathComponent)
            try fm.createDirectory(at: localFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try entry.data.write(to: localFile)
            try transport.uploadFile(localURL: localFile, remotePath: trimmed)
            // CR-21: Hard post-write check verifying file existence and exact byte size via Walk (no swallowed errors or 0-byte entries);
            // also read back SHA-256 on core module binaries to catch silent non-overwrites.
            let uploadedExists = try transport.fileExists(remotePath: trimmed)
            guard uploadedExists else {
                throw SwitchDeployFailure.mtpOperationFailed("Uploaded file \(trimmed) was not found on Switch SD card.")
            }
            if !entry.data.isEmpty {
                let parentDir = (trimmed as NSString).deletingLastPathComponent
                let fileName = (trimmed as NSString).lastPathComponent
                let dirEntries = try transport.listDirectory(remotePath: parentDir.isEmpty ? "/" : parentDir)
                guard let matched = dirEntries.first(where: { $0.name == fileName && !$0.isFolder }) else {
                    throw SwitchDeployFailure.mtpOperationFailed("Uploaded file \(trimmed) missing from remote directory listing.")
                }
                guard matched.size == UInt64(entry.data.count) else {
                    throw SwitchDeployFailure.mtpOperationFailed("Uploaded file \(trimmed) size mismatch (expected \(entry.data.count), got \(matched.size)).")
                }
                let isCoreModule = (trimmed == sysmoduleRemoteNSP || trimmed == sysmoduleRemoteToolbox || trimmed == overlayRemoteOVL)
                if isCoreModule {
                    guard let readBack = try transport.readRemoteFileData(
                        remotePath: trimmed,
                        maxBytes: UInt64(entry.data.count) + 4096
                    ) else {
                        throw SwitchDeployFailure.mtpOperationFailed("Unable to read back uploaded module \(trimmed) for digest verification.")
                    }
                    let expectedDigest = Data(SHA256.hash(data: entry.data))
                    let actualDigest = Data(SHA256.hash(data: readBack))
                    guard actualDigest == expectedDigest else {
                        throw SwitchDeployFailure.mtpOperationFailed("Uploaded module \(trimmed) SHA-256 digest mismatch; existing file may not have been replaced.")
                    }
                }
            }
            written.append(trimmed)
        }

        return SwitchDeployReport(
            writtenPaths: written,
            skippedPaths: skipped,
            overlayPresence: presence,
            installedOvlLoader: installedOvlLoader && written.contains(ovlLoaderPath),
            installedUltrahand: installedUltrahand && written.contains(ultrahandPath),
            missingUltrahandPackageHint: missingHint
        )
    }

    /// Exports a fallback `.zip` ready to extract at the Switch SD card root (pure Swift stored ZIP).
    package static func exportDeploymentZip(
        options: SwitchDeployOptions,
        to zipURL: URL,
        fm: FileManager = .default
    ) throws -> [String] {
        var entries = try buildCoreEntries(options: options, forZipExport: true, fm: fm)

        if options.installMissingUltrahand, let root = options.localUltrahandPackageRoot {
            let loader = root.appendingPathComponent("atmosphere/contents/420000000007E51A/exefs.nsp")
            if let data = try? Data(contentsOf: loader) {
                entries.append(SwitchDeployEntry(remotePath: ovlLoaderPath, data: data))
                entries.append(SwitchDeployEntry(remotePath: ovlLoaderBootFlagPath, data: Data()))
            }
            let menu = root.appendingPathComponent("switch/.overlays/ovlmenu.ovl")
            if let data = try? Data(contentsOf: menu) {
                entries.append(SwitchDeployEntry(remotePath: ultrahandPath, data: data))
            }
        }

        let readme = """
        NX2Apple Switch LAN Save Sync Deployment Package
        ================================================
        1. Extract the contents of this ZIP to the root of your Switch SD card.
        2. Before overwriting nx-ovlloader or Ultrahand:
           - Check /atmosphere/contents/420000000007E51A/exefs.nsp
           - Check /switch/.overlays/ovlmenu.ovl
           Skip existing files so your current overlay setup is preserved.
        3. Reboot Atmosphere (or launch 4200000000535359 from Ultrahand / NXSaveSync overlay).
        """
        entries.append(SwitchDeployEntry(remotePath: "/NXSYNC_DEPLOY_README.txt", data: Data(readme.utf8)))

        let zipData = buildStoredZip(entries: entries.map { entry in
            let rel = entry.remotePath.hasPrefix("/") ? String(entry.remotePath.dropFirst()) : entry.remotePath
            return (name: rel, data: entry.data)
        })
        try fm.createDirectory(at: zipURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try zipData.write(to: zipURL, options: .atomic)
        return entries.map(\.remotePath)
    }

    private static func ensureRemoteParents(
        for remotePath: String,
        transport: any SwitchMTPTransport,
        cache: inout Set<String>
    ) throws {
        let parts = remotePath.split(separator: "/").dropLast()
        var current = ""
        for part in parts {
            current += "/" + part
            if cache.insert(current).inserted {
                let exists = try transport.fileExists(remotePath: current)
                if exists {
                    continue
                }
                try transport.makeDirectory(remotePath: current)
            }
        }
    }

    // MARK: - Minimal pure Swift ZIP writer (no external tools)

    private static func buildStoredZip(entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        struct Record {
            let name: [UInt8]
            let crc: UInt32
            let size: UInt32
            let offset: UInt32
        }
        var records: [Record] = []

        for item in entries {
            let nameBytes = Array(item.name.utf8)
            let crc = crc32(item.data)
            let size = UInt32(item.data.count)
            let offset = UInt32(out.count)

            var lfh = [UInt8](repeating: 0, count: 30)
            putLE32(0x0403_4b50, into: &lfh, at: 0)
            putLE16(20, into: &lfh, at: 4)
            putLE16(0x0800, into: &lfh, at: 6)
            putLE16(0, into: &lfh, at: 8)
            putLE32(crc, into: &lfh, at: 14)
            putLE32(size, into: &lfh, at: 18)
            putLE32(size, into: &lfh, at: 22)
            putLE16(UInt16(nameBytes.count), into: &lfh, at: 26)
            out.append(contentsOf: lfh)
            out.append(contentsOf: nameBytes)
            out.append(item.data)

            records.append(Record(name: nameBytes, crc: crc, size: size, offset: offset))
        }

        let cdOffset = UInt32(out.count)
        var cdSize: UInt32 = 0
        for rec in records {
            var cdh = [UInt8](repeating: 0, count: 46)
            putLE32(0x0201_4b50, into: &cdh, at: 0)
            putLE16(0x031E, into: &cdh, at: 4)
            putLE16(20, into: &cdh, at: 6)
            putLE16(0x0800, into: &cdh, at: 8)
            putLE16(0, into: &cdh, at: 10)
            putLE32(rec.crc, into: &cdh, at: 16)
            putLE32(rec.size, into: &cdh, at: 20)
            putLE32(rec.size, into: &cdh, at: 24)
            putLE16(UInt16(rec.name.count), into: &cdh, at: 28)
            putLE32(UInt32(0o100644) << 16, into: &cdh, at: 38)
            putLE32(rec.offset, into: &cdh, at: 42)
            out.append(contentsOf: cdh)
            out.append(contentsOf: rec.name)
            cdSize += UInt32(46 + rec.name.count)
        }

        var eocd = [UInt8](repeating: 0, count: 22)
        putLE32(0x0605_4b50, into: &eocd, at: 0)
        putLE16(UInt16(records.count), into: &eocd, at: 8)
        putLE16(UInt16(records.count), into: &eocd, at: 10)
        putLE32(cdSize, into: &eocd, at: 12)
        putLE32(cdOffset, into: &eocd, at: 16)
        out.append(contentsOf: eocd)
        return out
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc = crcTable[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func putLE16(_ value: UInt16, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8(value & 0xFF)
        buf[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func putLE32(_ value: UInt32, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8(value & 0xFF)
        buf[offset + 1] = UInt8((value >> 8) & 0xFF)
        buf[offset + 2] = UInt8((value >> 16) & 0xFF)
        buf[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}
