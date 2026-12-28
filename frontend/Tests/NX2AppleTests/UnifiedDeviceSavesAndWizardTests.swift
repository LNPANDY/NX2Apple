import AppKit
import SwiftUI
import SwitchSaveSync
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher
@testable import NXModel

/// Regression tests:
/// 1. Unified "Devices" card view model (Apple + Switch, iCloud primary + overflow, CR-24 auth failure disables write/conflict).
/// 2. Mac pairing wizard generates unique device_id and 64-hex link_key per new Switch (CR-01).
final class UnifiedDeviceSavesAndWizardTests: IsolatedDefaultsTestCase {
    func testUnifiedDevicePresentationMergesAppleAndSwitchAndRespectsAllStates() {
        let iphone = AppleDevice(id: "udid-1", name: "Klaus iPhone", model: "iPhone17,1", os: "26.1", reachable: true)
        let ipad = AppleDevice(id: "udid-2", name: "Klaus iPad", model: "iPad16,3", os: "26.1", reachable: false)
        let swBase = SwitchGameDeviceStatus(
            deviceID: "0123456789abcdef",
            deviceName: "Switch OLED",
            model: "Switch OLED",
            host: "192.168.1.12",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            runningTitle: "",
            switchHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            cloudHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            switchSaved: Date(),
            switchBytes: 4096,
            switchFiles: 3,
            consistency: .switchNewer,
            lastSyncDate: nil,
            isFromOfflineCache: false
        )

        let merged = UnifiedDeviceSavesPresentation.mergeRows(appleDevices: [iphone, ipad], switchRows: [swBase])
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.map(\.id), ["apple:udid-1", "apple:udid-2", "switch:0123456789abcdef"])
        XCTAssertEqual(UnifiedDeviceSavesPresentation.appleSymbol(for: iphone.model), "iphone")
        XCTAssertEqual(UnifiedDeviceSavesPresentation.appleSymbol(for: ipad.model), "ipad")

        // PLAN-01 empty-state guarantee: always show Devices card (with "This Mac" and global refresh) even with zero external devices
        XCTAssertTrue(UnifiedDeviceSavesPresentation.shouldDisplayCard(appleDevices: [], switchRows: [], isReadingApple: false, showWhenEmpty: false))
        XCTAssertTrue(UnifiedDeviceSavesPresentation.shouldDisplayCard(appleDevices: [], switchRows: [swBase], isReadingApple: false, showWhenEmpty: false))
        XCTAssertTrue(UnifiedDeviceSavesPresentation.shouldDisplayCard(appleDevices: [iphone], switchRows: [], isReadingApple: false, showWhenEmpty: false))

        // iCloud on: single-side update -> syncWithCloud; synced -> synced; conflict -> conflict; auth failure -> authFailed (CR-24)
        XCTAssertEqual(UnifiedDeviceSavesPresentation.switchAction(for: swBase, hasCloudFolder: true), .syncWithCloud)

        var syncedRow = swBase
        syncedRow.consistency = .synced
        XCTAssertEqual(UnifiedDeviceSavesPresentation.switchAction(for: syncedRow, hasCloudFolder: true), .synced)

        var conflictRow = swBase
        conflictRow.consistency = .conflict
        XCTAssertEqual(
            UnifiedDeviceSavesPresentation.switchAction(for: conflictRow, hasCloudFolder: true),
            .conflict(hasSwitchSave: true, hasCloudSave: true)
        )

        var authFailedRow = conflictRow
        authFailedRow.authFailed = true
        XCTAssertEqual(
            UnifiedDeviceSavesPresentation.switchAction(for: authFailedRow, hasCloudFolder: true),
            .authFailed,
            "CR-24: authFailed must never expose conflict or write buttons"
        )

