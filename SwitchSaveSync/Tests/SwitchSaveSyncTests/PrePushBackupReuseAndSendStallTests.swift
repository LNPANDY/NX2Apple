import Darwin
import Foundation
import XCTest
@testable import SwitchSaveSync

final class PrePushBackupReuseAndSendStallTests: XCTestCase {
    private var root: URL!
    private let titleID = "01008CF01BAAC000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx-r7-prepush-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // stall timeout is per client instance
        try? FileManager.default.removeItem(at: root)
    }

    private func writeSave(_ text: String, in saveDir: URL) throws {
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: saveDir.appendingPathComponent("slot1.sav"))
    }

    private func writeCloudArchive(_ text: String, to cloudFolder: URL) throws -> String {
        let stage = root.appendingPathComponent("pack-\(UUID().uuidString)/save", isDirectory: true)
        try writeSave(text, in: stage)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)
        let packed = try XCTUnwrap(DMSyncArchive.writeAtomically(save: stage, titleID: titleID, device: "Mac", to: cloudFile))
        return try XCTUnwrap(packed.snapshot.hash)
    }

    private func makePaired() throws -> (MockSwitchServer, SwitchDeviceRegistry, URL, URL, LinkKey, String) {
        let key = LinkKey.generateRandom()
        let deviceID = "aabbccddeeff0011"
        let server = try MockSwitchServer(
            deviceID: deviceID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKey: key, savesRoot: root.appendingPathComponent("srv", isDirectory: true)
        )
        server.start()
        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg", isDirectory: true))
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch Lite", model: "Switch Lite",
            linkKeyHex: key.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))
        let cloudFolder = root.appendingPathComponent("icloud", isDirectory: true)
        let backupsRoot = root.appendingPathComponent("game-save-backups", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: backupsRoot, withIntermediateDirectories: true)
        return (server, reg, cloudFolder, backupsRoot, key, deviceID)
    }

    func testReuseVerifiedLocalBackupSkipsWirelessPull() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder)
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )

        let switchHash = try XCTUnwrap(DMSyncArchive.scanLocal(save: server.saveFolder(for: titleID))?.snapshot.hash)
        let backupDir = backupsRoot.appendingPathComponent("2026-04-01 08.00.00 switch", isDirectory: true)
        try writeSave("switch-v1", in: backupDir.appendingPathComponent("save", isDirectory: true))
        XCTAssertEqual(PrePushSwitchBackup.recomputedHash(ofBackupDirectory: backupDir, includeDevice: true), switchHash)

        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        let diag = SyncDiagnosticLog(logFileURL: root.appendingPathComponent("diag-reuse.log"))
        let pullsBefore = server.pullCount
        let outcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_300_000) }),
            diagLog: diag,
            allowSkippingRoutineWirelessBackup: true
        )
        guard case .pushedFromCloudToSwitch = outcome else {
            return XCTFail("Expected push after local backup reuse, got \(outcome)")
        }
        XCTAssertEqual(server.pullCount, pullsBefore, "Matching local backup must skip wireless backupPull")
        XCTAssertEqual(try String(contentsOf: server.saveFolder(for: titleID).appendingPathComponent("slot1.sav"), encoding: .utf8), "cloud-v2")
        let logText = diag.readCombinedText()
        XCTAssertTrue(logText.contains("\"backupSource\":\"reused_local\"") || logText.contains("\"backupSource\": \"reused_local\""), logText)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.path))
    }

    func testReuseVerifiedStartBackupSkipsWirelessPull() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder)
        let setupClient = SwitchSyncClient()
        _ = try setupClient.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: setupClient, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        setupClient.disconnect()
        if let enumerator = FileManager.default.enumerator(at: reg.rootDirectory, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "relay.dmsync" {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let switchHash = try XCTUnwrap(DMSyncArchive.scanLocal(save: server.saveFolder(for: titleID))?.snapshot.hash)
        let startDir = backupsRoot.appendingPathComponent("2026-04-04 08.00.00 start", isDirectory: true)
        try writeSave("switch-v1", in: startDir.appendingPathComponent("save", isDirectory: true))
        XCTAssertEqual(PrePushSwitchBackup.recomputedHash(ofBackupDirectory: startDir, includeDevice: true), switchHash)

        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        let diag = SyncDiagnosticLog(logFileURL: root.appendingPathComponent("diag-start-reuse.log"))
        let pullsBefore = server.pullCount
        let outcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_302_000) }),
            diagLog: diag,
            allowSkippingRoutineWirelessBackup: true
        )
        guard case .pushedFromCloudToSwitch = outcome else {
            return XCTFail("Expected push after start backup reuse, got \(outcome)")
        }
        XCTAssertEqual(server.pullCount, pullsBefore, "Matching start backup must skip wireless backupPull")
        XCTAssertTrue(diag.readCombinedText().contains("reused_local"), diag.readCombinedText())
    }

    func testSuccessfulPushRemembersRelayCopyForNextReuse() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder)
        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )

        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        let first = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_303_000) }),
            allowSkippingRoutineWirelessBackup: true
        )
        guard case .pushedFromCloudToSwitch(let pushedHash, _, _) = first else {
            return XCTFail("Expected first push, got \(first)")
        }
        let relay = try XCTUnwrap(
            FileManager.default.enumerator(at: reg.rootDirectory, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .first(where: { $0.lastPathComponent == "relay.dmsync" })
        )
        XCTAssertEqual(DMSyncArchive.readArchive(at: relay, into: nil)?.snapshot.hash, pushedHash)

        if let names = try? FileManager.default.contentsOfDirectory(atPath: backupsRoot.path) {
            for name in names where SwitchSaveBackup.isAutoBackupName(name, side: "switch")
                || SwitchSaveBackup.isAutoBackupName(name, side: "start")
                || SwitchSaveBackup.isAutoBackupName(name, side: "local") {
                try? FileManager.default.removeItem(at: backupsRoot.appendingPathComponent(name))
            }
        }

        _ = try writeCloudArchive("cloud-v3", to: cloudFolder)
        let diag = SyncDiagnosticLog(logFileURL: root.appendingPathComponent("diag-remember.log"))
        let pullsBefore = server.pullCount
        let second = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_303_100) }),
            diagLog: diag,
            allowSkippingRoutineWirelessBackup: true
        )
        guard case .pushedFromCloudToSwitch = second else {
            return XCTFail("Expected second push after remembered relay copy, got \(second)")
        }
        XCTAssertEqual(server.pullCount, pullsBefore, "Remembered post-push relay copy must skip wireless backupPull")
        XCTAssertTrue(diag.readCombinedText().contains("reused_local"), diag.readCombinedText())
        XCTAssertEqual(try String(contentsOf: server.saveFolder(for: titleID).appendingPathComponent("slot1.sav"), encoding: .utf8), "cloud-v3")
    }

    func testMissingCorruptOrMismatchedLocalCopySkipsRoutineWirelessPull() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder)
        let setupClient = SwitchSyncClient()
        _ = try setupClient.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: setupClient, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        setupClient.disconnect()
        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        if let enumerator = FileManager.default.enumerator(at: reg.rootDirectory, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "relay.dmsync" {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let mismatch = backupsRoot.appendingPathComponent("2026-04-02 08.00.00 switch", isDirectory: true)
        try writeSave("other-save", in: mismatch.appendingPathComponent("save", isDirectory: true))
        let corrupt = backupsRoot.appendingPathComponent("2026-04-02 08.00.01 switch", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt.appendingPathComponent("save", isDirectory: true), withIntermediateDirectories: true)
        try Data("not-a-valid-save".utf8).write(to: corrupt.appendingPathComponent("save/slot1.sav"))
        try FileManager.default.removeItem(at: corrupt.appendingPathComponent("save/slot1.sav"))

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        let diag = SyncDiagnosticLog(logFileURL: root.appendingPathComponent("diag-fallback.log"))
        let outcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_301_000) }),
            diagLog: diag,
            allowSkippingRoutineWirelessBackup: true
        )
        guard case .pushedFromCloudToSwitch = outcome else {
            return XCTFail("Expected routine push after skipping wireless backup pull, got \(outcome)")
        }
        XCTAssertEqual(server.pullCount, 0, "Routine miss must not issue purpose=backup pull")
        let logText = diag.readCombinedText()
        XCTAssertTrue(logText.contains("skipped_routine_pull"), logText)
        XCTAssertEqual(try String(contentsOf: server.saveFolder(for: titleID).appendingPathComponent("slot1.sav"), encoding: .utf8), "cloud-v2")
    }

    func testPreferCloudOverwriteStillPullsWhenLocalCopyMisses() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder)
        let setupClient = SwitchSyncClient()
        _ = try setupClient.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: setupClient, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        setupClient.disconnect()
        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        try writeSave("switch-other", in: server.saveFolder(for: titleID))
        if let enumerator = FileManager.default.enumerator(at: reg.rootDirectory, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "relay.dmsync" {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        let diag = SyncDiagnosticLog(logFileURL: root.appendingPathComponent("diag-prefer-cloud.log"))
        let outcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, resolution: .preferCloud, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot, now: { Date(timeIntervalSince1970: 1_798_304_000) }),
            diagLog: diag,
            allowSkippingRoutineWirelessBackup: true
        )
        guard case .pushedFromCloudToSwitch = outcome else {
            return XCTFail("Expected preferCloud overwrite after wireless backup pull, got \(outcome)")
        }
        XCTAssertGreaterThanOrEqual(server.pullCount, 1)
        XCTAssertTrue(diag.readCombinedText().contains("pulled_from_switch"), diag.readCombinedText())
        XCTAssertEqual(try String(contentsOf: server.saveFolder(for: titleID).appendingPathComponent("slot1.sav"), encoding: .utf8), "cloud-v2")
        let newest = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: backupsRoot.path)
                .filter { SwitchSaveBackup.isAutoBackupName($0, side: "switch") }
                .sorted(by: SwitchSaveBackup.compareBackupNames)
                .last
        )
        XCTAssertEqual(
            try String(contentsOf: backupsRoot.appendingPathComponent(newest).appendingPathComponent("save/slot1.sav"), encoding: .utf8),
            "switch-other"
        )
    }

    func testPreferCloudOverwriteAbortsWhenWirelessBackupPullFails() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        if let enumerator = FileManager.default.enumerator(at: reg.rootDirectory, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "relay.dmsync" {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        let saveFolder = server.saveFolder(for: titleID)
        server.onBeforePullPack = {
            try? FileManager.default.removeItem(at: saveFolder)
        }
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, resolution: .preferCloud, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot),
            allowSkippingRoutineWirelessBackup: true
        ))
        XCTAssertNotEqual(
            try? String(contentsOf: saveFolder.appendingPathComponent("slot1.sav"), encoding: .utf8),
            "cloud-v2"
        )
    }

    func testBackupFailureStillAbortsPushWhenReusingLocalCopy() throws {
        let (server, reg, cloudFolder, backupsRoot, key, deviceID) = try makePaired()
        defer { server.stop() }

        try writeSave("switch-v1", in: server.saveFolder(for: titleID))
        _ = try writeCloudArchive("switch-v1", to: cloudFolder)
        let setupClient = SwitchSyncClient()
        _ = try setupClient.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        _ = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: setupClient, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(backupsRoot: backupsRoot)
        )
        setupClient.disconnect()
        _ = try writeCloudArchive("cloud-v2", to: cloudFolder)
        let backupDir = backupsRoot.appendingPathComponent("2026-04-03 08.00.00 switch", isDirectory: true)
        try writeSave("switch-v1", in: backupDir.appendingPathComponent("save", isDirectory: true))

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: key, clientName: "Mac", expectedDeviceID: deviceID)
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, directionPolicy: .bidirectional,
            backupHooks: SwitchSyncBackupHooks(
                backupsRoot: backupsRoot,
                beforeSwitchBackupWrite: { _ in throw CocoaError(.fileWriteNoPermission) }
            ),
            allowSkippingRoutineWirelessBackup: true
        ))
        XCTAssertEqual(try String(contentsOf: server.saveFolder(for: titleID).appendingPathComponent("slot1.sav"), encoding: .utf8), "switch-v1")
        XCTAssertEqual(server.pullCount, 0)
    }

    func testStalledSendTimesOutAndClosesHalfOpenSocket() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let writer = fds[0]
        let reader = fds[1]
        defer { Darwin.close(reader) }

        var sndbuf: Int32 = 2048
        _ = setsockopt(writer, SOL_SOCKET, SO_SNDBUF, &sndbuf, socklen_t(MemoryLayout<Int32>.size))

        let client = SwitchSyncClient()
        client.attachConnectedSocketForTesting(writer)
        client.sendStallTimeoutSeconds = 1.2

        let payload = Data(repeating: 0x5A, count: 256 * 1024)
        let started = Date()
        XCTAssertThrowsError(try client.writeAllForTesting(payload)) { error in
            let text = String(describing: error)
            XCTAssertTrue(text.contains("stalled") || text.contains("send()"), text)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4.0)
        XCTAssertFalse(client.isConnected)
    }

    func testSlowButProgressingSendCompletes() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let writer = fds[0]
        let reader = fds[1]

        let client = SwitchSyncClient()
        client.attachConnectedSocketForTesting(writer)
        client.sendStallTimeoutSeconds = 1.5

        let payload = Data(repeating: 0x11, count: 32 * 1024)
        let readerThread = Thread {
            var remaining = payload.count
            var buf = [UInt8](repeating: 0, count: 1024)
            while remaining > 0 {
                let n = Darwin.recv(reader, &buf, min(buf.count, remaining), 0)
                if n <= 0 { break }
                remaining -= n
                Thread.sleep(forTimeInterval: 0.02)
            }
            Darwin.close(reader)
        }
        readerThread.start()
        XCTAssertNoThrow(try client.writeAllForTesting(payload))
        client.disconnect()
    }

    func testDefaultReadStallTimeoutIsCompact() {
        let client = SwitchSyncClient()
        XCTAssertEqual(client.controlReadTimeoutSeconds, 25)
        XCTAssertEqual(client.readStallTimeoutSeconds, 6)
        XCTAssertTrue(SwitchSyncError.ioFailed("recv() stalled: no progress for 6s").isTransportFailure)
        XCTAssertTrue(SwitchSyncError.ioFailed("send() stalled: no progress for 18s").isTransportFailure)
    }

    private static func sendTestFrame(fd: Int32, type: NXSyncMessageType, seq: UInt32, payload: Data) -> Bool {
        let hdr = NXSyncFrameHeader(type: type, flags: [], seq: seq, payloadLength: UInt32(payload.count))
        var frame = hdr.encode()
        frame.append(payload)
        return frame.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < frame.count {
                let n = Darwin.send(fd, base.advanced(by: offset), frame.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private static func readTestRequestHeader(fd: Int32) -> NXSyncFrameHeader? {
        func readN(_ count: Int) -> Data? {
            var data = Data(count: count)
            var offset = 0
            let ok = data.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while offset < count {
                    let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                    if n <= 0 { return false }
                    offset += n
                }
                return true
            }
            return ok ? data : nil
        }
        guard let rawHdr = readN(NXSyncConstants.frameHeaderBytes),
              let hdr = NXSyncFrameHeader.decode(rawHdr) else { return nil }
        if hdr.payloadLength > 0, readN(Int(hdr.payloadLength)) == nil { return nil }
        return hdr
    }

    func testPullWaitsForSlowMetaAndDoneWithoutTrippingDataChunkStall() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-r11-meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let saveDir = tmp.appendingPathComponent("save", isDirectory: true)
        try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        try Data("echoes-r11-payload".utf8).write(to: saveDir.appendingPathComponent("slot00.sav"))
        let sourceArchive = tmp.appendingPathComponent("source.dmsync")
        let packed = try XCTUnwrap(DMSyncArchive.packSave(save: saveDir, titleID: "01008CF01BAAC000", device: "Switch", to: sourceArchive, includeDevice: false))
        let archiveData = try Data(contentsOf: sourceArchive)
        let archiveHash = try XCTUnwrap(packed.snapshot.hash)

        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let serverFD = fds[1]

        let serverThread = Thread {
            defer { Darwin.close(serverFD) }
            guard let reqHdr = Self.readTestRequestHeader(fd: serverFD), reqHdr.type == .pullSave else { return }
            // Simulate slow post-exit Switch packing: exceeds dataChunk readStallTimeoutSeconds (0.5s) but stays below controlReadTimeoutSeconds (3.0s)
            Thread.sleep(forTimeInterval: 0.9)
            let meta = PullSaveMeta(titleID: "01008CF01BAAC000", hash: archiveHash, saved: 1_798_374_800, files: UInt32(packed.files), archiveBytes: UInt64(archiveData.count))
            guard let metaData = try? JSONEncoder().encode(meta),
                  Self.sendTestFrame(fd: serverFD, type: .pullSaveMeta, seq: reqHdr.seq, payload: metaData) else { return }
            guard Self.sendTestFrame(fd: serverFD, type: .dataChunk, seq: reqHdr.seq, payload: archiveData) else { return }
            // Waiting for pullSaveDone after bytes arrive also uses the generous control frame timeout
            Thread.sleep(forTimeInterval: 0.9)
            let done = PullSaveDone(hash: archiveHash, archiveBytes: UInt64(archiveData.count), generation: 36)
            guard let doneData = try? JSONEncoder().encode(done) else { return }
            _ = Self.sendTestFrame(fd: serverFD, type: .pullSaveDone, seq: reqHdr.seq, payload: doneData)
        }
        serverThread.start()

        let client = SwitchSyncClient()
        client.attachConnectedSocketForTesting(clientFD)
        client.readStallTimeoutSeconds = 0.5
        client.controlReadTimeoutSeconds = 3.0

        let destURL = tmp.appendingPathComponent("pulled.dmsync")
        let (result, done) = try client.pullSave(titleID: "01008CF01BAAC000", includeDevice: false, to: destURL)
        XCTAssertEqual(result.snapshot.hash, archiveHash)
        XCTAssertEqual(done.generation, 36)
        client.disconnect()
    }

    func testPullTimesOutQuicklyWhenDataChunkStalls() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-r11-stall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        defer { Darwin.close(serverFD) }

        let serverThread = Thread {
            guard let reqHdr = Self.readTestRequestHeader(fd: serverFD), reqHdr.type == .pullSave else { return }
            let meta = PullSaveMeta(titleID: "01008CF01BAAC000", hash: String(repeating: "a", count: 32), saved: 1_798_374_800, files: 1, archiveBytes: 4096)
            guard let metaData = try? JSONEncoder().encode(meta),
                  Self.sendTestFrame(fd: serverFD, type: .pullSaveMeta, seq: reqHdr.seq, payload: metaData) else { return }
            _ = Self.sendTestFrame(fd: serverFD, type: .dataChunk, seq: reqHdr.seq, payload: Data(repeating: 0x42, count: 512))
            // Leave the stream half-open to verify dataChunk reads still time out fast at 0.8s (default 6s) instead of controlReadTimeoutSeconds (5.0s)
        }
        serverThread.start()

        let client = SwitchSyncClient()
        client.attachConnectedSocketForTesting(clientFD)
        client.readStallTimeoutSeconds = 0.8
        client.controlReadTimeoutSeconds = 5.0

        let started = Date()
        let destURL = tmp.appendingPathComponent("stalled.dmsync")
        XCTAssertThrowsError(try client.pullSave(titleID: "01008CF01BAAC000", includeDevice: false, to: destURL)) { error in
            let text = String(describing: error)
            XCTAssertTrue(text.contains("recv() stalled"), text)
            XCTAssertEqual((error as? SwitchSyncError)?.isTransportFailure, true)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
        XCTAssertFalse(client.isConnected)
    }

    func testStalledReadTimesOutAndClosesHalfOpenSocket() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let writer = fds[0]
        let reader = fds[1]
        defer { Darwin.close(writer) }

        let client = SwitchSyncClient()
        client.attachConnectedSocketForTesting(reader)
        client.setActiveReadStallTimeoutForTesting(1.0)

        let started = Date()
        XCTAssertThrowsError(try client.readExactForTesting(64)) { error in
            let text = String(describing: error)
            XCTAssertTrue(text.contains("stalled") || text.contains("recv()"), text)
            if let syncErr = error as? SwitchSyncError {
                XCTAssertTrue(syncErr.isTransportFailure)
            } else {
                XCTFail("Expected SwitchSyncError, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3.5)
        XCTAssertFalse(client.isConnected)
    }

    func testSlowButProgressingReadCompletes() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let writer = fds[0]
        let reader = fds[1]

        let client = SwitchSyncClient()
        client.attachConnectedSocketForTesting(reader)
        client.setActiveReadStallTimeoutForTesting(0.8)

        let payload = Data((0..<(4 * 1024)).map { UInt8($0 & 0xFF) })
        let writerThread = Thread {
            var offset = 0
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while offset < payload.count {
                    let step = min(256, payload.count - offset)
                    let n = Darwin.send(writer, base.advanced(by: offset), step, 0)
                    if n <= 0 { break }
                    offset += n
                    Thread.sleep(forTimeInterval: 0.08)
                }
            }
            Darwin.close(writer)
        }
        writerThread.start()

        let received = try client.readExactForTesting(payload.count)
        XCTAssertEqual(received, payload)
        client.disconnect()
    }
}
