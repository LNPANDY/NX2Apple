import Foundation
import SwitchSaveSync
import XCTest
@testable import NXCore

private final class B02FakeTransport: SwitchSyncClientTransport, @unchecked Sendable {
    var switchHash: String = ""
    var switchSaved: Int64 = 1_798_341_502
    var switchArchiveURL: URL?
    var queryCalls = 0
    var pullCalls = 0
    var lastPullPurpose: String?
    var pushCalls = 0

    func discover(knownHosts: [String], timeout: TimeInterval) -> [DiscoveredSwitch] { [] }

    func queryTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool) throws -> (response: QuerySavesResponse, item: SaveStatusItem) {
        queryCalls += 1
        let item = SaveStatusItem(
            titleID: titleID,
            exists: !switchHash.isEmpty,
            busy: false,
            hash: switchHash,
            saved: switchSaved,
            size: 128,
            files: 1,
            error: ""
        )
        return (QuerySavesResponse(runningTitle: "", generation: 2, paused: false, items: [item]), item)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, purpose: String?, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        lastPullPurpose = purpose
        return try pullTitle(device: device, host: host, titleID: titleID, includeDevice: includeDevice, to: destinationURL)
    }

    func pullTitle(device: SwitchDeviceRecord, host: String, titleID: String, includeDevice: Bool, to destinationURL: URL) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        pullCalls += 1
        guard let src = switchArchiveURL else { throw SwitchSyncError.notFound("no fixture") }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.copyItem(at: src, to: destinationURL)
        let res = try XCTUnwrap(DMSyncArchive.readArchive(at: destinationURL, into: nil))
        return (res, PullSaveDone(hash: res.snapshot.hash ?? "", archiveBytes: res.bytes, generation: 2))
    }

    func pushTitle(device: SwitchDeviceRecord, host: String, titleID: String, archiveURL: URL, expectedHash: String, includeDevice: Bool) throws -> PushSaveOK {
        pushCalls += 1
        let res = try XCTUnwrap(DMSyncArchive.readArchive(at: archiveURL, into: nil))
        return PushSaveOK(hash: res.canonicalNativeHash ?? (res.snapshot.hash ?? ""), generation: 3)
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
    ) throws -> SwitchTitleSyncOutcome { .alreadyInStep(hash: nil) }

    func resolveUserUID(device: SwitchDeviceRecord, host: String, registry: SwitchDeviceRegistry?) throws -> String {
        device.preferredUserUID ?? "10000160185ab0125654a00992e18a91"
    }
}