        // iCloud off: show direct pull/push
        XCTAssertEqual(
            UnifiedDeviceSavesPresentation.switchAction(for: swBase, hasCloudFolder: false),
            .directTransfer(canPull: true, canPush: true)
        )
    }

    func testPairWizardGeneratesFreshUniqueDeviceIDAndLinkKeyForNewSwitch() throws {
        let existingKey = LinkKey.generateRandom().hexString
        let existing = SwitchDeviceRecord(
            deviceID: "1111222233334444",
            deviceName: "Nintendo Switch",
            model: "Switch OLED",
            linkKeyHex: existingKey,
            lastHost: "192.168.1.50"
        )
        let tmp = FileManager.default.temporaryDirectory
        let artifacts = (
            nsp: tmp.appendingPathComponent("exefs.nsp"),
            toolbox: tmp.appendingPathComponent("toolbox.json"),
            ovl: Optional(tmp.appendingPathComponent("nxsync.ovl"))
        )

        let built = SwitchPairWizardSheet.buildFreshNewDeviceDeployOptions(
            existingDevices: [existing],
            preferredName: "Nintendo Switch",
            artifacts: artifacts,
            installMissingUltrahand: true,
            ultrahandFolder: tmp
        )

        XCTAssertEqual(built.options.mode, .newDevice)
        XCTAssertNotEqual(built.registration.id.lowercased(), existing.deviceID.lowercased())
        XCTAssertNotEqual(built.registration.keyHex.lowercased(), existingKey.lowercased())
        XCTAssertEqual(built.registration.id.count, 16)
        XCTAssertNotNil(LinkKey(hex: built.registration.keyHex))
        XCTAssertEqual(built.registration.name, "Nintendo Switch 2")
        XCTAssertTrue(built.options.installMissingUltrahand)
        XCTAssertEqual(SwitchPairWizardSheet.formatPinSpaced("482913"), "482 913")
    }

    func testIntuitiveLatestAndOlderSaveTagsWithoutRelativeComparisons() {
        let loc = Localizer(.zh)
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let older = now.addingTimeInterval(-3600)
        let hashLatest = String(repeating: "a", count: 32)
        let hashOlder = String(repeating: "b", count: 32)
        let cloudValid = SwitchCloudState.valid(rawHash: hashLatest, canonicalHash: hashLatest, saved: now, device: "Mac", files: 2, bytes: 1024)

        let swLatest = SwitchGameDeviceStatus(
            deviceID: "0123456789abcdef",
            deviceName: "Switch OLED",
            model: "Switch OLED",
            host: "192.168.1.12",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            runningTitle: "",
            switchHash: hashLatest,
            cloudHash: hashLatest,
            cloudState: cloudValid,
            cloudSaved: now,
            localHash: hashLatest,
            localSaved: now,
            switchSaved: now,
            switchBytes: 1024,
            switchFiles: 2,
            consistency: .synced,
            lastSyncDate: now,
            isFromOfflineCache: false
        )
        let swOlder = SwitchGameDeviceStatus(
            deviceID: "fedcba9876543210",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.13",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            runningTitle: "",
            switchHash: hashOlder,
            cloudHash: hashLatest,
            cloudState: cloudValid,
            cloudSaved: now,
            localHash: hashLatest,
            localSaved: now,
            switchSaved: older,
            switchBytes: 1024,
            switchFiles: 2,
            consistency: .localNewer,
            lastSyncDate: older,
            isFromOfflineCache: false
        )

        let latestRef = LatestSaveReference.compute(
            macHash: hashLatest,
            macSaved: now,
            cloudState: cloudValid,
            switchRows: [swLatest, swOlder],
            macCloudRelation: .inStep
        )
        let macPres = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: hashLatest,
            localSaved: now,
            baseHash: hashLatest,
            cloudState: cloudValid,
            hasPendingPullJournal: false,
            latestReference: latestRef,
            loc: loc,
            dateText: { _ in "今天" }
        )
        let pres1 = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: swLatest,
            hasCloudFolder: true,
            macHasSave: true,
            rowBusy: false,
            hasBackups: false,
            latestReference: latestRef,
            loc: loc,
            dateText: { _ in "今天" }
        )
        let pres2 = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: swOlder,
            hasCloudFolder: true,
            macHasSave: true,
            rowBusy: false,
            hasBackups: false,
            latestReference: latestRef,
            loc: loc,
            dateText: { _ in "今天" }
        )

        XCTAssertEqual(macPres.pillText, "最新")
        XCTAssertEqual(pres1.pillText, "最新")
        XCTAssertEqual(pres2.pillText, "存档较旧")
        XCTAssertFalse(pres2.pillText.contains("iCloud"))
        XCTAssertFalse(pres2.pillText.contains("Mac"))
        XCTAssertFalse(pres2.pillText.contains("缓存"))

        // Offline row uses localized Offline instead of cached-offline
        var swOffline = swLatest
        swOffline.isOnline = false
        swOffline.isFreshQuery = false
        swOffline.isFromOfflineCache = true
        let presOff = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: swOffline,
            hasCloudFolder: true,
            macHasSave: true,
            rowBusy: false,
            hasBackups: false,
            latestReference: latestRef,
            loc: loc,
            dateText: { _ in "今天" }
        )
        XCTAssertEqual(presOff.pillText, "离线")
    }

    @MainActor func testMacNearbyListExcludesOfflineDeletedSwitches() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root)
        let id = "1234567890abcdef"
        XCTAssertTrue(store.addOrUpdateDevice(deviceID: id, deviceName: "Test Switch", linkKeyHex: LinkKey.generateRandom().hexString, host: "192.168.1.50"))
        let beacon = DiscoveredSwitch(
            deviceID: id,
            deviceName: "Test Switch",
            model: "Switch OLED",
            host: "192.168.1.50",
            tcpPort: 45872,
            runningTitle: "",
            generation: 1,
            paused: false
        )
        store.handleIncomingBeacon(beacon)
        XCTAssertTrue(store.nearbyDiscoveredSwitches.isEmpty)

        // Removing clears onlineByID -> offline deleted Switch must NOT linger in nearbyDiscoveredSwitches (M-2)
        XCTAssertTrue(store.removeDevice(id: id))
        XCTAssertTrue(store.nearbyDiscoveredSwitches.isEmpty)

        // Once a fresh beacon arrives while still online, it reappears for re-pairing
        store.handleIncomingBeacon(beacon)
        XCTAssertEqual(store.nearbyDiscoveredSwitches.map(\.deviceID), [id])
    }
}
