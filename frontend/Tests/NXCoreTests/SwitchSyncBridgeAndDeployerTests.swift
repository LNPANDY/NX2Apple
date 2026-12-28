import Foundation
import SwitchSaveSync
import XCTest
@testable import NXCore

private final class StubMTPTransport: SwitchMTPTransport, @unchecked Sendable {
    var existingPaths: Set<String>
    var remoteTextFiles: [String: String] = [:]
    var remoteBinaryFiles: [String: Data] = [:]
    var overrideReadBackData: [String: Data] = [:]
    var overrideListedSizes: [String: UInt64] = [:]
    var failFileExistsPaths: Set<String> = []
    var failListDirs: Set<String> = []
    var hideFromListPaths: Set<String> = []
    var createdDirs: [String] = []
    var uploaded: [String: Data] = [:]
    var connected = false

    init(existingPaths: Set<String> = []) {
        self.existingPaths = existingPaths
    }

    func connect() throws { connected = true }
    func disconnect() { connected = false }
    func fileExists(remotePath: String) throws -> Bool {
        if failFileExistsPaths.contains(remotePath) {
            throw SwitchDeployFailure.mtpOperationFailed("Simulated FileExists error for \(remotePath)")
        }
        return existingPaths.contains(remotePath)
    }
    func makeDirectory(remotePath: String) throws { createdDirs.append(remotePath) }
    func uploadFile(localURL: URL, remotePath: String) throws {
        uploaded[remotePath] = try Data(contentsOf: localURL)
        existingPaths.insert(remotePath)
    }
    func listDirectory(remotePath: String) throws -> [SwitchMTPFileEntry] {
        if failListDirs.contains(remotePath) {
            throw SwitchDeployFailure.mtpOperationFailed("Simulated Walk error for \(remotePath)")
        }
        let prefix = remotePath == "/" ? "/" : (remotePath.hasSuffix("/") ? remotePath : remotePath + "/")
        var out: [SwitchMTPFileEntry] = []
        for path in existingPaths where path.hasPrefix(prefix) && !hideFromListPaths.contains(path) {
            let rest = String(path.dropFirst(prefix.count))
            guard !rest.isEmpty && !rest.contains("/") else { continue }
            let sz: UInt64
            if let ov = overrideListedSizes[path] {
                sz = ov
            } else if let up = uploaded[path] {
                sz = UInt64(up.count)
            } else if let bin = remoteBinaryFiles[path] {
                sz = UInt64(bin.count)
            } else if let txt = remoteTextFiles[path] {
                sz = UInt64(txt.utf8.count)
            } else {
                sz = 0
            }
            out.append(SwitchMTPFileEntry(name: rest, fullPath: path, size: sz, isFolder: false))
        }
        return out
    }
    func readRemoteFileData(remotePath: String, maxBytes: UInt64) throws -> Data? {
        let data: Data?
        if let ov = overrideReadBackData[remotePath] {
            data = ov
        } else if let bin = remoteBinaryFiles[remotePath] {
            data = bin
        } else if let txt = remoteTextFiles[remotePath] {
            data = Data(txt.utf8)
        } else if let up = uploaded[remotePath] {
            data = up
        } else {
            data = nil
        }
        guard let data else { return nil }
        guard UInt64(data.count) <= maxBytes else {
            throw SwitchDeployFailure.mtpOperationFailed("Remote file \(remotePath) exceeds byte limit (\(maxBytes)).")
        }
        return data
    }
    func readSmallTextFile(remotePath: String) throws -> String? {
        guard let data = try readRemoteFileData(remotePath: remotePath, maxBytes: 64 * 1024) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

private final class FakeSwitchTransport: SwitchSyncClientTransport, @unchecked Sendable {
    var switchArchiveURL: URL?
    var switchHash: String = ""
    var switchBusy = false
    var pushedArchives: [(titleID: String, expectedHash: String, hash: String)] = []
    var lastDirectionPolicy: SwitchSyncDirectionPolicy?
    var relayOutcome: SwitchTitleSyncOutcome?
    var failPull = false

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
        let item = SaveStatusItem(
            titleID: titleID,
            exists: !switchHash.isEmpty,
            busy: switchBusy,
            hash: switchHash,
            saved: 1_700_000_000,
            size: 128,
            files: switchHash.isEmpty ? 0 : 1
        )
        return (QuerySavesResponse(runningTitle: switchBusy ? titleID : "", generation: 2, items: [item]), item)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        if failPull { throw SwitchSyncError.ioFailed("Simulated pre-push pull failure") }
        if switchBusy { throw SwitchSyncError.gameBusy("Running") }
        guard let src = switchArchiveURL else { throw SwitchSyncError.notFound("None") }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.copyItem(at: src, to: destinationURL)
        let verified = try XCTUnwrap(DMSyncArchive.readArchive(at: destinationURL, into: nil))
        let done = PullSaveDone(hash: verified.snapshot.hash ?? "", archiveBytes: verified.bytes, generation: 2)
        return (verified, done)
    }

    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        if switchBusy { throw SwitchSyncError.gameBusy("Running") }
        if expectedHash != switchHash {
            throw SwitchSyncError.hashMismatch(currentHash: switchHash, message: "Mismatch")
        }
        let verified = try XCTUnwrap(DMSyncArchive.readArchive(at: archiveURL, into: nil))
        let newHash = verified.snapshot.hash ?? ""
        pushedArchives.append((titleID, expectedHash, newHash))
        switchHash = newHash
        return PushSaveOK(hash: newHash, generation: 3)
    }

    func relaySyncWithCloud(
        device: SwitchDeviceRecord,
        host: String,
        titleID: String,
        registry: SwitchDeviceRegistry,
        cloudFolder: URL,
        slot: Int,
        includeDevice: Bool,
        resolution: SwitchSyncConflictResolution?,
        expectedSnapshots: SwitchSyncExpectedSnapshots?,
        authorization: SwitchManualWriteAuthorization?,
        directionPolicy: SwitchSyncDirectionPolicy,
        backupHooks: SwitchSyncBackupHooks?
    ) throws -> SwitchTitleSyncOutcome {
        lastDirectionPolicy = directionPolicy
        if let relayOutcome { return relayOutcome }
        return .alreadyInStep(hash: switchHash.isEmpty ? nil : switchHash)
    }
}

final class SwitchSyncBridgeAndDeployerTests: XCTestCase {
    private var root: URL!
    private let titleID = "0100ABCDEF000000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nxcore-switch-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testConsistencyClassificationCoversAllFiveTags() {
        let a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let c = "cccccccccccccccccccccccccccccccc"