final class SwitchSyncB01B02DiagnosticsTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b01b02-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    /// Builds a DMSYNC1 archive with entry mtime=0 and header saved=headerSaved (simulating Switch HOS zero-mtime saves).
    private func makeZeroMtimeArchive(fileContent: Data, headerSaved: Int64, titleID: String, to dest: URL) throws -> String {
        let saveDir = tmp.appendingPathComponent("src-\(UUID().uuidString)/save", isDirectory: true)
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        let file = saveDir.appendingPathComponent("slot00.bin")
        try fileContent.write(to: file)
        // Pack a normal archive, then rewrite entry mtime and header saved (hash excludes mtime bytes)
        _ = try XCTUnwrap(CloudSaveArchive.packSave(save: saveDir, titleID: titleID, device: "Switch Lite", to: dest, includeDevice: false))
        var raw = try Data(contentsOf: dest)
        // header saved at offset 48 (8 bytes LE)
        var s = headerSaved.littleEndian
        withUnsafeBytes(of: &s) { raw.replaceSubrange(48..<56, with: $0) }
        // zero every entry's mtime (headerBytes = 144)
        let entryCount = raw.subdata(in: 12..<16).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        var pos = 144
        for _ in 0..<entryCount {
            let kind = raw[pos]
            let pathLen = Int(raw.subdata(in: (pos + 2)..<(pos + 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian })
            let guestLen = Int(raw.subdata(in: (pos + 4)..<(pos + 6)).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self).littleEndian })
            let sz = Int(raw.subdata(in: (pos + 8)..<(pos + 16)).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian })
            raw.replaceSubrange((pos + 16)..<(pos + 24), with: Data(repeating: 0, count: 8))
            pos += 24 + pathLen + guestLen + (kind == 1 ? 0 : sz)
        }
        try raw.write(to: dest)
        let verified = try XCTUnwrap(CloudSaveArchive.readArchive(at: dest, into: nil))
        return try XCTUnwrap(verified.save.hash)
    }

    func testB01ZeroEntryMtimeFallsBackToHeaderSavedAndNeverEpochZero() throws {
        let headerSaved: Int64 = 1_798_341_502
        let arcURL = tmp.appendingPathComponent("switch-zero-mtime.dmsync")
        let expectedHash = try makeZeroMtimeArchive(fileContent: Data("eow-progress-v1".utf8), headerSaved: headerSaved, titleID: "01008CF01BAAC000", to: arcURL)

        // B11 hardening: keep entry mtime as 0 (unknown) when <= 0 instead of persisting header savedSec as local POSIX mtime.
        let out1 = tmp.appendingPathComponent("unpack-nxcore", isDirectory: true)
        let r1 = try XCTUnwrap(CloudSaveArchive.readArchive(at: arcURL, into: out1))
        XCTAssertEqual(r1.save.hash, expectedHash)
        let scan1 = try XCTUnwrap(CloudSaveCheck.localSave(save: out1.appendingPathComponent("save"), includeDevice: false))
        XCTAssertNil(scan1.saved)

        let out2 = tmp.appendingPathComponent("unpack-swsync", isDirectory: true)
        let r2 = try XCTUnwrap(DMSyncArchive.readArchive(at: arcURL, into: out2))
        XCTAssertEqual(r2.snapshot.hash, expectedHash)
        let attrs2 = try FileManager.default.attributesOfItem(atPath: out2.appendingPathComponent("save/slot00.bin").path)
        XCTAssertEqual(Int64((attrs2[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1), 0)
    }

    func testB01UnknownTimeArchiveAndLocalSaveReturnNilInsteadOfEpochZero() throws {
        let arcURL = tmp.appendingPathComponent("unknown-time.dmsync")
        let expectedHash = try makeZeroMtimeArchive(fileContent: Data("unknown-time-save".utf8), headerSaved: 0, titleID: "01008CF01BAAC000", to: arcURL)
        let out = tmp.appendingPathComponent("unpack-unknown", isDirectory: true)
        let res = try XCTUnwrap(CloudSaveArchive.readArchive(at: arcURL, into: out))
        XCTAssertEqual(res.save.hash, expectedHash)
        XCTAssertNil(res.save.saved)

        let scan = try XCTUnwrap(CloudSaveCheck.localSave(save: out.appendingPathComponent("save"), includeDevice: false))
        XCTAssertEqual(scan.hash, expectedHash)
        XCTAssertNil(scan.saved)

        let repacked = tmp.appendingPathComponent("repacked.dmsync")
        let repackRes = try XCTUnwrap(CloudSaveArchive.packSave(save: out.appendingPathComponent("save"), titleID: "01008CF01BAAC000", to: repacked, includeDevice: false))
        XCTAssertNil(repackRes.save.saved)
    }

    func testB02SameContentDirectPullShortCircuitsWithoutTransferOrBackup() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: tmp.appendingPathComponent("reg", isDirectory: true))
        let dev = SwitchDeviceRecord(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", linkKeyHex: String(repeating: "a", count: 64), lastHost: "127.0.0.1", lastPort: 45872, preferredUserUID: "10000160185ab0125654a00992e18a91")
        try reg.upsertDevice(dev)

        let localSave = tmp.appendingPathComponent("local/01008CF01BAAC000", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("same-save-data".utf8).write(to: localSave.appendingPathComponent("slot00.bin"))
        let localHash = try XCTUnwrap(CloudSaveCheck.localSave(save: localSave, includeDevice: false)?.hash)

        let transport = B02FakeTransport()
        transport.switchHash = localHash
        let diag = SyncDiagnosticLog(logFileURL: tmp.appendingPathComponent("diag.log"))

        let res = try SwitchSyncBridge.pullSwitchToMacLocalDetailed(
            device: dev,
            host: "127.0.0.1",
            titleID: "01008CF01BAAC000",
            localSave: localSave,
            includeDevice: false,
            registry: reg,
            transport: transport,
            isMacGameRunning: { false },
            diagLog: diag,
            opID: "test-b02-same"
        )
        XCTAssertTrue(res.skipped)
        XCTAssertNil(res.backupURL)
        XCTAssertEqual(res.hash, localHash)
        XCTAssertEqual(transport.queryCalls, 1)
        XCTAssertEqual(transport.pullCalls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: CloudSaveArchive.backupsRoot(for: localSave).path))
        XCTAssertTrue(diag.readCombinedText().contains("direct_pull_skipped_same_hash"))
    }

    func testB02DifferentContentDirectPullStillTransfersAndBacksUp() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: tmp.appendingPathComponent("reg2", isDirectory: true))
        let dev = SwitchDeviceRecord(deviceID: "91711d68b265b52a", deviceName: "Switch Lite", model: "Switch Lite", linkKeyHex: String(repeating: "a", count: 64), lastHost: "127.0.0.1", lastPort: 45872, preferredUserUID: "10000160185ab0125654a00992e18a91")
        try reg.upsertDevice(dev)

        let localSave = tmp.appendingPathComponent("local2/01008CF01BAAC000", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("old-local-save".utf8).write(to: localSave.appendingPathComponent("slot00.bin"))

        let swArchive = tmp.appendingPathComponent("new-sw.dmsync")
        let swHash = try makeZeroMtimeArchive(fileContent: Data("new-switch-save".utf8), headerSaved: 1_798_341_502, titleID: "01008CF01BAAC000", to: swArchive)

        let transport = B02FakeTransport()
        transport.switchHash = swHash
        transport.switchArchiveURL = swArchive

        let res = try SwitchSyncBridge.pullSwitchToMacLocalDetailed(
            device: dev,
            host: "127.0.0.1",
            titleID: "01008CF01BAAC000",
            localSave: localSave,
            includeDevice: false,
            registry: reg,
            transport: transport,
            isMacGameRunning: { false }
        )
        XCTAssertFalse(res.skipped)
        XCTAssertNotNil(res.backupURL)
        XCTAssertEqual(res.hash, swHash)
        XCTAssertEqual(transport.pullCalls, 1)
        let extracted = try Data(contentsOf: localSave.appendingPathComponent("slot00.bin"))
        XCTAssertEqual(extracted, Data("new-switch-save".utf8))
    }

    func testDiagnosticLogRedactsSecretsAndRotates() throws {
        let logURL = tmp.appendingPathComponent("diag/test.log")
        let diag = SyncDiagnosticLog(logFileURL: logURL, maxFileBytes: 4 * 1024)
        let fakeSecret = String(repeating: "ab", count: 32) // 64 hex
        diag.record(
            component: "test",
            event: "pairing_event",
            opID: "op-1",
            trigger: "manual",
            durationMs: 42,
            fields: [
                "link_key": fakeSecret,
                "pin_code": "123456",
                "note": "key=\(fakeSecret) pin=654321",
                "hash": fakeSecret
            ]
        )
        let text = diag.readCombinedText()
        XCTAssertFalse(text.contains(fakeSecret))
        XCTAssertFalse(text.contains("123456"))
        XCTAssertFalse(text.contains("654321"))
        XCTAssertTrue(text.contains("<redacted>"))
        XCTAssertTrue(text.contains("abababababab.."))

        for i in 0..<80 {
            diag.record(component: "test", event: "rotate_\(i)", fields: ["payload_info": String(repeating: "x", count: 120)])
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: diag.rotatedLogFileURL.path))
        let exportURL = tmp.appendingPathComponent("exported/diag.log")
        try diag.export(to: exportURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
    }

    func testB13DirectPushSkipsRoutineBackupPullAndRecordsPhaseTimings() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: tmp.appendingPathComponent("reg-b13", isDirectory: true))
        let dev = SwitchDeviceRecord(
            deviceID: "91711d68b265b52a",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: String(repeating: "a", count: 64),
            lastHost: "127.0.0.1",
            lastPort: 45872,
            preferredUserUID: "10000160185ab0125654a00992e18a91"
        )
        try reg.upsertDevice(dev)

        let localSave = tmp.appendingPathComponent("local-b13/01008CF01BAAC000", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("new-local-save".utf8).write(to: localSave.appendingPathComponent("slot00.bin"))

        let oldSwArchive = tmp.appendingPathComponent("old-sw-b13.dmsync")
        let oldSwHash = try makeZeroMtimeArchive(fileContent: Data("old-switch-save".utf8), headerSaved: 1_798_341_502, titleID: "01008CF01BAAC000", to: oldSwArchive)

        let transport = B02FakeTransport()
        transport.switchHash = oldSwHash
        transport.switchArchiveURL = oldSwArchive
        let diag = SyncDiagnosticLog(logFileURL: tmp.appendingPathComponent("diag-b13.log"))

        let res = try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev,
            host: "127.0.0.1",
            titleID: "01008CF01BAAC000",
            localSave: localSave,
            includeDevice: false,
            registry: reg,
            transport: transport,
            isMacGameRunning: { false },
            diagLog: diag,
            opID: "test-b13-push"
        )
        XCTAssertEqual(res.generation, 3)
        XCTAssertEqual(transport.pullCalls, 0)
        XCTAssertNil(transport.lastPullPurpose)
        XCTAssertEqual(transport.pushCalls, 1)
        let logText = diag.readCombinedText()
        XCTAssertTrue(logText.contains("\"direct_push_applied\""), logText)
        XCTAssertTrue(logText.contains("skipped_routine_pull"), logText)
        XCTAssertTrue(logText.contains("\"queryMs\""), logText)
        XCTAssertTrue(logText.contains("\"packMs\""), logText)
        XCTAssertTrue(logText.contains("\"backupPullMs\""), logText)
        XCTAssertTrue(logText.contains("\"backupUnpackMs\""), logText)
        XCTAssertTrue(logText.contains("\"pushTransferMs\""), logText)
    }

    func testDirectPushReusesVerifiedStartBackupWithoutWirelessPull() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: tmp.appendingPathComponent("reg-r8-manual", isDirectory: true))
        let dev = SwitchDeviceRecord(
            deviceID: "91711d68b265b52a",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: String(repeating: "a", count: 64),
            lastHost: "127.0.0.1",
            lastPort: 45872,
            preferredUserUID: "10000160185ab0125654a00992e18a91"
        )
        try reg.upsertDevice(dev)

        let localSave = tmp.appendingPathComponent("local-r8/01008CF01BAAC000", isDirectory: true)
        try FileManager.default.createDirectory(at: localSave, withIntermediateDirectories: true)
        try Data("new-local-save".utf8).write(to: localSave.appendingPathComponent("slot00.bin"))

        let oldSwArchive = tmp.appendingPathComponent("old-sw-r8.dmsync")
        let oldSwHash = try makeZeroMtimeArchive(fileContent: Data("old-switch-save".utf8), headerSaved: 1_798_341_502, titleID: "01008CF01BAAC000", to: oldSwArchive)

        let startDir = CloudSaveArchive.backupsRoot(for: localSave).appendingPathComponent("2026-04-05 08.00.00 start", isDirectory: true)
        try FileManager.default.createDirectory(at: startDir.appendingPathComponent("save", isDirectory: true), withIntermediateDirectories: true)
        XCTAssertNotNil(try DMSyncArchive.extractVerifiedArchive(at: oldSwArchive, into: startDir, fileManager: .default))

        let transport = B02FakeTransport()
        transport.switchHash = oldSwHash
        transport.switchArchiveURL = oldSwArchive
        let diag = SyncDiagnosticLog(logFileURL: tmp.appendingPathComponent("diag-r8-manual.log"))

        let res = try SwitchSyncBridge.pushMacLocalToSwitch(
            device: dev,
            host: "127.0.0.1",
            titleID: "01008CF01BAAC000",
            localSave: localSave,
            includeDevice: false,
            registry: reg,
            transport: transport,
            isMacGameRunning: { false },
            diagLog: diag,
            opID: "test-r8-manual-reuse"
        )
        XCTAssertEqual(res.generation, 3)
        XCTAssertEqual(transport.pullCalls, 0)
        XCTAssertEqual(transport.pushCalls, 1)
        XCTAssertTrue(diag.readCombinedText().contains("reused_local"), diag.readCombinedText())
    }
}
