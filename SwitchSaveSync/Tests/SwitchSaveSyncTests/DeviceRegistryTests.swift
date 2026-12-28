import Foundation
import XCTest
@testable import SwitchSaveSync

final class DeviceRegistryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("switch-registry-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testDiscoveryPreservesSavedDeviceMetadata() throws {
        let registry = try SwitchDeviceRegistry(rootDirectory: root)
        let id = "1111222233334444"
        let renamedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try registry.upsertDevice(.init(deviceID: id, deviceName: "Living Room", model: "Switch OLED",
                                        linkKeyHex: LinkKey.generateRandom().hexString, updatedAt: renamedAt))
        let seenAt = renamedAt.addingTimeInterval(60)
        try registry.updateFromDiscovery(.init(deviceID: id, deviceName: "Switch", model: "Switch",
                                               host: "192.0.2.20", tcpPort: 45873, runningTitle: "",
                                               generation: 5, paused: false, discoveredAt: seenAt))

        let saved = try XCTUnwrap(SwitchDeviceRegistry(rootDirectory: root).device(id: id))
        XCTAssertEqual(saved.deviceName, "Living Room")
        XCTAssertEqual(saved.model, "Switch OLED")
        XCTAssertEqual(saved.updatedAt, renamedAt)
        XCTAssertEqual(saved.lastHost, "192.0.2.20")
        XCTAssertEqual(saved.lastPort, 45873)
        XCTAssertEqual(saved.lastSeen, seenAt)
        XCTAssertEqual(saved.lastGeneration, 5)
    }

    func testMultiSwitchIsolationAndSingleFileCloudPath() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let keyA = LinkKey.generateRandom()
        let keyB = LinkKey.generateRandom()

        let devA = SwitchDeviceRecord(
            deviceID: "1111222233334444",
            deviceName: "Living Room OLED",
            model: "Switch OLED",
            linkKeyHex: keyA.hexString,
            lastHost: "192.168.1.88"
        )
        let devB = SwitchDeviceRecord(
            deviceID: "aaaabbbbccccdddd",
            deviceName: "Travel Lite",
            model: "Switch Lite",
            linkKeyHex: keyB.hexString,
            lastHost: "172.20.10.4"
        )

        try reg.upsertDevice(devA)
        try reg.upsertDevice(devB)

        let tid = "0100F2C0115B6000"
        let relayA = reg.relayDirectory(deviceID: devA.deviceID, titleID: tid)
        let relayB = reg.relayDirectory(deviceID: devB.deviceID, titleID: tid)
        XCTAssertNotEqual(relayA, relayB)
        XCTAssertTrue(relayA.path.hasSuffix("switch-saves/1111222233334444/\(tid)"))
        XCTAssertTrue(relayB.path.hasSuffix("switch-saves/aaaabbbbccccdddd/\(tid)"))

        let metaA = RelayTitleMetadata(
            deviceID: devA.deviceID,
            titleID: tid,
            lastSyncedHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            files: 4,
            bytes: 4096
        )
        let metaB = RelayTitleMetadata(
            deviceID: devB.deviceID,
            titleID: tid,
            lastSyncedHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            files: 7,
            bytes: 8192
        )
        try reg.saveRelayMetadata(metaA)
        try reg.saveRelayMetadata(metaB)

        // Reload registry and verify keys, baselines, and offline metadata stay isolated across devices
        let reloaded = try SwitchDeviceRegistry(rootDirectory: root)
        XCTAssertEqual(reloaded.allDevices().count, 2)
        XCTAssertEqual(reloaded.device(id: devA.deviceID)?.linkKey, keyA)
        XCTAssertEqual(reloaded.device(id: devB.deviceID)?.linkKey, keyB)
        XCTAssertEqual(reloaded.loadRelayMetadata(deviceID: devA.deviceID, titleID: tid)?.lastSyncedHash,
                       "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(reloaded.loadRelayMetadata(deviceID: devB.deviceID, titleID: tid)?.lastSyncedHash,
                       "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

        // Verify iCloud path points only to single file save.dmsync
        let cloudRoot = root.appendingPathComponent("iCloudSaves", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudRoot, titleID: tid)
        XCTAssertEqual(cloudFile.lastPathComponent, "save.dmsync")
        XCTAssertEqual(cloudFile.deletingLastPathComponent().lastPathComponent, tid)

        // Deleting device A and its relay data leaves device B untouched
        try reloaded.removeDevice(id: devA.deviceID, purgeRelayData: true)
        XCTAssertNil(reloaded.device(id: devA.deviceID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: relayA.path))
        XCTAssertNotNil(reloaded.loadRelayMetadata(deviceID: devB.deviceID, titleID: tid))
    }

    func testMalformedRegistryCannotBeOverwrittenByStaleWriter() throws {
        let reg = try SwitchDeviceRegistry(rootDirectory: root)
        let id = "1122334455667788"
        try reg.upsertDevice(.init(deviceID: id, deviceName: "Mine", model: "Switch",
                                   linkKeyHex: LinkKey.generateRandom().hexString))
        let damaged = Data("broken".utf8)
        try damaged.write(to: reg.registryFileURL)
        XCTAssertThrowsError(try reg.removeDevice(id: id))
        XCTAssertEqual(try Data(contentsOf: reg.registryFileURL), damaged)
    }
}
