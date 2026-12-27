import Foundation
import NXCore
import NXModel
import SwitchSaveSync
import XCTest
@testable import NX2Apple

final class ZeroMtimeDisplayAndConflictTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-b01-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    func testSaveTransferHasSaveFilesTrueAndNewestNilForEpochZero() throws {
        let dir = tmp.appendingPathComponent("save", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("main.bin")
        try Data("save".utf8).write(to: f)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: f.path)

        XCTAssertTrue(SaveTransfer.hasSaveFiles(in: dir))
        XCTAssertNil(SaveTransfer.newest(in: dir))
    }

    func testLatestSaveReferenceDoesNotAutoDecideWhenConflictHasUnknownTime() {
        let oldDate = Date(timeIntervalSince1970: 1_798_200_000)
        let cloudState: SwitchCloudState = .valid(
            rawHash: "bbbb",
            canonicalHash: "bbbb",
            saved: oldDate,
            device: "iPhone",
            files: 1,
            bytes: 100
        )
        let ref = LatestSaveReference.compute(
            macHash: "aaaa",
            macSaved: nil,
            cloudState: cloudState,
            switchRows: [],
            macCloudRelation: .conflict
        )
        XCTAssertNil(ref.hash)
        XCTAssertNil(ref.savedAt)

        // Same with explicit epoch 0 date
        let refEpochZero = LatestSaveReference.compute(
            macHash: "aaaa",
            macSaved: Date(timeIntervalSince1970: 0),
            cloudState: cloudState,
            switchRows: [],
            macCloudRelation: .conflict
        )
        XCTAssertNil(refEpochZero.hash)
        XCTAssertNil(refEpochZero.savedAt)
    }

    func testMacBaselineShowsTimeUnknownWhenNoLatestWinner() {
        let loc = Localizer(.en)
        let pres = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: "aaaa",
            localSaved: Date(timeIntervalSince1970: 0),
            baseHash: nil,
            cloudState: .disabled,
            hasPendingPullJournal: false,
            latestReference: LatestSaveReference(hash: nil, savedAt: nil),
            loc: loc,
            dateText: { _ in "1970/1/1 08:00" }
        )
        XCTAssertEqual(pres.pillText, loc.t("saves.status.timeUnknown"))
        XCTAssertFalse(pres.subtitle.contains("1970/1/1 08:00"))
    }

    func testB11SameHashPrefersReliableLogicalTimeOverSwitchWriteTime() {
        let logicalTime = Date(timeIntervalSince1970: 1_798_100_000)
        let switchWriteTime = Date(timeIntervalSince1970: 1_798_200_000) // inflated by HOS extra.timestamp
        let cloudState: SwitchCloudState = .valid(
            rawHash: "samehash",
            canonicalHash: "samehash",
            saved: logicalTime,
            device: "Mac",
            files: 1,
            bytes: 100
        )
        let swRow = SwitchGameDeviceStatus(
            deviceID: "dev1",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.5",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            isPaused: false,
            runningTitle: "",
            switchHash: "samehash",
            cloudHash: "samehash",
            cloudCanonicalHash: "samehash",
            cloudState: cloudState,
            cloudSaved: logicalTime,
            localHash: "samehash",
            localSaved: logicalTime,
            switchSaved: switchWriteTime,
            switchBytes: 100,
            switchFiles: 1,
            consistency: .synced,
            lastSyncDate: switchWriteTime,
            isFromOfflineCache: false,
            isFreshQuery: true,
            hasBase: true,
            resolvedUID: "u1",
            authFailed: false
        )
        let ref = LatestSaveReference.compute(
            macHash: "samehash",
            macSaved: logicalTime,
            cloudState: cloudState,
            switchRows: [swRow],
            macCloudRelation: .inStep
        )
        XCTAssertEqual(ref.hash, "samehash")
        XCTAssertEqual(ref.savedAt, logicalTime)
    }

    @MainActor
    func testB12ToastContentSizeClampsLongChineseWithoutClipping() {
        XCTAssertEqual(SwitchSyncToastHUDController.maxToastWidth(for: 900), 520)
        XCTAssertEqual(SwitchSyncToastHUDController.maxToastWidth(for: 380), 300)
        XCTAssertEqual(SwitchSyncToastHUDController.maxToastWidth(for: 200), 240)

        let narrowLong = SwitchSyncToastHUDController.computeContentSize(
            fitting: NSSize(width: 980, height: 96),
            anchorWidth: 640
        )
        XCTAssertLessThanOrEqual(narrowLong.width, 560)
        XCTAssertGreaterThanOrEqual(narrowLong.height, 96)
    }

    func testB11EffectiveSwitchDisplayDateUsesLogicalTimeOnlyWhenHashMatches() {
        let logicalTime = Date(timeIntervalSince1970: 1_798_358_905)   // 16:08:25
        let containerTime = Date(timeIntervalSince1970: 1_798_358_961) // 16:09:21
        let sameHash = "3b1fef017169ee4509cc634ecac463b5"
        let cloudState: SwitchCloudState = .valid(
            rawHash: sameHash,
            canonicalHash: sameHash,
            saved: logicalTime,
            device: "iPhone18,2",
            files: 19,
            bytes: 1_102_297
        )
        let sameRow = SwitchGameDeviceStatus(
            deviceID: "dev1",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.5",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            isPaused: false,
            runningTitle: "",
            switchHash: sameHash,
            cloudHash: sameHash,
            cloudCanonicalHash: sameHash,
            cloudState: cloudState,
            cloudSaved: logicalTime,
            localHash: sameHash,
            localSaved: logicalTime,
            switchSaved: containerTime,
            switchBytes: 1_102_297,
            switchFiles: 19,
            consistency: .synced,
            lastSyncDate: nil,
            isFromOfflineCache: false,
            isFreshQuery: true,
            hasBase: true,
            resolvedUID: "u1",
            authFailed: false
        )
        XCTAssertEqual(UnifiedDeviceSavesPresentation.effectiveSwitchDisplayDate(row: sameRow), logicalTime)

        let loc = Localizer(.zh)
        let pres = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: sameRow,
            hasCloudFolder: true,
            macHasSave: true,
            rowBusy: false,
            hasBackups: false,
            loc: loc,
            dateText: { $0 == logicalTime ? "16:08:25" : "16:09:21" }
        )
        XCTAssertTrue(pres.subtitle.contains("16:08:25"))
        XCTAssertFalse(pres.subtitle.contains("16:09:21"))

        var diffRow = sameRow
        diffRow.switchHash = "ffffffffffffffffffffffffffffffff"
        XCTAssertEqual(UnifiedDeviceSavesPresentation.effectiveSwitchDisplayDate(row: diffRow), containerTime)
    }

    func testB02CanAttemptDirectSameHashShortCircuitRequiresFreshReliableMatch() {
        let sameHash = "3b1fef017169ee4509cc634ecac463b5"
        let baseRow = SwitchGameDeviceStatus(
            deviceID: "dev1",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.1.5",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            isPaused: false,
            runningTitle: "",
            switchHash: sameHash,
            localHash: sameHash,
            switchSaved: Date(timeIntervalSince1970: 1_798_358_961),
            switchBytes: 128,
            switchFiles: 1,
            consistency: .synced,
            lastSyncDate: nil,
            isFromOfflineCache: false,
            isFreshQuery: true,
            authFailed: false
        )
        XCTAssertTrue(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: baseRow, localHash: sameHash.uppercased()))
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: baseRow, localHash: "00000000000000000000000000000000"))
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: baseRow, localHash: nil))

        var stale = baseRow; stale.isFreshQuery = false
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: stale, localHash: sameHash))
        var offline = baseRow; offline.isFromOfflineCache = true
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: offline, localHash: sameHash))
        var paused = baseRow; paused.isPaused = true
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: paused, localHash: sameHash))
        var busy = baseRow; busy.isGameBusy = true
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: busy, localHash: sameHash))
        var errored = baseRow; errored.errorMessage = "timeout"
        XCTAssertFalse(UnifiedDeviceSavesPresentation.canAttemptDirectSameHashShortCircuit(row: errored, localHash: sameHash))
    }

    @MainActor
    func testB12LongChineseToastActualRenderedSizeDoesNotClipOrOverflow() throws {
        let loc = Localizer(.zh)
        let messages = [
            loc.t("switchSync.autoRelayConflict"),
            String(format: loc.t("switchSync.autoRelayPulled"), "Klaus 的 Switch Lite（主机 #B52A）", 19),
            String(format: loc.t("switchSync.pulledSame"), "Switch Lite"),
            String(format: loc.t("switchSync.pairSucceeded"), "Klaus 的 Switch OLED")
        ]
        for anchorWidth in [CGFloat(420), CGFloat(640), CGFloat(960)] {
            let anchor = OffscreenWindow(size: NSSize(width: anchorWidth, height: 500), styleMask: [.titled])
            anchor.orderFront(nil)
            defer { anchor.orderOut(nil); anchor.close() }
            let hud = SwitchSyncToastHUDController()
            defer { hud.hide() }
            let expectedMaxPanelW = SwitchSyncToastHUDController.maxToastWidth(for: anchorWidth) + 40
            for text in messages {
                hud.show(SwitchSuccessToast(titleID: "01008CF01BAAC000", text: text), in: anchor, duration: 5.0)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                let panel = try XCTUnwrap(hud.panel)
                XCTAssertLessThanOrEqual(panel.frame.width, expectedMaxPanelW + 0.5, "text=\(text) anchor=\(anchorWidth)")
                XCTAssertGreaterThanOrEqual(panel.frame.height, 64, "text=\(text) anchor=\(anchorWidth)")
                if text == loc.t("switchSync.autoRelayConflict") && anchorWidth <= 420 {
                    XCTAssertGreaterThan(panel.frame.height, 92, "long Chinese text must wrap vertically on narrow window")
                }
                if let content = panel.contentView,
                   let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: rep)
                    XCTAssertGreaterThan(rep.pixelsWide, 0)
                    XCTAssertGreaterThan(rep.pixelsHigh, 0)
                }
                hud.hide()
            }
        }
    }

    func testB08ResolveDeviceSkipsRedundantListFilesForMissingFolders() throws {
        final class RecordingControl: @unchecked Sendable {
            var calls: [String] = []
        }
        let recorder = RecordingControl()
        let control = DeviceControl { args in
            if let idx = args.firstIndex(of: "--subdirectory"), idx + 1 < args.count {
                let sub = args[idx + 1]
                recorder.calls.append(sub)
                if let jsonIdx = args.firstIndex(of: "--json-output"), jsonIdx + 1 < args.count {
                    let jsonPath = args[jsonIdx + 1]
                    let files: [[String: Any]]
                    if sub == "Documents" {
                        files = [["name": "games"]]
                    } else if sub == "Documents/games/01008CF01BAAC000" {
                        files = [["name": "save"]]
                    } else if sub == "Documents/games/01008CF01BAAC000/save" {
                        files = [["name": "save.bin", "size": 128, "lastModificationDate": "2026-12-27T01:00:00Z"]]
                    } else {
                        files = []
                    }
                    let obj: [String: Any] = ["result": ["files": files]]
                    let data = try! JSONSerialization.data(withJSONObject: obj)
                    try! data.write(to: URL(fileURLWithPath: jsonPath))
                }
                return (true, "")
            }
            return (false, "unexpected")
        }
        let transfer = SaveTransfer(
            titleID: "01008CF01BAAC000",
            macSave: tmp.appendingPathComponent("mac-save", isDirectory: true),
            device: "iphone-1",
            bundle: "org.nxnative.01008cf01baac000",
            devicectl: control,
            userSlot: 1
        )
        let resolved = try transfer.resolveDevice()
        XCTAssertEqual(resolved.base, "Documents/games/01008CF01BAAC000")
        XCTAssertEqual(resolved.contents.folders, ["save"])
        // Must NOT call save_device or Documents/save or Documents/save_device!
        XCTAssertEqual(recorder.calls, [
            "Documents",
            "Documents/games/01008CF01BAAC000",
            "Documents/games/01008CF01BAAC000/save"
        ])
    }

    func testB08ResolveDeviceDetectsUserSlot2FlatSave() throws {
        let control = DeviceControl { args in
            if let idx = args.firstIndex(of: "--subdirectory"), idx + 1 < args.count {
                let sub = args[idx + 1]
                if let jsonIdx = args.firstIndex(of: "--json-output"), jsonIdx + 1 < args.count {
                    let jsonPath = args[jsonIdx + 1]
                    let files: [[String: Any]]
                    if sub == "Documents" {
                        files = [["name": "games"], ["name": "save_user2"]]
                    } else if sub == "Documents/games/01008CF01BAAC000" {
                        files = []
                    } else if sub == "Documents/save_user2" {
                        files = [["name": "slot2.bin", "size": 64, "lastModificationDate": "2026-12-27T02:00:00Z"]]
                    } else {
                        files = []
                    }
                    let obj: [String: Any] = ["result": ["files": files]]
                    let data = try! JSONSerialization.data(withJSONObject: obj)
                    try! data.write(to: URL(fileURLWithPath: jsonPath))
                }
                return (true, "")
            }
            return (false, "unexpected")
        }
        let transfer = SaveTransfer(
            titleID: "01008CF01BAAC000",
            macSave: tmp.appendingPathComponent("mac-save-u2", isDirectory: true),
            device: "iphone-1",
            bundle: "org.nxnative.01008cf01baac000",
            devicectl: control,
            userSlot: 2
        )
        let resolved = try transfer.resolveDevice()
        XCTAssertEqual(resolved.base, "Documents")
        XCTAssertEqual(resolved.contents.folders, ["save_user2"])
    }

    func testR5CachedOrFailedSwitchRowNeverClaimsLatest() {
        let loc = Localizer(.zh)
        let savedDate = Date(timeIntervalSince1970: 1_798_362_811)
        let cloudState = SwitchCloudState.valid(
            rawHash: "e8861600ed175a21f629111fe906862a",
            canonicalHash: "e8861600ed175a21f629111fe906862a",
            saved: savedDate,
            device: "Mac18,5",
            files: 19,
            bytes: 1_100_896
        )
        let staleRow = SwitchGameDeviceStatus(
            deviceID: "57a7cbe7b1ab87c2",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            host: "192.168.31.12",
            port: 45872,
            isOnline: true,
            isGameBusy: false,
            isPaused: false,
            runningTitle: "",
            switchHash: "e8861600ed175a21f629111fe906862a",
            cloudHash: "e8861600ed175a21f629111fe906862a",
            cloudCanonicalHash: "e8861600ed175a21f629111fe906862a",
            cloudState: cloudState,
            cloudSaved: savedDate,
            localHash: "e8861600ed175a21f629111fe906862a",
            localSaved: savedDate,
            switchSaved: savedDate,
            switchBytes: 1_100_896,
            switchFiles: 19,
            consistency: .synced,
            lastSyncDate: savedDate,
            isFromOfflineCache: true,
            isFreshQuery: false,
            hasBase: true
        )
        let presented = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: staleRow,
            hasCloudFolder: true,
            macHasSave: true,
            rowBusy: false,
            hasBackups: true,
            loc: loc,
            dateText: { _ in "17:13" }
        )
        XCTAssertEqual(presented.pillText, loc.t("switchSync.cachedShort"))
        XCTAssertNotEqual(presented.pillText, loc.t("saves.tag.latest"))
        XCTAssertTrue(presented.subtitle.contains(loc.t("switchSync.cachedHint")))
        XCTAssertFalse(presented.subtitle.contains(loc.t("switchSync.online")))
    }

    func testR6MacInStepWithCloudNeverClaimsLatestWhenSwitchIsNewer() {
        let loc = Localizer(.zh)
        let macDate = Date(timeIntervalSince1970: 1_798_362_811)
        let nsDate = Date(timeIntervalSince1970: 1_798_362_988)
        let macHash = "e8861600ed175a21f629111fe906862a"
        let nsHash = "8a56262ab292154c084cd04304ccb8ef"
        let cloudState = SwitchCloudState.valid(
            rawHash: macHash, canonicalHash: macHash,
            saved: macDate, device: "Mac18,5", files: 19, bytes: 1_100_896
        )
        let swRow = SwitchGameDeviceStatus(
            deviceID: "57a7cbe7b1ab87c2", deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.31.12", port: 45872, isOnline: true, isGameBusy: false, isPaused: false,
            runningTitle: "", switchHash: nsHash, cloudHash: macHash, cloudCanonicalHash: macHash,
            cloudState: cloudState, cloudSaved: macDate, localHash: macHash, localSaved: macDate,
            switchSaved: nsDate, switchBytes: 1_100_896, switchFiles: 19,
            consistency: .switchNewer, lastSyncDate: macDate,
            isFromOfflineCache: false, isFreshQuery: true, hasBase: true
        )
        let latestRef = LatestSaveReference.compute(
            macHash: macHash, macSaved: macDate,
            cloudState: cloudState, switchRows: [swRow], macCloudRelation: .inStep
        )
        XCTAssertEqual(latestRef.hash, nsHash)
        let macPresented = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: macHash, localSaved: macDate, baseHash: macHash,
            cloudState: cloudState, hasPendingPullJournal: false,
            latestReference: latestRef, loc: loc, dateText: { _ in "17:13" }
        )
        let swPresented = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: swRow, hasCloudFolder: true, macHasSave: true, rowBusy: false,
            hasBackups: true, latestReference: latestRef, loc: loc, dateText: { _ in "17:16" }
        )
        XCTAssertEqual(swPresented.pillText, loc.t("saves.tag.latest"))
        XCTAssertEqual(macPresented.pillText, loc.t("saves.tag.older"))
        XCTAssertNotEqual(macPresented.pillText, loc.t("saves.tag.latest"))
    }
}