        XCTAssertEqual(SwitchSyncBridge.classifyConsistency(localOrCloudHash: nil, baseHash: nil, switchHash: nil), .noSave)
        XCTAssertEqual(SwitchSyncBridge.classifyConsistency(localOrCloudHash: a, baseHash: a, switchHash: a), .synced)
        XCTAssertEqual(SwitchSyncBridge.classifyConsistency(localOrCloudHash: a, baseHash: a, switchHash: b), .switchNewer)
        XCTAssertEqual(SwitchSyncBridge.classifyConsistency(localOrCloudHash: b, baseHash: a, switchHash: a), .localNewer)
        XCTAssertEqual(SwitchSyncBridge.classifyConsistency(localOrCloudHash: b, baseHash: a, switchHash: c), .conflict)
    }

    func testBridgeHonorsRunningGuardPullJournalLockBackupAndCAS() throws {
        let fm = FileManager.default
        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg", isDirectory: true))
        let dev = SwitchDeviceRecord(
            deviceID: "0123456789abcdef",
            deviceName: "OLED",
            model: "Switch OLED",
            linkKeyHex: LinkKey.generateRandom().hexString,
            lastHost: "192.168.1.99"
        )
        try reg.upsertDevice(dev)

        // Prepare mock Switch archive
        let remoteSave = root.appendingPathComponent("remote/save", isDirectory: true)
        try fm.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("from-switch".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        let remoteBundle = root.appendingPathComponent("remote.dmsync")
        let packed = try XCTUnwrap(DMSyncArchive.packSave(save: remoteSave, titleID: titleID, device: "Switch OLED", to: remoteBundle))
        let remoteHash = try XCTUnwrap(packed.snapshot.hash)

        let transport = FakeSwitchTransport()
        transport.switchArchiveURL = remoteBundle
        transport.switchHash = remoteHash

        let localSave = root.appendingPathComponent("local/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("old-mac".utf8).write(to: localSave.appendingPathComponent("slot.sav"))

        // 1. Must block while Mac game is running
        XCTAssertThrowsError(try SwitchSyncBridge.pullSwitchToMacLocal(
            device: dev, host: "192.168.1.99", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { true }
        )) { err in
            XCTAssertEqual(err as? SwitchBridgeFailure, .gameRunningOnMac)
        }

        // 2. Must block when .pull journal exists
        let pullFile = URL(fileURLWithPath: localSave.path + ".pull")
        try Data("kept\t/tmp\n".utf8).write(to: pullFile)
        XCTAssertThrowsError(try SwitchSyncBridge.pullSwitchToMacLocal(
            device: dev, host: "192.168.1.99", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false }
        )) { err in
            XCTAssertEqual(err as? SwitchBridgeFailure, .pendingPullJournal)
        }
        try fm.removeItem(at: pullFile)

        // 3. Must block while <save>.lock is held
        let heldLock = try XCTUnwrap(SaveStoreLockHandle.acquire(save: localSave))
        XCTAssertThrowsError(try SwitchSyncBridge.pullSwitchToMacLocal(
            device: dev, host: "192.168.1.99", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false }
        )) { err in
            XCTAssertEqual(err as? SwitchBridgeFailure, .saveLocked)
        }
        heldLock.release()

        // 4. Normal pull to Mac backs up old save and replaces without polluting `<save>.sync` or `lastSyncedHash`
        let cloudBaseHash = "11111111111111111111111111111111"
        XCTAssertTrue(CloudSaveCheck.writeBase(save: localSave, hash: cloudBaseHash))
        try reg.saveRelayMetadata(RelayTitleMetadata(
            deviceID: dev.deviceID,
            titleID: titleID,
            lastSyncedHash: cloudBaseHash,
            lastSwitchHash: cloudBaseHash,
            lastCloudHash: cloudBaseHash
        ))
        let pulled = try SwitchSyncBridge.pullSwitchToMacLocal(
            device: dev, host: "192.168.1.99", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false }
        )
        XCTAssertEqual(pulled.hash, remoteHash)
        XCTAssertNotNil(pulled.backupURL)
        XCTAssertEqual(try Data(contentsOf: localSave.appendingPathComponent("slot.sav")), Data("from-switch".utf8))
        XCTAssertEqual(CloudSaveCheck.base(save: localSave), cloudBaseHash, "Direct pull must not overwrite iCloud <save>.sync base")
        let afterPullMeta = try XCTUnwrap(reg.loadRelayMetadata(deviceID: dev.deviceID, titleID: titleID))
        XCTAssertEqual(afterPullMeta.lastSyncedHash, cloudBaseHash, "Direct pull must preserve iCloud relay base")
        XCTAssertEqual(afterPullMeta.lastLocalSyncedHash, remoteHash)
        // Next Mac launch sees old cloudBaseHash as onlyLocalChanged (never overwritten by old cloud)
        let decisionForEngine = CloudSaveCheck.decide(
            local: CloudSaveCheck.Save(hash: remoteHash),
            base: CloudSaveCheck.base(save: localSave),
            cloud: CloudSaveCheck.Save(hash: cloudBaseHash)
        )
        XCTAssertEqual(decisionForEngine, .onlyLocalChanged)

        transport.failPull = true
        let unchanged = try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev, host: "192.168.1.99", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false }
        )
        XCTAssertEqual(unchanged.hash, remoteHash)
        XCTAssertTrue(transport.pushedArchives.isEmpty)
        transport.failPull = false

        // 5. Pushing edited Mac save back to Switch also leaves `<save>.sync` and `lastSyncedHash` untouched
        try Data("mac-v2".utf8).write(to: localSave.appendingPathComponent("slot.sav"))
        let pushed = try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev, host: "192.168.1.99", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false }
        )
        XCTAssertEqual(pushed.generation, 3)
        XCTAssertEqual(transport.pushedArchives.count, 1)
        XCTAssertEqual(transport.pushedArchives[0].expectedHash, remoteHash)
        XCTAssertEqual(CloudSaveCheck.base(save: localSave), cloudBaseHash, "Direct push must not overwrite iCloud <save>.sync base")
        let afterPushMeta = try XCTUnwrap(reg.loadRelayMetadata(deviceID: dev.deviceID, titleID: titleID))
        XCTAssertEqual(afterPushMeta.lastSyncedHash, cloudBaseHash, "Direct push must preserve iCloud relay base")
        XCTAssertEqual(afterPushMeta.lastLocalSyncedHash, pushed.hash)
    }

    func testDeployerSkipsExistingOverlayAndInstallsMissingOnlyPlusZipExport() throws {
        let fm = FileManager.default
        let artifacts = root.appendingPathComponent("artifacts", isDirectory: true)
        try fm.createDirectory(at: artifacts, withIntermediateDirectories: true)
        let nsp = artifacts.appendingPathComponent("exefs.nsp")
        let toolbox = artifacts.appendingPathComponent("toolbox.json")
        let ovl = artifacts.appendingPathComponent("nxsync.ovl")
        try Data("PFS0-NSP".utf8).write(to: nsp)
        try Data("{\"name\":\"NXSaveSync\"}".utf8).write(to: toolbox)
        try Data("NRO0-OVL".utf8).write(to: ovl)

        let ultrahandPkg = root.appendingPathComponent("ultrahand-pkg", isDirectory: true)
        try fm.createDirectory(at: ultrahandPkg.appendingPathComponent("atmosphere/contents/420000000007E51A"), withIntermediateDirectories: true)
        try fm.createDirectory(at: ultrahandPkg.appendingPathComponent("switch/.overlays"), withIntermediateDirectories: true)
        try Data("OVLLOADER".utf8).write(to: ultrahandPkg.appendingPathComponent("atmosphere/contents/420000000007E51A/exefs.nsp"))
        try Data("ULTRAHAND".utf8).write(to: ultrahandPkg.appendingPathComponent("switch/.overlays/ovlmenu.ovl"))

        let keyHex = LinkKey.generateRandom().hexString
        let deviceID = "1234567890abcdef"
        let options = SwitchDeployOptions(
            deviceID: deviceID,
            deviceName: "Klaus OLED",
            linkKeyHex: keyHex,
            sysmoduleNSP: nsp,
            toolboxJSON: toolbox,
            overlayOVL: ovl,
            installMissingUltrahand: true,
            localUltrahandPackageRoot: ultrahandPkg
        )

        // Case A: SD card already has nx-ovlloader, missing Ultrahand -> install Ultrahand only without overwriting nx-ovlloader
        let mtp = StubMTPTransport(existingPaths: [SwitchDeployer.ovlLoaderPath])
        let report = try SwitchDeployer.deployViaMTP(options: options, transport: mtp)
        XCTAssertTrue(report.overlayPresence.hasOvlLoader)
        XCTAssertFalse(report.overlayPresence.hasUltrahand)
        XCTAssertFalse(report.installedOvlLoader)
        XCTAssertTrue(report.installedUltrahand)
        XCTAssertTrue(report.skippedPaths.contains(SwitchDeployer.ovlLoaderPath))
        XCTAssertNil(mtp.uploaded[SwitchDeployer.ovlLoaderPath], "Existing nx-ovlloader must never be overwritten")
        XCTAssertEqual(mtp.uploaded[SwitchDeployer.ultrahandPath], Data("ULTRAHAND".utf8))
        XCTAssertEqual(mtp.uploaded[SwitchDeployer.sysmoduleRemoteNSP], Data("PFS0-NSP".utf8))
        XCTAssertEqual(mtp.uploaded[SwitchDeployer.overlayRemoteOVL], Data("NRO0-OVL".utf8))
        let configText = String(decoding: mtp.uploaded[SwitchDeployer.configRemoteJSON] ?? Data(), as: UTF8.self)
        XCTAssertTrue(configText.contains(keyHex))
        XCTAssertTrue(configText.contains(deviceID))
        // P1 regression: deploy must write both link.key and device_id to avoid stale link.key auth failures
        let linkKeyText = String(decoding: mtp.uploaded[SwitchDeployer.configRemoteKey] ?? Data(), as: UTF8.self)
        XCTAssertEqual(linkKeyText.trimmingCharacters(in: .whitespacesAndNewlines), keyHex)
        let devIDText = String(decoding: mtp.uploaded[SwitchDeployer.configRemoteDeviceID] ?? Data(), as: UTF8.self)
        XCTAssertEqual(devIDText.trimmingCharacters(in: .whitespacesAndNewlines), deviceID)

        // Case B: ZIP fallback export
        let zipURL = root.appendingPathComponent("deploy.zip")
        let exported = try SwitchDeployer.exportDeploymentZip(options: options, to: zipURL)
        XCTAssertTrue(exported.contains(SwitchDeployer.sysmoduleRemoteNSP))
        XCTAssertTrue(exported.contains(SwitchDeployer.configRemoteJSON))
        XCTAssertTrue(fm.fileExists(atPath: zipURL.path))
        let zipBytes = try Data(contentsOf: zipURL)
        XCTAssertEqual(Array(zipBytes.prefix(4)), [0x50, 0x4B, 0x03, 0x04])

        // OpenMTP DBI storage JSON parsing skips virtual storages (5: SD Card install, 2: Nand USER) and picks 1: SD Card
        let dbiStoragesJSON = #"{"errorType":"","error":"","data":[{"Sid":65541,"Info":{"StorageDescription":"5: SD Card install"}},{"Sid":65538,"Info":{"StorageDescription":"2: Nand USER"}},{"Sid":65537,"Info":{"StorageDescription":"1: SD Card"}},{"Sid":65543,"Info":{"StorageDescription":"7: Saves"}}]}"#
        XCTAssertEqual(OpenMTPKalamTransport.pickSDStorageID(fromKalamJSON: dbiStoragesJSON), 65537)

        // OpenMTP FileExists / Walk JSON parsing
        let fileExistsJSON = #"{"errorType":"","error":"","data":[{"fullpath":"/switch/.overlays/ovlmenu.ovl","exists":true}]}"#
        XCTAssertTrue(try OpenMTPKalamTransport.parseFileExists(fromKalamJSON: fileExistsJSON, remotePath: "/switch/.overlays/ovlmenu.ovl"))
        XCTAssertFalse(try OpenMTPKalamTransport.parseFileExists(fromKalamJSON: #"{"error":"","data":[{"fullpath":"/x","exists":false}]}"#, remotePath: "/x"))

        let walkJSON = #"{"errorType":"","error":"","data":[{"name":"nxsync.ovl","path":"/switch/.overlays/nxsync.ovl","size":315448,"isFolder":false}]}"#
        let walked = try OpenMTPKalamTransport.parseWalkEntries(fromKalamJSON: walkJSON)
        XCTAssertEqual(walked.count, 1)
        XCTAssertEqual(walked[0].name, "nxsync.ovl")
        XCTAssertEqual(walked[0].fullPath, "/switch/.overlays/nxsync.ovl")
        XCTAssertEqual(walked[0].size, 315448)
        XCTAssertFalse(walked[0].isFolder)

        // .ovl must contain trailing ASET + NACP for Ultrahand 2.5.3 discovery
        var bareNRO = Data(count: 0x40)
        bareNRO.replaceSubrange(0x10..<0x14, with: "NRO0".utf8)
        bareNRO[0x18] = 0x40
        XCTAssertFalse(SwitchDeployer.hasEmbeddedOverlayNACP(bareNRO))

        var validOVL = bareNRO
        var aset = Data(count: 0x38 + 0x4000)
        aset.replaceSubrange(0..<4, with: "ASET".utf8)
        aset[32] = 0x00; aset[33] = 0x40 // nacp_size = 0x4000 (LE)
        validOVL.append(aset)
        XCTAssertTrue(SwitchDeployer.hasEmbeddedOverlayNACP(validOVL))
    }

    func testHasSwitchSaveTreatsHashOrFilesAsPresentEvenWhenSavedTimestampIsNil() {
        let withHashOnly = SwitchGameDeviceStatus(
            deviceID: "0123456789abcdef",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.50",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            runningTitle: "",
            switchHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            switchSaved: nil,
            switchBytes: 0,
            switchFiles: 0,
            consistency: .switchNewer,
            lastSyncDate: nil,
            isFromOfflineCache: false
        )
        XCTAssertTrue(withHashOnly.hasSwitchSave)

        let withFilesAndZeroSaved = SwitchGameDeviceStatus(
            deviceID: "0123456789abcdef",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.50",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            runningTitle: "",
            switchHash: nil,
            switchSaved: nil,
            switchBytes: 1_150_000,
            switchFiles: 19,
            consistency: .noSave,
            lastSyncDate: nil,
            isFromOfflineCache: false
        )
        XCTAssertTrue(withFilesAndZeroSaved.hasSwitchSave)

        let trulyEmpty = SwitchGameDeviceStatus(
            deviceID: "0123456789abcdef",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.50",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            runningTitle: "",
            switchHash: nil,
            switchSaved: nil,
            switchBytes: 0,
            switchFiles: 0,
            consistency: .noSave,
            lastSyncDate: nil,
            isFromOfflineCache: false
        )
        XCTAssertFalse(trulyEmpty.hasSwitchSave)
    }

    func testBridgeForwardsPullOnlyDirectionPolicyToTransport() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg-policy", isDirectory: true))
        let dev = SwitchDeviceRecord(
            deviceID: "0123456789abcdef",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: LinkKey.generateRandom().hexString,
            lastHost: "192.168.1.50"
        )
        try reg.upsertDevice(dev)

        let localSave = root.appendingPathComponent("policy-local/save", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        let cloudFolder = root.appendingPathComponent("policy-cloud", isDirectory: true)
        let transport = FakeSwitchTransport()
        transport.relayOutcome = .skippedLocalNewer(cloudHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", switchHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

        let outcome = try SwitchSyncBridge.relaySyncWithCloud(
            device: dev,
            host: "192.168.1.50",
            titleID: titleID,
            localSave: localSave,
            cloudFolder: cloudFolder,
            slot: 1,
            includeDevice: true,
            registry: reg,
            transport: transport,
            isMacGameRunning: { false },
            resolution: nil,
            directionPolicy: .pullOnlyFromSwitch
        )
        XCTAssertEqual(transport.lastDirectionPolicy, .pullOnlyFromSwitch)
        XCTAssertEqual(outcome, .skippedLocalNewer(cloudHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", switchHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
    }

    /// Combined regression (CR-01 + CR-21 + CR-02):
    /// 1) Two devices deploy/update independently; update keeps target identity and aborts on remote device_id mismatch.
    /// 2) Internal-only or unknown storage returns nil (never falls back to Internal); `fileExists` errors abort with zero writes.
    /// 3) Copied `frontend-ios` + `SwitchSaveSync` outside checkout resolve cleanly via `ShellInstall.shellPackage` and `swift package describe`.
    func testMultiDeviceIdentityIsolationMTPUnknownStorageFileExistsErrorsAndIsolatedShellPackageResolution() throws {
        let fm = FileManager.default
        let nsp = root.appendingPathComponent("exefs.nsp")
        let toolbox = root.appendingPathComponent("toolbox.json")
        try Data("NSP-BIN".utf8).write(to: nsp)
        try Data("{\"name\":\"NXSaveSync\"}\n".utf8).write(to: toolbox)

        // 1. Two new devices generate unique IDs and keys
        let idA = SwitchDeployer.generateRandomDeviceID()
        let idB = SwitchDeployer.generateRandomDeviceID()
        XCTAssertEqual(idA.count, 16)
        XCTAssertEqual(idB.count, 16)
        XCTAssertNotEqual(idA, idB)
        let keyA = LinkKey.generateRandom().hexString
        let keyB = LinkKey.generateRandom().hexString
        XCTAssertNotEqual(keyA, keyB)

        let optsA = SwitchDeployOptions(
            mode: .newDevice, deviceID: idA, deviceName: "Switch A", linkKeyHex: keyA,
            sysmoduleNSP: nsp, toolboxJSON: toolbox
        )
        let optsB = SwitchDeployOptions(
            mode: .newDevice, deviceID: idB, deviceName: "Switch B", linkKeyHex: keyB,
            sysmoduleNSP: nsp, toolboxJSON: toolbox
        )
        let zipA = root.appendingPathComponent("switchA.zip")
        let zipB = root.appendingPathComponent("switchB.zip")
        let filesA = try SwitchDeployer.exportDeploymentZip(options: optsA, to: zipA)
        let filesB = try SwitchDeployer.exportDeploymentZip(options: optsB, to: zipB)
        XCTAssertTrue(filesA.contains(SwitchDeployer.configRemoteDeviceID))
        XCTAssertTrue(filesB.contains(SwitchDeployer.configRemoteDeviceID))
        let zipAData = try Data(contentsOf: zipA)
        let zipBData = try Data(contentsOf: zipB)
        XCTAssertTrue(zipAData.range(of: Data(idA.utf8)) != nil)
        XCTAssertTrue(zipAData.range(of: Data(keyA.utf8)) != nil)
        XCTAssertTrue(zipBData.range(of: Data(idB.utf8)) != nil)
        XCTAssertTrue(zipBData.range(of: Data(keyB.utf8)) != nil)
        XCTAssertNil(zipBData.range(of: Data(idA.utf8)))
        XCTAssertNil(zipBData.range(of: Data(keyA.utf8)))

        // 2. Update-mode ZIP excludes identity/key files to avoid overwriting target Switch identity
        let updateOptsA = SwitchDeployOptions(
            mode: .updateExisting(deviceID: idA, overwriteIdentityConfig: false),
            deviceID: idA, deviceName: "Switch A", linkKeyHex: keyA,
            sysmoduleNSP: nsp, toolboxJSON: toolbox
        )
        let zipUpdate = root.appendingPathComponent("switchA-update.zip")
        let updateFiles = try SwitchDeployer.exportDeploymentZip(options: updateOptsA, to: zipUpdate)
        XCTAssertTrue(updateFiles.contains(SwitchDeployer.sysmoduleRemoteNSP))
        XCTAssertFalse(updateFiles.contains(SwitchDeployer.configRemoteDeviceID))
        XCTAssertFalse(updateFiles.contains(SwitchDeployer.configRemoteKey))
        XCTAssertFalse(updateFiles.contains(SwitchDeployer.configRemoteJSON))

        // 3. MTP new mode rejects overwriting a paired console; update mode aborts with zero writes on remote device_id mismatch
        let mtpAlreadyA = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID, SwitchDeployer.configRemoteKey])
        mtpAlreadyA.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: optsB, transport: mtpAlreadyA)) { err in
            XCTAssertEqual(err as? SwitchDeployFailure, .targetAlreadyProvisioned(existingDeviceID: idA))
        }
        XCTAssertTrue(mtpAlreadyA.uploaded.isEmpty)

        let updateOptsB = SwitchDeployOptions(
            mode: .updateExisting(deviceID: idB, overwriteIdentityConfig: false),
            deviceID: idB, deviceName: "Switch B", linkKeyHex: keyB,
            sysmoduleNSP: nsp, toolboxJSON: toolbox
        )
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsB, transport: mtpAlreadyA)) { err in
            XCTAssertEqual(err as? SwitchDeployFailure, .targetIdentityMismatch(expected: idB, found: idA))
        }
        XCTAssertTrue(mtpAlreadyA.uploaded.isEmpty)

        // Matching update mode upgrades module binaries only (exefs.nsp / toolbox.json / nxsync.ovl),
        // never touching device_id / link.key / config.json and never forcing boot2.flag (CR-25).
        let ovl = root.appendingPathComponent("nxsync.ovl")
        try Data("NRO0-OVL-NEW".utf8).write(to: ovl)
        let updateOptsAWithOvl = SwitchDeployOptions(
            mode: .updateExisting(deviceID: idA, overwriteIdentityConfig: false),
            deviceID: idA, deviceName: "Switch A", linkKeyHex: keyA,
            sysmoduleNSP: nsp, toolboxJSON: toolbox, overlayOVL: ovl
        )
        let reportUpdateA = try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpAlreadyA)
        XCTAssertTrue(reportUpdateA.writtenPaths.contains(SwitchDeployer.sysmoduleRemoteNSP))
        XCTAssertTrue(reportUpdateA.writtenPaths.contains(SwitchDeployer.sysmoduleRemoteToolbox))
        XCTAssertTrue(reportUpdateA.writtenPaths.contains(SwitchDeployer.overlayRemoteOVL))
        XCTAssertFalse(reportUpdateA.writtenPaths.contains(SwitchDeployer.sysmoduleRemoteBootFlag))
        XCTAssertNil(mtpAlreadyA.uploaded[SwitchDeployer.sysmoduleRemoteBootFlag])
        XCTAssertNil(mtpAlreadyA.uploaded[SwitchDeployer.configRemoteDeviceID])
        XCTAssertNil(mtpAlreadyA.uploaded[SwitchDeployer.configRemoteKey])
        XCTAssertNil(mtpAlreadyA.uploaded[SwitchDeployer.configRemoteJSON])

        // CR-25: New install includes boot2.flag; update ZIP omits boot2.flag
        XCTAssertTrue(filesA.contains(SwitchDeployer.sysmoduleRemoteBootFlag))
        XCTAssertFalse(updateFiles.contains(SwitchDeployer.sysmoduleRemoteBootFlag))

        // EXT-02: link.key only (no device_id or config.json) -> abort with zero uploads or mkdir
        let mtpKeyOnly = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteKey])
        mtpKeyOnly.remoteTextFiles[SwitchDeployer.configRemoteKey] = keyA + "\n"
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpKeyOnly))
        XCTAssertTrue(mtpKeyOnly.uploaded.isEmpty)
        XCTAssertTrue(mtpKeyOnly.createdDirs.isEmpty)

        // EXT-02: config.json without device_id -> abort with zero uploads or mkdir
        let mtpConfigNoID = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteJSON])
        mtpConfigNoID.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_name":"Switch A","tcp_port":45872}"#
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpConfigNoID))
        XCTAssertTrue(mtpConfigNoID.uploaded.isEmpty)
        XCTAssertTrue(mtpConfigNoID.createdDirs.isEmpty)

        // EXT-02: corrupt config.json -> abort with zero uploads or mkdir
        let mtpCorruptJSON = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteJSON])
        mtpCorruptJSON.remoteTextFiles[SwitchDeployer.configRemoteJSON] = "{bad-json"
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpCorruptJSON))
        XCTAssertTrue(mtpCorruptJSON.uploaded.isEmpty)
        XCTAssertTrue(mtpCorruptJSON.createdDirs.isEmpty)

        // EXT-02: unreadable standalone device_id (nil) aborts even if config.json matches
        let mtpIDReadFailWithMatchingJSON = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID, SwitchDeployer.configRemoteJSON])
        mtpIDReadFailWithMatchingJSON.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_id":"\#(idA)"}"#
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpIDReadFailWithMatchingJSON))
        XCTAssertTrue(mtpIDReadFailWithMatchingJSON.uploaded.isEmpty)
        XCTAssertTrue(mtpIDReadFailWithMatchingJSON.createdDirs.isEmpty)

        // Mismatched device_id in config.json also aborts update mode with zero writes
        let mtpConfigOnlyA = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteJSON])
        mtpConfigOnlyA.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_id":"\#(idA)","device_name":"Switch A"}"#
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsB, transport: mtpConfigOnlyA)) { err in
            XCTAssertEqual(err as? SwitchDeployFailure, .targetIdentityMismatch(expected: idB, found: idA))
        }
        XCTAssertTrue(mtpConfigOnlyA.uploaded.isEmpty)
        XCTAssertTrue(mtpConfigOnlyA.createdDirs.isEmpty)

        // Empty unpaired SD card returns targetNotProvisioned with zero writes
        let mtpBlankCard = StubMTPTransport()
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpBlankCard)) { err in
            XCTAssertEqual(err as? SwitchDeployFailure, .targetNotProvisioned(expected: idA))
        }
        XCTAssertTrue(mtpBlankCard.uploaded.isEmpty)
        XCTAssertTrue(mtpBlankCard.createdDirs.isEmpty)

        // Read-only MTP key sync succeeds for matching device with zero writes and rejects cross-device reads
        let mtpKeySyncA = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID, SwitchDeployer.configRemoteKey])
        mtpKeySyncA.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA.uppercased() + "\r\n"
        mtpKeySyncA.remoteTextFiles[SwitchDeployer.configRemoteKey] = keyA.uppercased() + "\n"
        let syncedKey = try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpKeySyncA)
        XCTAssertEqual(syncedKey, keyA)
        XCTAssertTrue(mtpKeySyncA.uploaded.isEmpty)
        XCTAssertTrue(mtpKeySyncA.createdDirs.isEmpty)
        XCTAssertThrowsError(try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idB, transport: mtpKeySyncA)) { err in
            XCTAssertEqual(err as? SwitchDeployFailure, .targetIdentityMismatch(expected: idB, found: idA))
        }

        // CR-26: Oversize device_id (65B: 16hex(B) + 48 spaces + "X") with config.json=A
        // Must refuse update and key sync with zero writes instead of falling back to config.json
        let mtpCraftedID = StubMTPTransport(existingPaths: [
            SwitchDeployer.configRemoteDeviceID,
            SwitchDeployer.configRemoteKey,
            SwitchDeployer.configRemoteJSON,
        ])
        mtpCraftedID.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idB + String(repeating: " ", count: 48) + "X"
        mtpCraftedID.remoteTextFiles[SwitchDeployer.configRemoteKey] = keyB + "\n"
        mtpCraftedID.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_id":"\#(idA)","link_key":"\#(keyA)"}"#
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpCraftedID))
        XCTAssertTrue(mtpCraftedID.uploaded.isEmpty)
        XCTAssertTrue(mtpCraftedID.createdDirs.isEmpty)
        XCTAssertThrowsError(try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpCraftedID))
        XCTAssertTrue(mtpCraftedID.uploaded.isEmpty)
        XCTAssertTrue(mtpCraftedID.createdDirs.isEmpty)

        // CR-26: Invalid short standalone device_id must also refuse fallback to config.json
        let mtpInvalidShortID = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID, SwitchDeployer.configRemoteJSON])
        mtpInvalidShortID.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = "not-hex-id\n"
        mtpInvalidShortID.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_id":"\#(idA)","link_key":"\#(keyA)"}"#
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpInvalidShortID))
        XCTAssertTrue(mtpInvalidShortID.uploaded.isEmpty)
        XCTAssertTrue(mtpInvalidShortID.createdDirs.isEmpty)

        // CR-26 (P2): \uXXXX-escaped device_id in config.json must be rejected with zero writes (C++ protocol.cpp cannot parse escapes)
        let escapedFirstCharID = "\\u003" + String(idA.first!) + String(idA.dropFirst())
        // Emit \u003X for digits '0'...'9', else \u006X for 'a'...'f'
        let firstScalar = idA.unicodeScalars.first!.value
        let unicodeEscapedID = String(format: "\\u%04x", firstScalar) + String(idA.dropFirst())
        _ = escapedFirstCharID
        let mtpUnicodeJSON = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteJSON])
        mtpUnicodeJSON.remoteTextFiles[SwitchDeployer.configRemoteJSON] = "{\"device_id\":\"\(unicodeEscapedID)\",\"link_key\":\"\(keyA)\"}"
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpUnicodeJSON))
        XCTAssertTrue(mtpUnicodeJSON.uploaded.isEmpty)
        XCTAssertTrue(mtpUnicodeJSON.createdDirs.isEmpty)
        XCTAssertThrowsError(try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpUnicodeJSON))

        // CR-26 (P2): Nested plaintext device_id plus escaped top-level device_id must match top-level only and reject
        let nestedTrickJSON = "{\"nested\":{\"device_id\":\"\(idA)\"},\"device_id\":\"\(unicodeEscapedID)\",\"link_key\":\"\(keyA)\"}"
        let mtpNestedTrick = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteJSON])
        mtpNestedTrick.remoteTextFiles[SwitchDeployer.configRemoteJSON] = nestedTrickJSON
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpNestedTrick))
        XCTAssertTrue(mtpNestedTrick.uploaded.isEmpty)
        XCTAssertTrue(mtpNestedTrick.createdDirs.isEmpty)
        XCTAssertThrowsError(try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpNestedTrick))

        // CR-27 (P2): 32x "+1" invalid hex must never be accepted by Swift UInt8(radix: 16)
        let signedPlusKey = String(repeating: "+1", count: 32)
        XCTAssertNil(LinkAuth.data(fromHex: signedPlusKey))
        XCTAssertNil(LinkKey(hex: signedPlusKey))
        let mtpSignedKey = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID, SwitchDeployer.configRemoteKey])
        mtpSignedKey.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpSignedKey.remoteTextFiles[SwitchDeployer.configRemoteKey] = signedPlusKey + "\n"
        XCTAssertThrowsError(try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpSignedKey))

        // CR-27: 32-byte UTF-8-printable raw link.key (32 ASCII 'A') beside config.json must parse as 32 raw bytes instead of falling back
        let raw32AsciiKey = Data(repeating: 0x41, count: 32)
        let expected32AsciiHex = String(repeating: "41", count: 32)
        let mtpRaw32Key = StubMTPTransport(existingPaths: [
            SwitchDeployer.configRemoteDeviceID,
            SwitchDeployer.configRemoteKey,
            SwitchDeployer.configRemoteJSON,
        ])
        mtpRaw32Key.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpRaw32Key.remoteBinaryFiles[SwitchDeployer.configRemoteKey] = raw32AsciiKey
        mtpRaw32Key.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_id":"\#(idA)","link_key":"\#(keyB)"}"#
        let gotRawKey = try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpRaw32Key)
        XCTAssertEqual(gotRawKey, expected32AsciiHex)
        XCTAssertNotEqual(gotRawKey, keyB)

        // CR-27: Invalid standalone link.key must never fall back to stale config.json
        let mtpCorruptKeyWithJSON = StubMTPTransport(existingPaths: [
            SwitchDeployer.configRemoteDeviceID,
            SwitchDeployer.configRemoteKey,
            SwitchDeployer.configRemoteJSON,
        ])
        mtpCorruptKeyWithJSON.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpCorruptKeyWithJSON.remoteTextFiles[SwitchDeployer.configRemoteKey] = "too-short-invalid-key\n"
        mtpCorruptKeyWithJSON.remoteTextFiles[SwitchDeployer.configRemoteJSON] = #"{"device_id":"\#(idA)","link_key":"\#(keyB)"}"#
        XCTAssertThrowsError(try SwitchDeployer.readLinkKeyViaMTP(expectedDeviceID: idA, transport: mtpCorruptKeyWithJSON))

        // 4. CR-21: Strict Kalam JSON allowlist and hard post-write verification tests
        let internalOnlyJSON = #"{"data":[{"Sid":65537,"Info":{"StorageDescription":"Internal Storage"}},{"Sid":65538,"Info":{"StorageDescription":"Unknown Volume"}}]}"#
        XCTAssertNil(OpenMTPKalamTransport.pickSDStorageID(fromKalamJSON: internalOnlyJSON))
        let sdJSON = #"{"data":[{"Sid":65537,"Info":{"StorageDescription":"Internal Storage"}},{"Sid":131073,"Info":{"StorageDescription":"1: SD Card"}}]}"#
        XCTAssertEqual(OpenMTPKalamTransport.pickSDStorageID(fromKalamJSON: sdJSON), 131073)

        for badResp in [
            "",
            "not-json-at-all",
            "{}",
            #"{"data":[]}"#,
            #"{"data":[{"fullpath":"/other/file","exists":false}]}"#,
            #"{"data":[{"fullpath":"/config/nxsync/device_id"}]}"#,
            #"{"error":"mtp timeout"}"#,
        ] {
            XCTAssertThrowsError(
                try OpenMTPKalamTransport.parseFileExists(fromKalamJSON: badResp, remotePath: SwitchDeployer.configRemoteDeviceID),
                "Malformed FileExists response must throw: \(badResp)"
            )
        }
        XCTAssertTrue(try OpenMTPKalamTransport.parseFileExists(
            fromKalamJSON: #"{"data":[{"fullpath":"/config/nxsync/device_id","exists":true}]}"#,
            remotePath: SwitchDeployer.configRemoteDeviceID
        ))
        XCTAssertFalse(try OpenMTPKalamTransport.parseFileExists(
            fromKalamJSON: #"{"data":[{"fullpath":"/config/nxsync/device_id","exists":false}]}"#,
            remotePath: SwitchDeployer.configRemoteDeviceID
        ))

        // CR-21: UploadFiles / DownloadFiles allowlist rejects {}, {"data":false}, bare {"data":null}, and non-empty errorType
        for badTransfer in [
            "",
            "corrupt-non-json",
            "{}",
            #"{"ok":false}"#,
            #"{"data":false}"#,
            #"{"data":[]}"#,
            #"{"data":[false]}"#,
            #"{"data":[{}]}"#,
            #"{"data":{}}"#,
            #"{"error":"","errorType":"","data":{"uploaded":false}}"#,
            #"{"error":"","errorType":"","data":{"downloaded":false}}"#,
            #"{"error":"","errorType":"","data":{"transferred":false}}"#,
            #"{"error":"","errorType":"","data":{"success":false}}"#,
            #"{"error":"","errorType":"","data":{"uploaded":0}}"#,
            #"{"data":null}"#,
            #"{"error":"","errorType":"MTP_ERR","data":true}"#,
        ] {
            XCTAssertThrowsError(
                try OpenMTPKalamTransport.validateKalamTransferResponse(badTransfer, operation: "UploadFiles"),
                "Ambiguous or failed transfer response must throw: \(badTransfer)"
            )
            XCTAssertThrowsError(
                try OpenMTPKalamTransport.validateKalamTransferResponse(badTransfer, operation: "DownloadFiles"),
                "Ambiguous or failed download response must throw: \(badTransfer)"
            )
        }
        XCTAssertNoThrow(try OpenMTPKalamTransport.validateKalamTransferResponse(#"{"error":"","errorType":"","data":true}"#, operation: "UploadFiles"))
        XCTAssertNoThrow(try OpenMTPKalamTransport.validateKalamTransferResponse(#"{"error":"","errorType":"","data":null}"#, operation: "UploadFiles"))
        XCTAssertNoThrow(try OpenMTPKalamTransport.validateKalamTransferResponse(#"{"error":"","errorType":"","data":[{"name":"exefs.nsp","size":1024}]}"#, operation: "UploadFiles"))

        // CR-21 (P2): 0-byte local program files must be rejected before connecting MTP (0 connects, 0 uploads)
        let emptyNSP = root.appendingPathComponent("empty-exefs.nsp")
        try Data().write(to: emptyNSP)
        let emptyNSPOpts = SwitchDeployOptions(
            mode: .updateExisting(deviceID: idA, overwriteIdentityConfig: false),
            deviceID: idA, deviceName: "Switch A", linkKeyHex: keyA,
            sysmoduleNSP: emptyNSP, toolboxJSON: toolbox, overlayOVL: ovl
        )
        let mtpForEmptyNSP = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID])
        mtpForEmptyNSP.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: emptyNSPOpts, transport: mtpForEmptyNSP))
        XCTAssertFalse(mtpForEmptyNSP.connected)
        XCTAssertTrue(mtpForEmptyNSP.uploaded.isEmpty)

        let emptyOVL = root.appendingPathComponent("empty-nxsync.ovl")
        try Data().write(to: emptyOVL)
        let emptyOVLOpts = SwitchDeployOptions(
            mode: .updateExisting(deviceID: idA, overwriteIdentityConfig: false),
            deviceID: idA, deviceName: "Switch A", linkKeyHex: keyA,
            sysmoduleNSP: nsp, toolboxJSON: toolbox, overlayOVL: emptyOVL
        )
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: emptyOVLOpts, transport: mtpForEmptyNSP))
        XCTAssertFalse(mtpForEmptyNSP.connected)
        XCTAssertTrue(mtpForEmptyNSP.uploaded.isEmpty)

        // CR-21: Hard post-write checks fail on same-size unreplaced file (SHA-256 mismatch), 0-byte/truncated entry, Walk error, or missing entry
        let nspBytes = try Data(contentsOf: nsp)
        let sameSizeOldNSP = Data(repeating: 0x55, count: nspBytes.count)
        let mtpSameSizeStale = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID, SwitchDeployer.sysmoduleRemoteNSP])
        mtpSameSizeStale.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpSameSizeStale.overrideReadBackData[SwitchDeployer.sysmoduleRemoteNSP] = sameSizeOldNSP
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpSameSizeStale))

        let mtpZeroByteUpload = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID])
        mtpZeroByteUpload.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpZeroByteUpload.overrideListedSizes[SwitchDeployer.sysmoduleRemoteNSP] = 0
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpZeroByteUpload))

        let mtpWalkFail = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID])
        mtpWalkFail.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpWalkFail.failListDirs.insert((SwitchDeployer.sysmoduleRemoteNSP as NSString).deletingLastPathComponent)
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpWalkFail))

        let mtpMissingWalkEntry = StubMTPTransport(existingPaths: [SwitchDeployer.configRemoteDeviceID])
        mtpMissingWalkEntry.remoteTextFiles[SwitchDeployer.configRemoteDeviceID] = idA + "\n"
        mtpMissingWalkEntry.hideFromListPaths.insert(SwitchDeployer.sysmoduleRemoteNSP)
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: updateOptsAWithOvl, transport: mtpMissingWalkEntry))

        // DownloadFiles staging fixture covering flat name, nested path, and 64 KiB cap
        let dlFlatDir = root.appendingPathComponent("kalam-dl-flat", isDirectory: true)
        try fm.createDirectory(at: dlFlatDir, withIntermediateDirectories: true)
        try Data((idA + "\n").utf8).write(to: dlFlatDir.appendingPathComponent("device_id"))
        XCTAssertEqual(
            try OpenMTPKalamTransport.readDownloadedSmallFile(in: dlFlatDir, remotePath: SwitchDeployer.configRemoteDeviceID),
            idA + "\n"
        )
        let dlNestedDir = root.appendingPathComponent("kalam-dl-nested", isDirectory: true)
        try fm.createDirectory(at: dlNestedDir.appendingPathComponent("config/nxsync"), withIntermediateDirectories: true)
        try Data((idB + "\n").utf8).write(to: dlNestedDir.appendingPathComponent("config/nxsync/device_id"))
        XCTAssertEqual(
            try OpenMTPKalamTransport.readDownloadedSmallFile(in: dlNestedDir, remotePath: SwitchDeployer.configRemoteDeviceID),
            idB + "\n"
        )
        let dlOversizeDir = root.appendingPathComponent("kalam-dl-oversize", isDirectory: true)
        try fm.createDirectory(at: dlOversizeDir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 70 * 1024).write(to: dlOversizeDir.appendingPathComponent("device_id"))
        XCTAssertThrowsError(try OpenMTPKalamTransport.readDownloadedSmallFile(in: dlOversizeDir, remotePath: SwitchDeployer.configRemoteDeviceID))

        // CR-21: fileExists error aborts deployment with zero writes or mkdir
        let failingMTP = StubMTPTransport()
        failingMTP.failFileExistsPaths.insert(SwitchDeployer.ovlLoaderPath)
        XCTAssertThrowsError(try SwitchDeployer.deployViaMTP(options: optsA, transport: failingMTP))
        XCTAssertTrue(failingMTP.uploaded.isEmpty)
        XCTAssertTrue(failingMTP.createdDirs.isEmpty)

        // 5. CR-02: Resolving frontend-ios + SwitchSaveSync from packaged resource tree outside checkout
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // NXCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // frontend
            .deletingLastPathComponent() // repo root
        let isoRes = root.appendingPathComponent("isolated-resources", isDirectory: true)
        try fm.createDirectory(at: isoRes, withIntermediateDirectories: true)

        // frontend-ios without SwitchSaveSync must be rejected by ShellInstall.shellPackage
        let onlyIosRes = root.appendingPathComponent("incomplete-resources", isDirectory: true)
        try fm.createDirectory(at: onlyIosRes.appendingPathComponent("frontend-ios"), withIntermediateDirectories: true)
        try fm.copyItem(
            at: repoRoot.appendingPathComponent("frontend-ios/Package.swift"),
            to: onlyIosRes.appendingPathComponent("frontend-ios/Package.swift")
        )
        XCTAssertNil(ShellInstall.shellPackage(resources: onlyIosRes.path, repo: ""))
        XCTAssertEqual(
            ShellInstall.shellPackage(resources: onlyIosRes.path, repo: repoRoot.path),
            repoRoot.appendingPathComponent("frontend-ios").path
        )

        // Copy full frontend-ios + SwitchSaveSync outside checkout and verify ShellInstall and swift package describe succeed
        for pkgName in ["frontend-ios", "SwitchSaveSync"] {
            let src = repoRoot.appendingPathComponent(pkgName)
            let dst = isoRes.appendingPathComponent(pkgName)
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            let rsync = Process()
            rsync.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
            rsync.arguments = ["-a", "--exclude", ".build", "--exclude", ".swiftpm", src.path + "/", dst.path + "/"]
            try rsync.run()
            rsync.waitUntilExit()
            XCTAssertEqual(rsync.terminationStatus, 0)
        }
        let resolvedPkg = ShellInstall.shellPackage(resources: isoRes.path, repo: "")
        XCTAssertEqual(resolvedPkg, isoRes.appendingPathComponent("frontend-ios").path)

        let describe = Process()
        describe.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        describe.arguments = ["package", "--package-path", isoRes.appendingPathComponent("frontend-ios").path, "describe", "--type", "json"]
        let descPipe = Pipe()
        describe.standardOutput = descPipe
        try describe.run()
        describe.waitUntilExit()
        XCTAssertEqual(describe.terminationStatus, 0)
        let descJSON = try JSONSerialization.jsonObject(with: descPipe.fileHandleForReading.readDataToEndOfFile()) as? [String: Any]
        let targets = (descJSON?["targets"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        XCTAssertTrue(targets.contains("ShellHost"))
    }

    /// Verifies direct "Push to this Switch":
    /// 1) Routine path skips wireless pull-back on a local miss and proceeds.
    /// 2) Force overwrite aborts on pull-back failure and prunes to 10 on success.
    func testDirectPushToSwitchBacksUpExistingSwitchSaveAbortsOnPullFailureAndPrunesOnlyAfterCommit() throws {
        let fm = FileManager.default
        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg-direct-push-bkp", isDirectory: true))
        let dev = SwitchDeviceRecord(
            deviceID: "fedcba9876543210",
            deviceName: "Switch OLED",
            model: "Switch OLED",
            linkKeyHex: LinkKey.generateRandom().hexString,
            lastHost: "192.168.1.88"
        )
        try reg.upsertDevice(dev)

        let remoteSave = root.appendingPathComponent("remote-prepush/save", isDirectory: true)
        try fm.createDirectory(at: remoteSave, withIntermediateDirectories: true)
        try Data("existing-switch-progress".utf8).write(to: remoteSave.appendingPathComponent("slot.sav"))
        let remoteBundle = root.appendingPathComponent("remote-prepush.dmsync")
        let packedRemote = try XCTUnwrap(DMSyncArchive.packSave(save: remoteSave, titleID: titleID, device: "Switch OLED", to: remoteBundle))
        let remoteHash = try XCTUnwrap(packedRemote.snapshot.hash)

        let localSave = root.appendingPathComponent("local-push/save", isDirectory: true)
        try fm.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("new-mac-progress".utf8).write(to: localSave.appendingPathComponent("slot.sav"))

        let backupsRoot = CloudSaveArchive.backupsRoot(for: localSave)
        try fm.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        for i in 1...10 {
            let dir = backupsRoot.appendingPathComponent(String(format: "2026-03-%02d 09.00.00 switch", i)).appendingPathComponent("save")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("old-sw-\(i)".utf8).write(to: dir.appendingPathComponent("slot.sav"))
        }

        let transport = FakeSwitchTransport()
        transport.switchArchiveURL = remoteBundle
        transport.switchHash = remoteHash

        // 1. Routine manual push skips wireless pull-back on local miss even if pull would fail
        transport.failPull = true
        let routine = try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev, host: "192.168.1.88", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false },
            now: Date(timeIntervalSince1970: 1_798_210_000)
        )
        XCTAssertEqual(transport.pushedArchives.count, 1, "Routine manual push must skip wireless backup pull")
        XCTAssertFalse(routine.hash.isEmpty)
        let afterRoutine = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }
        XCTAssertEqual(afterRoutine.count, 10)
        XCTAssertTrue(afterRoutine.contains("2026-03-01 09.00.00 switch"))

        // 2. Force overwrite aborts when pull-back fails
        transport.pushedArchives.removeAll()
        transport.switchHash = remoteHash
        transport.failPull = true
        XCTAssertThrowsError(try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev, host: "192.168.1.88", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false },
            now: Date(timeIntervalSince1970: 1_798_210_500),
            requireStrictPrePushBackup: true
        ))
        XCTAssertEqual(transport.pushedArchives.count, 0, "Strict overwrite must abort if pre-push Switch backup pull fails")

        // 3. Force overwrite backs up existing Switch save, pushes, and prunes to 10
        transport.failPull = false
        transport.switchHash = remoteHash
        let pushed = try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev, host: "192.168.1.88", titleID: titleID, localSave: localSave,
            includeDevice: true, registry: reg, transport: transport, isMacGameRunning: { false },
            now: Date(timeIntervalSince1970: 1_798_211_000),
            requireStrictPrePushBackup: true
        )
        XCTAssertEqual(transport.pushedArchives.count, 1)
        XCTAssertEqual(transport.pushedArchives[0].expectedHash, remoteHash)
        XCTAssertFalse(pushed.hash.isEmpty)

        let afterOK = try fm.contentsOfDirectory(atPath: backupsRoot.path).filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }.sorted()
        XCTAssertEqual(afterOK.count, 10)
        XCTAssertFalse(afterOK.contains("2026-03-01 09.00.00 switch"))
        let newest = try XCTUnwrap(afterOK.last)
        XCTAssertEqual(
            try Data(contentsOf: backupsRoot.appendingPathComponent(newest).appendingPathComponent("save/slot.sav")),
            Data("existing-switch-progress".utf8)
        )
    }
}
