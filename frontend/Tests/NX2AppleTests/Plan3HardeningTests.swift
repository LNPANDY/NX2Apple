import Foundation
import SwitchSaveSync
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher
@testable import NXModel

/// Regression tests covering CODE-10 (shared lock/rollback/partial Apple writes), PLAN-03 (serial Apple queries), and PLAN-01/02/05 state matrices.
final class Plan3HardeningTests: IsolatedDefaultsTestCase {
    private var root: URL!
    private let titleID = "0100535012974000"

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx2apple-plan3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private func write(_ text: String, to url: URL, date: Date = Date(timeIntervalSince1970: 1_750_000_000)) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: - CODE-10: Apple transfer shared lock, .pull journal guard, full reverse rollback, and partial device write reporting

    func testCODE10AppleTransferSharedLockRollbackAndPartialDeviceWrite() throws {
        let fm = FileManager.default
        let deviceContainer = root.appendingPathComponent("ios-container", isDirectory: true)
        let macRoot = root.appendingPathComponent("mac-saves/\(titleID)", isDirectory: true)
        let macSave = macRoot.appendingPathComponent("save", isDirectory: true)
        let macDeviceSave = macRoot.appendingPathComponent("save_device", isDirectory: true)

        try write("old-mac-account", to: macSave.appendingPathComponent("acc.sav"))
        try write("old-mac-device", to: macDeviceSave.appendingPathComponent("dev.sav"))
        try write("ios-account", to: deviceContainer.appendingPathComponent("Documents/save/acc.sav"))
        try write("ios-device", to: deviceContainer.appendingPathComponent("Documents/save_device/dev.sav"))

        var failSecondCopyTo = false
        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                guard let subIdx = args.firstIndex(of: "--subdirectory"),
                      let jsonIdx = args.firstIndex(of: "--json-output") else { return (false, "bad args") }
                let sub = args[subIdx + 1], jsonOut = args[jsonIdx + 1]
                let dir = deviceContainer.appendingPathComponent(sub, isDirectory: true)
                guard fm.fileExists(atPath: dir.path) else { return (false, "ERROR: missing") }
                var entries: [[String: Any]] = []
                if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]) {
                    for item in items {
                        let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                        let isDir = vals?.isDirectory == true
                        let mtime = ISO8601DateFormatter().string(from: vals?.contentModificationDate ?? Date())
                        entries.append([
                            "name": item.lastPathComponent,
                            "resources": ["isDirectory": isDir],
                            "metadata": ["lastModDate": mtime],
                        ])
                    }
                }
                let payload: [String: Any] = ["result": ["files": entries]]
                let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
                try? data.write(to: URL(fileURLWithPath: jsonOut))
                return (true, "")
            }
            if args.prefix(3) == ["device", "copy", "from"] {
                guard let srcIdx = args.firstIndex(of: "--source"),
                      let dstIdx = args.firstIndex(of: "--destination") else { return (false, "bad args") }
                let src = deviceContainer.appendingPathComponent(args[srcIdx + 1])
                let dst = URL(fileURLWithPath: args[dstIdx + 1])
                try? fm.removeItem(at: dst)
                do {
                    try fm.copyItem(at: src, to: dst)
                    return (true, "")
                } catch {
                    return (false, "ERROR: \(error.localizedDescription)")
                }
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                guard let srcIdx = args.firstIndex(of: "--source"),
                      let dstIdx = args.firstIndex(of: "--destination") else { return (false, "bad args") }
                let dstSub = args[dstIdx + 1]
                if failSecondCopyTo && dstSub.hasSuffix("save_device") {
                    return (false, "ERROR: simulated device disconnect on save_device")
                }
                let src = URL(fileURLWithPath: args[srcIdx + 1])
                let dst = deviceContainer.appendingPathComponent(dstSub)
                try? fm.removeItem(at: dst)
                do {
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: src, to: dst)
                    return (true, "")
                } catch {
                    return (false, "ERROR: \(error.localizedDescription)")
                }
            }
            return (false, "unsupported")
        }

        let transfer = SaveTransfer(
            titleID: titleID, macSave: macSave, device: "UDID-1", bundle: "org.nxnative.test",
            devicectl: control, userSlot: 1, scratch: root
        )

        // 1) Held <save>.lock must return .saveLocked
        let held = try XCTUnwrap(SaveStoreLockHandle.acquire(save: macSave))
        XCTAssertThrowsError(try transfer.deviceToMac()) { err in
            XCTAssertEqual(err as? SaveTransfer.Failure, .saveLocked)
        }
        held.release()

        // 2) Existing .pull journal must return .pendingPullJournal
        let pullFile = URL(fileURLWithPath: macSave.path + ".pull")
        try Data("kept\n".utf8).write(to: pullFile)
        XCTAssertThrowsError(try transfer.deviceToMac()) { err in
            XCTAssertEqual(err as? SaveTransfer.Failure, .pendingPullJournal)
        }
        try fm.removeItem(at: pullFile)

        // 3) Second-directory move failure performs full reverse rollback without clearing cloud baseline
        let baseHash = "1234567890abcdef1234567890abcdef"
        XCTAssertTrue(CloudSaveCheck.writeBase(save: macSave, hash: baseHash))
        struct SimulatedSwapFault: Error {}
        XCTAssertThrowsError(try transfer.deviceToMac(faultHook: { phase in
            if phase == "beforeMoveIncoming:save_device" {
                throw SimulatedSwapFault()
            }
        }))
        XCTAssertEqual(try String(contentsOf: macSave.appendingPathComponent("acc.sav")), "old-mac-account", "First folder must be rolled back completely")
        XCTAssertEqual(try String(contentsOf: macDeviceSave.appendingPathComponent("dev.sav")), "old-mac-device", "Second folder must be rolled back completely")
        XCTAssertEqual(CloudSaveCheck.base(save: macSave), baseHash, "Failed swap must never clear cloud base")

        // 4) Normal deviceToMac succeeds, replaces contents, and clears cloud baseline
        let macBackup = try XCTUnwrap(try transfer.deviceToMac())
        XCTAssertTrue(fm.fileExists(atPath: macBackup.path))
        XCTAssertEqual(try String(contentsOf: macSave.appendingPathComponent("acc.sav")), "ios-account")
        XCTAssertEqual(try String(contentsOf: macDeviceSave.appendingPathComponent("dev.sav")), "ios-device")
        XCTAssertNil(CloudSaveCheck.base(save: macSave), "Successful replacement clears stale cloud base")

        // 5) Second-directory macToDevice failure returns structured .partialDeviceWrite with completed scope and backup path
        failSecondCopyTo = true
        XCTAssertThrowsError(try transfer.macToDevice()) { err in
            guard case SaveTransfer.Failure.partialDeviceWrite(let copied, let failedFolder, let backup, _) = err else {
                return XCTFail("Expected .partialDeviceWrite, got \(err)")
            }
            XCTAssertEqual(copied, ["save"])
            XCTAssertEqual(failedFolder, "save_device")
            XCTAssertNotNil(backup)
        }
    }

    // MARK: - PLAN-03: Single listDevices for multiple Apple devices, immediate offline mark, strict serial online queries, stale cache on slot switch

    func testPLAN03MultiAppleSerialQueueSingleListAndTemplateInvalidation() throws {
        let fm = FileManager.default
        let dev1 = AppleDevice(id: "DEV-1", name: "iPhone", model: "iPhone17,1", os: "26.1", reachable: true)
        let dev2 = AppleDevice(id: "DEV-2", name: "iPhone", model: "iPhone16,2", os: "26.1", reachable: true)
        let dev3 = AppleDevice(id: "DEV-3", name: "iPad", model: "iPad16,3", os: "26.1", reachable: false)

        let lock = NSLock()
        var activeCount = 0
        var maxActive = 0
        var queryOrder: [String] = []
        var listCalls = 0

        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "apps"] {
                let udid = args[args.firstIndex(of: "--device")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                lock.lock()
                activeCount += 1
                maxActive = max(maxActive, activeCount)
                queryOrder.append(udid)
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.04)
                let apps: [String: Any] = ["result": ["apps": [["bundleIdentifier": "org.nxnative.\(self.titleID.lowercased())", "name": "Hades"]]]]
                try? JSONSerialization.data(withJSONObject: apps).write(to: URL(fileURLWithPath: jsonOut))
                lock.lock()
                activeCount -= 1
                lock.unlock()
                return (true, "")
            }
            if args.prefix(3) == ["device", "info", "files"] {
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let files: [[String: Any]] = sub.hasSuffix("/save")
                    ? [["name": "slot.sav", "resources": ["isDirectory": false], "metadata": ["lastModDate": "2026-01-01T12:00:00Z"]]]
                    : []
                try? JSONSerialization.data(withJSONObject: ["result": ["files": files]]).write(to: URL(fileURLWithPath: jsonOut))
                return (true, "")
            }
            return (false, "unsupported")
        }

        let macSave = root.appendingPathComponent("p3/save", isDirectory: true)
        try fm.createDirectory(at: macSave, withIntermediateDirectories: true)
        let tpl = SaveTransfer(titleID: titleID, macSave: macSave, device: "", bundle: "", devicectl: control, userSlot: 1, scratch: root)
        let model = SavesModel(
            template: tpl, name: "Hades", recordedBundle: nil, recordedDevice: "DEV-1", installTarget: "",
            listDevices: { listCalls += 1; return [dev1, dev2, dev3] },
            timeout: 5
        )
        model.begin()
        let deadline = Date().addingTimeInterval(5)
        while model.isReading && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertFalse(model.isReading)
        XCTAssertEqual(listCalls, 1, "Single global refresh must call listDevices exactly once")
        XCTAssertEqual(maxActive, 1, "Online Apple devices must be queried strictly serially")
        XCTAssertEqual(queryOrder, ["DEV-1", "DEV-2"], "Offline DEV-3 must never be queried")
        XCTAssertEqual(model.row(for: "DEV-3")?.status, .offline)
        XCTAssertTrue(model.hasDuplicateName("iPhone"))

        // Switching player slot marks old cached rows isStaleCache = true (unwritable)
        let slot2Tpl = SaveTransfer(titleID: titleID, macSave: root.appendingPathComponent("p3/save_user2", isDirectory: true), device: "", bundle: "", devicectl: control, userSlot: 2, scratch: root)
        model.updateTemplate(slot2Tpl)
        XCTAssertEqual(model.row(for: "DEV-1")?.isStaleCache, true)
    }

    // MARK: - PLAN-01 / PLAN-02 / PLAN-05: Full state matrix (Mac baseline, Switch auth priority, cloud-off semantics, offline read-only backups)

    func testPLAN01PLAN02PLAN05FullStateMatrix() {
        let loc = Localizer(.zh)
        let fmt: (Date) -> String = { _ in "2026-01-01 12:00" }
        let now = Date(timeIntervalSince1970: 1_767_268_800)

        // 1) Mac baseline row state matrix (PLAN-02)
        let bothEmpty = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: nil, localSaved: nil, baseHash: nil, cloudState: .absent,
            hasPendingPullJournal: false, loc: loc, dateText: fmt
        )
        XCTAssertEqual(bothEmpty.pillText, loc.t("saves.none"))
        XCTAssertFalse(bothEmpty.hasUnresolvedMacCloudConflict)

        let macConflict = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", localSaved: now,
            baseHash: "00000000000000000000000000000000",
            cloudState: .valid(rawHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", canonicalHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", saved: now, device: "iPhone", files: 1, bytes: 64),
            hasPendingPullJournal: false, loc: loc, dateText: fmt
        )
        XCTAssertTrue(macConflict.hasUnresolvedMacCloudConflict)
        XCTAssertEqual(macConflict.pillTone, .warning)

        let macPlaceholder = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", localSaved: now, baseHash: nil,
            cloudState: .placeholder(reason: "iCloud"),
            hasPendingPullJournal: false, loc: loc, dateText: fmt
        )
        XCTAssertEqual(macPlaceholder.pillText, loc.t("saves.status.downloading"))

        // 2) Switch row: auth failure outranks conflict (PLAN-05), shows auth banner only, hides write/conflict actions
        var bothAuthAndConflict = SwitchGameDeviceStatus(
            deviceID: "aabbccddeeff0011", deviceName: "Switch OLED", model: "Switch OLED",
            host: "192.168.1.10", port: 45872, isOnline: true, isGameBusy: false, runningTitle: "",
            switchHash: "11111111111111111111111111111111", cloudHash: "22222222222222222222222222222222",
            cloudState: .valid(rawHash: "22222222222222222222222222222222", canonicalHash: "22222222222222222222222222222222", saved: now, device: "Mac", files: 2, bytes: 100),
            cloudSaved: now, switchSaved: now, switchBytes: 100, switchFiles: 2,
            consistency: .conflict, lastSyncDate: nil, isFromOfflineCache: true,
            isFreshQuery: false, authFailed: true, authFailureReason: .deviceIDMismatch
        )
        let authPres = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: bothAuthAndConflict, hasCloudFolder: true, macHasSave: true, rowBusy: false, hasBackups: true, loc: loc, dateText: fmt
        )
        if case .authFailed(_, let reason, _) = authPres.inlineException {
            XCTAssertEqual(reason, .deviceIDMismatch)
        } else {
            XCTFail("authFailed must take strict priority over conflict")
        }
        XCTAssertEqual(authPres.menuItems.map(\.value), ["repair", "backups"])

        // 3) Cloud-off dual edit: hides cloud conflict/actions, shows direct-only actions
        bothAuthAndConflict.authFailed = false
        bothAuthAndConflict.isFromOfflineCache = false
        bothAuthAndConflict.isFreshQuery = true
        bothAuthAndConflict.cloudState = .disabled
        let cloudOffDiff = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: bothAuthAndConflict, hasCloudFolder: false, macHasSave: true, rowBusy: false, hasBackups: true, loc: loc, dateText: fmt
        )
        XCTAssertNil(cloudOffDiff.inlineException, "Cloud-off mode must never show cloud conflict bar")
        XCTAssertEqual(cloudOffDiff.pillText, loc.t("saves.tag.conflict"))
        XCTAssertEqual(cloudOffDiff.menuItems.map(\.value), ["directPush", "directPull", "backups"])
        XCTAssertFalse(cloudOffDiff.menuItems.first(where: { $0.value == "directPull" })!.disabled)

        // 4) Offline/cached row: disables writes while keeping read-only "Show Backups"
        var offlineRow = bothAuthAndConflict
        offlineRow.isOnline = false
        offlineRow.isFromOfflineCache = true
        offlineRow.isFreshQuery = false
        let offlinePres = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: offlineRow, hasCloudFolder: false, macHasSave: true, rowBusy: false, hasBackups: true, loc: loc, dateText: fmt
        )
        XCTAssertTrue(offlinePres.menuItems.filter { $0.value != "backups" }.allSatisfy(\.disabled))
        XCTAssertEqual(offlinePres.menuItems.first(where: { $0.value == "backups" })?.disabled, false)
    }

    // MARK: - R2-01: Reject writes on Apple read failures, per-file manifest detects older file edits, legacySave source binding

    func testR201AppleTargetReadFailureRefusesWriteWithoutSkippingBackupAndManifestDetectsOlderFileDrift() throws {
        let fm = FileManager.default
        let deviceContainer = root.appendingPathComponent("r201-ios", isDirectory: true)
        let macRoot = root.appendingPathComponent("r201-mac/\(titleID)", isDirectory: true)
        let macSave = macRoot.appendingPathComponent("save", isDirectory: true)
        let legacySave = root.appendingPathComponent("r201-legacy/save", isDirectory: true)

        let tOld = Date(timeIntervalSince1970: 1_750_000_000)
        let tNew = Date(timeIntervalSince1970: 1_760_000_000)
        try write("older-v1", to: deviceContainer.appendingPathComponent("Documents/save/older.sav"), date: tOld)
        try write("newer-v1", to: deviceContainer.appendingPathComponent("Documents/save/newer.sav"), date: tNew)
        try write("legacy-source", to: legacySave.appendingPathComponent("slot.sav"), date: tNew)

        var simulateListingPermissionError = false
        var copyToCalls = 0
        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                guard let subIdx = args.firstIndex(of: "--subdirectory"),
                      let jsonIdx = args.firstIndex(of: "--json-output") else { return (false, "bad args") }
                let sub = args[subIdx + 1], jsonOut = args[jsonIdx + 1]
                if simulateListingPermissionError {
                    return (false, "ERROR: Device is locked (permission denied)")
                }
                let dir = deviceContainer.appendingPathComponent(sub, isDirectory: true)
                guard fm.fileExists(atPath: dir.path) else {
                    return (false, "ERROR: No such file or directory")
                }
                var entries: [[String: Any]] = []
                if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]) {
                    for item in items {
                        let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey])
                        let isDir = vals?.isDirectory == true
                        let mtime = ISO8601DateFormatter().string(from: vals?.contentModificationDate ?? Date())
                        entries.append([
                            "name": item.lastPathComponent,
                            "resources": ["isDirectory": isDir, "fileSize": vals?.fileSize ?? 0],
                            "metadata": ["lastModDate": mtime],
                        ])
                    }
                }
                let data = (try? JSONSerialization.data(withJSONObject: ["result": ["files": entries]])) ?? Data()
                try? data.write(to: URL(fileURLWithPath: jsonOut))
                return (true, "")
            }
            if args.prefix(3) == ["device", "copy", "from"] {
                let src = deviceContainer.appendingPathComponent(args[args.firstIndex(of: "--source")! + 1])
                let dst = URL(fileURLWithPath: args[args.firstIndex(of: "--destination")! + 1])
                try? fm.removeItem(at: dst)
                do {
                    try fm.copyItem(at: src, to: dst)
                    return (true, "")
                } catch {
                    return (false, "ERROR: \(error.localizedDescription)")
                }
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                copyToCalls += 1
                let src = URL(fileURLWithPath: args[args.firstIndex(of: "--source")! + 1])
                let dst = deviceContainer.appendingPathComponent(args[args.firstIndex(of: "--destination")! + 1])
                try? fm.removeItem(at: dst)
                do {
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: src, to: dst)
                    return (true, "")
                } catch {
                    return (false, "ERROR: \(error.localizedDescription)")
                }
            }
            return (false, "unsupported")
        }

        let transfer = SaveTransfer(
            titleID: titleID, macSave: macSave, legacySave: legacySave,
            device: "UDID-R201", bundle: "org.nxnative.test",
            devicectl: control, userSlot: 1, scratch: root
        )

        // 1) effectiveMacSourceRoot resolves to existing legacySave (no mismatch with empty macSave)
        XCTAssertEqual(transfer.effectiveMacSourceRoot().standardizedFileURL.path, legacySave.standardizedFileURL.path)
        let beforeContents = try transfer.readDevice()
        XCTAssertEqual(beforeContents.resolvedBase, "Documents")
        XCTAssertEqual(beforeContents.manifest.count, 2)

        // 2) Device read failure (lock/permission) must refuse write instead of treating target as empty
        simulateListingPermissionError = true
        XCTAssertThrowsError(try transfer.macToDevice(
            expectedMacSourcePath: legacySave.path,
            expectedDeviceBase: beforeContents.resolvedBase,
            expectedDeviceManifest: beforeContents.manifest
        )) { err in
            guard case SaveTransfer.Failure.device = err else {
                return XCTFail("Expected .device read failure, got \(err)")
            }
        }
        XCTAssertEqual(copyToCalls, 0, "R2-01: target listing error must abort with 0 writes")
        simulateListingPermissionError = false

        // 3) Editing only an older file size (keeping newer.sav and max mtime unchanged) is caught by per-file manifest
        try write("older-mutated-with-different-length", to: deviceContainer.appendingPathComponent("Documents/save/older.sav"), date: tOld)
        XCTAssertThrowsError(try transfer.macToDevice(
            expectedMacSourcePath: legacySave.path,
            expectedDeviceBase: beforeContents.resolvedBase,
            expectedDeviceManifest: beforeContents.manifest
        )) { err in
            XCTAssertEqual(err as? SaveTransfer.Failure, .authorizationStale)
        }
        XCTAssertEqual(copyToCalls, 0, "R2-01: older-file manifest drift must abort before any device copy")
    }

    // MARK: - R2-03A: Confirming A while B is stuck reading runs serially (max concurrency 1) and resumes B afterward

    func testR203AMultiApplePriorityWriteOnSameSerialQueueResumesInterruptedDeviceAndNeverStucksRefresh() throws {
        let fm = FileManager.default
        let devA = AppleDevice(id: "DEV-A", name: "iPhone A", model: "iPhone17,1", os: "26.1", reachable: true)
        let devB = AppleDevice(id: "DEV-B", name: "iPhone B", model: "iPhone16,2", os: "26.1", reachable: true)

        let lock = NSLock()
        var activeCount = 0
        var maxActive = 0
        var devBReadCount = 0
        let bEnteredFirst = DispatchSemaphore(value: 0)
        let bReleaseFirst = DispatchSemaphore(value: 0)

        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "apps"] {
                let udid = args[args.firstIndex(of: "--device")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                lock.lock()
                activeCount += 1
                maxActive = max(maxActive, activeCount)
                let isFirstB = (udid == "DEV-B" && devBReadCount == 0)
                if udid == "DEV-B" { devBReadCount += 1 }
                lock.unlock()

                if isFirstB {
                    bEnteredFirst.signal()
                    _ = bReleaseFirst.wait(timeout: .now() + 5.0)
                }
                let apps: [String: Any] = ["result": ["apps": [["bundleIdentifier": "org.nxnative.\(self.titleID.lowercased())", "name": "Hades"]]]]
                try? JSONSerialization.data(withJSONObject: apps).write(to: URL(fileURLWithPath: jsonOut))
                lock.lock()
                activeCount -= 1
                lock.unlock()
                return (true, "")
            }
            if args.prefix(3) == ["device", "info", "files"] {
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let files: [[String: Any]] = sub.hasSuffix("/save")
                    ? [["name": "slot.sav", "resources": ["isDirectory": false, "fileSize": 16], "metadata": ["lastModDate": "2026-01-01T12:00:00Z"]]]
                    : []
                try? JSONSerialization.data(withJSONObject: ["result": ["files": files]]).write(to: URL(fileURLWithPath: jsonOut))
                return (true, "")
            }
            return (false, "unsupported")
        }

        let macSave = root.appendingPathComponent("r203a/save", isDirectory: true)
        try fm.createDirectory(at: macSave, withIntermediateDirectories: true)
        let tpl = SaveTransfer(titleID: titleID, macSave: macSave, device: "", bundle: "", devicectl: control, userSlot: 1, scratch: root)
        let model = SavesModel(
            template: tpl, name: "Hades", recordedBundle: nil, recordedDevice: "DEV-A", installTarget: "",
            listDevices: { [devA, devB] },
            timeout: 5
        )

        func isRowReady(_ id: String) -> Bool {
            if case .ready = model.row(for: id)?.status { return true }
            return false
        }

        model.begin()
        // Wait for DEV-A to finish and DEV-B to enter its first read barrier
        XCTAssertEqual(bEnteredFirst.wait(timeout: .now() + 5.0), .success)
        let pumpUntilA = Date().addingTimeInterval(2.0)
        while !isRowReady("DEV-A") && Date() < pumpUntilA {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(isRowReady("DEV-A"))

        // Queue priority write for DEV-A while DEV-B is stuck reading with no cache; must wait on the same serial queue
        var writeFinished = false
        model.enqueuePriorityWrite(deviceID: "DEV-A", operation: {
            lock.lock()
            activeCount += 1
            maxActive = max(maxActive, activeCount)
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.03)
            lock.lock()
            activeCount -= 1
            lock.unlock()
            return true
        }, completion: { ok in
            writeFinished = ok
        })

        // Release first DEV-B read, wait for A write to complete and DEV-B read to auto-resume until idle
        bReleaseFirst.signal()
        let doneDeadline = Date().addingTimeInterval(5.0)
        while (!writeFinished || model.isReading) && Date() < doneDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertTrue(writeFinished)
        XCTAssertEqual(maxActive, 1, "R2-03A: priority write and devicectl reads must share the single serial queue (maxActive == 1)")
        XCTAssertFalse(model.isReading, "R2-03A: global refresh must never stay stuck after interrupted read")
        XCTAssertTrue(isRowReady("DEV-B"), "R2-03A: interrupted DEV-B must be resumed and reach ready state")
        XCTAssertGreaterThanOrEqual(devBReadCount, 2)
    }

    // MARK: - R2-06 + Mac/cloud shared decision, status pills, Switch arrow menu, and dropdown width

    func testR206MacConflictConsistentWithAutoSyncPauseAndOwnerFeedbackLabelsAndDropdownWidth() {
        let loc = Localizer(.zh)
        let fmt: (Date) -> String = { _ in "2026-01-01 12:00" }
        let t0 = Date(timeIntervalSince1970: 1_767_268_800)

        // 1) R2-06: local empty + cloud present + baseline -> .conflict and pausesSwitchAutoWrite == true
        let deletedLocalWithBase = SwitchSyncBridge.evaluateMacCloudRelation(
            localHash: nil,
            baseHash: "11111111111111111111111111111111",
            cloudState: .valid(rawHash: "22222222222222222222222222222222", canonicalHash: "22222222222222222222222222222222", saved: t0, device: "iPhone", files: 1, bytes: 64),
            hasPendingPullJournal: false
        )
        XCTAssertEqual(deletedLocalWithBase, .conflict)
        XCTAssertTrue(deletedLocalWithBase.pausesSwitchAutoWrite)
        let macPres = UnifiedDeviceSavesPresentation.macBaseline(
            localHash: nil, localSaved: nil, baseHash: "11111111111111111111111111111111",
            cloudState: .valid(rawHash: "22222222222222222222222222222222", canonicalHash: "22222222222222222222222222222222", saved: t0, device: "iPhone", files: 1, bytes: 64),
            hasPendingPullJournal: false, loc: loc, dateText: fmt
        )
        XCTAssertTrue(macPres.hasUnresolvedMacCloudConflict)

        // 2) R2-06: cloud with guest-name (rawHash == localHash != canonicalHash) -> .inStep by rawHash
        let guestInStep = SwitchSyncBridge.evaluateMacCloudRelation(
            localHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            baseHash: "00000000000000000000000000000000",
            cloudState: .valid(rawHash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", canonicalHash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", saved: t0, device: "Mac", files: 1, bytes: 64),
            hasPendingPullJournal: false
        )
        XCTAssertEqual(guestInStep, .inStep)
        XCTAssertFalse(guestInStep.pausesSwitchAutoWrite)

        // 3) Status pills compare each device against the global latest state (latest / older / conflict)
        let iphone = AppleDevice(id: "IP-1", name: "Klaus 的 iPhone", model: "iPhone17,1", os: "26.1", reachable: true)
        let ipad = AppleDevice(id: "PD-1", name: "Klaus 的 iPad", model: "iPad16,3", os: "26.1", reachable: true)
        let iphoneMacNewer = UnifiedDeviceSavesPresentation.appleRowPresentation(
            row: SavesModel.AppleRowState(device: iphone, status: .ready(.init(folders: ["save"], newest: t0))),
            macSave: .init(folders: ["save"], newest: t0.addingTimeInterval(30)),
            engineManaged: false, busy: false, hasBackups: false, duplicateName: false, loc: loc, dateText: fmt
        )
        XCTAssertEqual(iphoneMacNewer.pillText, "存档较旧")

        let iphoneDeviceNewer = UnifiedDeviceSavesPresentation.appleRowPresentation(
            row: SavesModel.AppleRowState(device: iphone, status: .ready(.init(folders: ["save"], newest: t0.addingTimeInterval(30)))),
            macSave: .init(folders: ["save"], newest: t0),
            engineManaged: false, busy: false, hasBackups: false, duplicateName: false, loc: loc, dateText: fmt
        )
        XCTAssertEqual(iphoneDeviceNewer.pillText, "最新")

        let ipadDeviceNewer = UnifiedDeviceSavesPresentation.appleRowPresentation(
            row: SavesModel.AppleRowState(device: ipad, status: .ready(.init(folders: ["save"], newest: t0.addingTimeInterval(30)))),
            macSave: .init(folders: ["save"], newest: t0),
            engineManaged: false, busy: false, hasBackups: false, duplicateName: false, loc: loc, dateText: fmt
        )
        XCTAssertEqual(ipadDeviceNewer.pillText, "最新")

        let closeTimes = UnifiedDeviceSavesPresentation.appleRowPresentation(
            row: SavesModel.AppleRowState(device: iphone, status: .ready(.init(folders: ["save"], newest: t0.addingTimeInterval(1)))),
            macSave: .init(folders: ["save"], newest: t0),
            engineManaged: false, busy: false, hasBackups: false, duplicateName: false, loc: loc, dateText: fmt
        )
        XCTAssertEqual(closeTimes.pillText, "最新")

        // 4) Switch direct menu labels match "Switch Lite -> Mac" and "Mac -> Switch Lite"
        let swRow = SwitchGameDeviceStatus(
            deviceID: "aabbccddeeff0011", deviceName: "Switch Lite", model: "Switch Lite",
            host: "192.168.1.10", port: 45872, isOnline: true, isGameBusy: false, runningTitle: "",
            switchHash: "11111111111111111111111111111111", cloudHash: nil, cloudState: .disabled,
            cloudSaved: nil, switchSaved: t0, switchBytes: 128, switchFiles: 2,
            consistency: .conflict, lastSyncDate: nil, isFromOfflineCache: false, isFreshQuery: true
        )
        let swPres = UnifiedDeviceSavesPresentation.switchRowPresentation(
            row: swRow, hasCloudFolder: false, macHasSave: true, rowBusy: false, hasBackups: true, loc: loc, dateText: fmt
        )
        XCTAssertEqual(swPres.menuItems.first(where: { $0.value == "directPull" })?.label, "Switch Lite → Mac")
        XCTAssertEqual(swPres.menuItems.first(where: { $0.value == "directPush" })?.label, "Mac → Switch Lite")

        // 5) Unchecked action menu width fits longest text without a 66pt checkmark dead zone or clipping
        let labels = ["Mac → Klaus 的 iPhone", "Klaus 的 iPhone → Mac", "显示备份"]
        let actionMenuWidth = LauncherDropdownLayout.width(labels: labels, button: 88, showsCheckmark: false)
        let popupMenuWidth = LauncherDropdownLayout.width(labels: labels, button: 88, showsCheckmark: true)
        XCTAssertGreaterThanOrEqual(actionMenuWidth, 180)
        XCTAssertLessThan(actionMenuWidth, popupMenuWidth, "Action menu without checkmarks must not reserve dead checkmark column")
    }

    // MARK: - R3-02: Mac saves with valid .size records (default slot / non-default slot / legacy root) send cleanly and reject .size drift

    func testR302MacToDeviceFreezesValidSizeRecordsForDefaultSlotNonDefaultSlotLegacyAndRejectsSizeDrift() throws {
        let fm = FileManager.default
        let deviceContainer = root.appendingPathComponent("r302-ios", isDirectory: true)
        try fm.createDirectory(at: deviceContainer.appendingPathComponent("Documents"), withIntermediateDirectories: true)

        var copiedDestinations: [String] = []
        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                let dir = deviceContainer.appendingPathComponent(sub, isDirectory: true)
                guard fm.fileExists(atPath: dir.path) else {
                    return (false, "ERROR: No such file or directory")
                }
                var entries: [[String: Any]] = []
                if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]) {
                    for item in items {
                        let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey])
                        entries.append([
                            "name": item.lastPathComponent,
                            "resources": ["isDirectory": vals?.isDirectory == true, "fileSize": vals?.fileSize ?? 0],
                            "metadata": ["lastModDate": ISO8601DateFormatter().string(from: vals?.contentModificationDate ?? Date())],
                        ])
                    }
                }
                let data = (try? JSONSerialization.data(withJSONObject: ["result": ["files": entries]])) ?? Data()
                try? data.write(to: URL(fileURLWithPath: jsonOut))
                return (true, "")
            }
            if args.prefix(3) == ["device", "copy", "from"] {
                let src = deviceContainer.appendingPathComponent(args[args.firstIndex(of: "--source")! + 1])
                let dst = URL(fileURLWithPath: args[args.firstIndex(of: "--destination")! + 1])
                try? fm.removeItem(at: dst)
                do { try fm.copyItem(at: src, to: dst); return (true, "") } catch { return (false, "ERROR: \(error)") }
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                let src = URL(fileURLWithPath: args[args.firstIndex(of: "--source")! + 1])
                let dstSub = args[args.firstIndex(of: "--destination")! + 1]
                copiedDestinations.append(dstSub)
                let dst = deviceContainer.appendingPathComponent(dstSub)
                try? fm.removeItem(at: dst)
                do {
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: src, to: dst)
                    return (true, "")
                } catch {
                    return (false, "ERROR: \(error)")
                }
            }
            return (false, "unsupported")
        }

        // 1) Default slot (slot 1) with save.size and save_device.size freezes and sends cleanly
        let slot1Root = root.appendingPathComponent("r302-slot1", isDirectory: true)
        let slot1Save = slot1Root.appendingPathComponent("save", isDirectory: true)
        let slot1Device = slot1Root.appendingPathComponent("save_device", isDirectory: true)
        try write("acc-v1", to: slot1Save.appendingPathComponent("slot.sav"))
        try write("dev-v1", to: slot1Device.appendingPathComponent("dev.sav"))
        try Data("4096 0\n".utf8).write(to: URL(fileURLWithPath: slot1Save.path + ".size"))
        try Data("8192 0\n".utf8).write(to: URL(fileURLWithPath: slot1Save.path + "_device.size"))
        let slot1Hash = try XCTUnwrap(CloudSaveCheck.localSave(save: slot1Save, includeDevice: true)?.hash)

        let t1 = SaveTransfer(titleID: titleID, macSave: slot1Save, device: "UDID-R302", bundle: "org.nxnative.test", devicectl: control, userSlot: 1, scratch: root)
        copiedDestinations.removeAll()
        _ = try t1.macToDevice(
            expectedMacSourcePath: slot1Save.path,
            expectedMacHash: .some(slot1Hash),
            expectedDeviceBase: "Documents"
        )
        XCTAssertEqual(copiedDestinations, ["Documents/save", "Documents/save_device"])
        XCTAssertEqual(try String(contentsOf: deviceContainer.appendingPathComponent("Documents/save/slot.sav")), "acc-v1")

        // 2) save.size change after confirmation rejects with .authorizationStale and 0 copyTo
        try Data("16384 0\n".utf8).write(to: URL(fileURLWithPath: slot1Save.path + ".size"))
        copiedDestinations.removeAll()
        XCTAssertThrowsError(try t1.macToDevice(
            expectedMacSourcePath: slot1Save.path,
            expectedMacHash: .some(slot1Hash),
            expectedDeviceBase: "Documents"
        )) { err in
            XCTAssertEqual(err as? SaveTransfer.Failure, .authorizationStale)
        }
        XCTAssertTrue(copiedDestinations.isEmpty, "R3-02: mutated .size record must abort with 0 copyTo")

        // 3) Non-default slot (slot 2) with save_user2.size sends cleanly
        let slot2Save = slot1Root.appendingPathComponent("save_user2", isDirectory: true)
        try write("u2-v1", to: slot2Save.appendingPathComponent("slot.sav"))
        try Data("4096 0\n".utf8).write(to: URL(fileURLWithPath: slot2Save.path + ".size"))
        let slot2Hash = try XCTUnwrap(CloudSaveCheck.localSave(save: slot2Save, includeDevice: false)?.hash)
        let t2 = SaveTransfer(titleID: titleID, macSave: slot2Save, device: "UDID-R302", bundle: "org.nxnative.test", devicectl: control, userSlot: 2, scratch: root)
        copiedDestinations.removeAll()
        _ = try t2.macToDevice(
            expectedMacSourcePath: slot2Save.path,
            expectedMacHash: .some(slot2Hash),
            expectedDeviceBase: "Documents"
        )
        XCTAssertEqual(copiedDestinations, ["Documents/save_user2"])

        // 4) Legacy root (empty macSave, legacySave with save/slot.sav + save.size) sends cleanly
        let emptyMacSave = root.appendingPathComponent("r302-empty/save", isDirectory: true)
        let legacyRoot = root.appendingPathComponent("r302-legacy/save", isDirectory: true)
        try write("legacy-v1", to: legacyRoot.appendingPathComponent("slot.sav"))
        try Data("4096 0\n".utf8).write(to: URL(fileURLWithPath: legacyRoot.path + ".size"))
        let legacyHash = try XCTUnwrap(CloudSaveCheck.localSave(save: legacyRoot, includeDevice: true)?.hash)
        let tLegacy = SaveTransfer(titleID: titleID, macSave: emptyMacSave, legacySave: legacyRoot, device: "UDID-R302", bundle: "org.nxnative.test", devicectl: control, userSlot: 1, scratch: root)
        copiedDestinations.removeAll()
        _ = try tLegacy.macToDevice(
            expectedMacSourcePath: legacyRoot.path,
            expectedMacHash: .some(legacyHash),
            expectedDeviceBase: "Documents"
        )
        XCTAssertEqual(copiedDestinations, ["Documents/save"])
    }

    // MARK: - R3-03: Subdir errors, missing result.files, missing mtime counting, same-size/mtime content edits, wrong filenames all give 0 copyTo

    func testR303AppleStrictListingStructureMissingMtimeSameSizeContentDriftAndWrongFilenameEqualCountAllZeroCopyTo() throws {
        let fm = FileManager.default
        let deviceContainer = root.appendingPathComponent("r303-ios", isDirectory: true)
        let macSave = root.appendingPathComponent("r303-mac/save", isDirectory: true)
        let fixedDate = Date(timeIntervalSince1970: 1_760_000_000)

        try write("mac-payload", to: macSave.appendingPathComponent("slot.sav"), date: fixedDate)
        try write("AAAA1111", to: deviceContainer.appendingPathComponent("Documents/save/slot.sav"), date: fixedDate)

        // 0) Pure parser checks: missing result.files gives nil; files missing mtime count as files == 1
        XCTAssertNil(SaveTransfer.parseListingDetailed(Data("{\"ok\":true}".utf8), folderPrefix: "save"))
        let noMtimeJSON = Data("{\"result\":{\"files\":[{\"name\":\"slot.sav\",\"size\":8}]}}".utf8)
        let parsedNoMtime = try XCTUnwrap(SaveTransfer.parseListingDetailed(noMtimeJSON, folderPrefix: "save"))
        XCTAssertEqual(parsedNoMtime.files, 1)
        XCTAssertEqual(parsedNoMtime.manifest.map(\.path), ["save/slot.sav"])
        XCTAssertEqual(parsedNoMtime.manifest.first?.size, 8)
        XCTAssertNil(parsedNoMtime.manifest.first?.modified)
        XCTAssertFalse(SaveTransfer.isMissingSubdirectoryError("ERROR: container missing"))
        XCTAssertFalse(SaveTransfer.isMissingSubdirectoryError("ERROR: device not found"))
        XCTAssertTrue(SaveTransfer.isMissingSubdirectoryError("ERROR: No such file or directory"))

        enum SubdirFaultMode { case none, ambiguousSubdirError, missingResultFiles, swapFilenameOnCopyFrom }
        var mode: SubdirFaultMode = .none
        var copyToCalls = 0

        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                if sub == "Documents/save" {
                    switch mode {
                    case .ambiguousSubdirError:
                        return (false, "ERROR: app container missing or transport dropped")
                    case .missingResultFiles:
                        try? Data("{\"ok\":true}".utf8).write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    case .none, .swapFilenameOnCopyFrom:
                        break
                    }
                }
                let dir = deviceContainer.appendingPathComponent(sub, isDirectory: true)
                guard fm.fileExists(atPath: dir.path) else {
                    return (false, "ERROR: No such file or directory")
                }
                var entries: [[String: Any]] = []
                if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]) {
                    for item in items {
                        let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey])
                        entries.append([
                            "name": item.lastPathComponent,
                            "resources": ["isDirectory": vals?.isDirectory == true, "fileSize": vals?.fileSize ?? 0],
                            "metadata": ["lastModDate": ISO8601DateFormatter().string(from: vals?.contentModificationDate ?? fixedDate)],
                        ])
                    }
                }
                let data = (try? JSONSerialization.data(withJSONObject: ["result": ["files": entries]])) ?? Data()
                try? data.write(to: URL(fileURLWithPath: jsonOut))
                return (true, "")
            }
            if args.prefix(3) == ["device", "copy", "from"] {
                let src = deviceContainer.appendingPathComponent(args[args.firstIndex(of: "--source")! + 1])
                let dst = URL(fileURLWithPath: args[args.firstIndex(of: "--destination")! + 1])
                try? fm.removeItem(at: dst)
                do {
                    try fm.copyItem(at: src, to: dst)
                    if mode == .swapFilenameOnCopyFrom {
                        let orig = dst.appendingPathComponent("slot.sav")
                        let alt = dst.appendingPathComponent("wrong_name.sav")
                        if fm.fileExists(atPath: orig.path) {
                            try fm.moveItem(at: orig, to: alt)
                        }
                    }
                    return (true, "")
                } catch {
                    return (false, "ERROR: \(error)")
                }
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                copyToCalls += 1
                return (true, "")
            }
            return (false, "unsupported")
        }

        let transfer = SaveTransfer(titleID: titleID, macSave: macSave, device: "UDID-R303", bundle: "org.nxnative.test", devicectl: control, userSlot: 1, scratch: root)
        let before = try transfer.readDevice()
        let beforeDigest = try transfer.snapshotDeviceContentDigest(at: before.resolvedBase, folders: before.folders)
        XCTAssertNotNil(beforeDigest)

        // 1) Ambiguous error on Documents/save alone (while Documents succeeds) refuses write with 0 copyTo
        mode = .ambiguousSubdirError
        XCTAssertThrowsError(try transfer.macToDevice(
            expectedDeviceBase: before.resolvedBase,
            expectedDeviceManifest: before.manifest,
            expectedDeviceContentDigest: .some(beforeDigest)
        ))
        XCTAssertEqual(copyToCalls, 0)

        // 2) Valid JSON missing result.files on subdir throws parse error with 0 copyTo
        mode = .missingResultFiles
        XCTAssertThrowsError(try transfer.macToDevice(
            expectedDeviceBase: before.resolvedBase,
            expectedDeviceManifest: before.manifest,
            expectedDeviceContentDigest: .some(beforeDigest)
        ))
        XCTAssertEqual(copyToCalls, 0)

        // 3) Equal count with wrong filename (manifest save/slot.sav 8B, read back save/wrong_name.sav 8B) throws authorizationStale with 0 copyTo
        mode = .swapFilenameOnCopyFrom
        XCTAssertThrowsError(try transfer.macToDevice(
            expectedDeviceBase: before.resolvedBase,
            expectedDeviceManifest: before.manifest,
            expectedDeviceContentDigest: .some(beforeDigest)
        )) { err in
            XCTAssertEqual(err as? SaveTransfer.Failure, .authorizationStale)
        }
        XCTAssertEqual(copyToCalls, 0)

        // 4) Same name, size (8B), and mtime with content changed AAAA1111 -> BBBB2222 throws authorizationStale with 0 copyTo
        mode = .none
        try write("BBBB2222", to: deviceContainer.appendingPathComponent("Documents/save/slot.sav"), date: fixedDate)
        XCTAssertThrowsError(try transfer.macToDevice(
            expectedDeviceBase: before.resolvedBase,
            expectedDeviceManifest: before.manifest,
            expectedDeviceContentDigest: .some(beforeDigest)
        )) { err in
            XCTAssertEqual(err as? SaveTransfer.Failure, .authorizationStale)
        }
        XCTAssertEqual(copyToCalls, 0, "R3-03: same-size same-mtime content mutation must abort with 0 copyTo")
    }

    // MARK: - R4-01: Subdir read failures (including "Unable to read item at path") and invalid children reject with 0 copyTo

    func testR401ParentListedSubdirReadFailureAndMalformedNestedChildrenRejectZeroCopyToWhileTrueEmptyAllowsFirstWrite() throws {
        let fm = FileManager.default
        let macSave = root.appendingPathComponent("r401-mac/save", isDirectory: true)
        try write("mac-r401", to: macSave.appendingPathComponent("slot.sav"))

        // 0) Static rule checks: remove broad "item at path" / "unable to read" matching and reject invalid children/contradictory entries
        XCTAssertFalse(SaveTransfer.isMissingSubdirectoryError("Unable to read item at path Documents/save"))
        XCTAssertFalse(SaveTransfer.isMissingSubdirectoryError("Underlying transport error\nUnable to read item at path Documents/save"))
        XCTAssertNil(SaveTransfer.parseListingDetailed(
            Data(#"{"result":{"files":[{"name":"sub","type":"directory","children":"bad"}]}}"#.utf8),
            folderPrefix: "save"
        ))
        XCTAssertNil(SaveTransfer.parseListingDetailed(
            Data(#"{"result":{"files":[{"name":"a.sav","type":"file","children":[]}]}}"#.utf8),
            folderPrefix: "save"
        ))

        enum CaseMode {
            case parentListedSaveReadFailed
            case malformedChildrenString
            case trulyEmptyDevice
        }
        var mode: CaseMode = .parentListedSaveReadFailed
        var copyToCalls = 0
        var copiedDestinations: [String] = []

        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                switch mode {
                case .parentListedSaveReadFailed:
                    if sub == "Documents" {
                        let data = Data(#"{"result":{"files":[{"name":"save","type":"directory"}]}}"#.utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    if sub == "Documents/save" {
                        return (false, "ERROR: CoreDevice I/O failure\nUnable to read item at path Documents/save")
                    }
                    return (false, "ERROR: No such file or directory")

                case .malformedChildrenString:
                    if sub == "Documents" {
                        let data = Data(#"{"result":{"files":[{"name":"save","type":"directory"}]}}"#.utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    if sub == "Documents/save" {
                        let data = Data(#"{"result":{"files":[{"name":"sub","type":"directory","children":"bad"}]}}"#.utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    return (false, "ERROR: No such file or directory")

                case .trulyEmptyDevice:
                    if sub == "Documents" {
                        let data = Data(#"{"result":{"files":[]}}"#.utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    return (false, "ERROR: No such file or directory")
                }
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                copyToCalls += 1
                copiedDestinations.append(args[args.firstIndex(of: "--destination")! + 1])
                return (true, "")
            }
            return (false, "unsupported")
        }

        let transfer = SaveTransfer(
            titleID: titleID, macSave: macSave, device: "UDID-R401", bundle: "org.nxnative.test",
            devicectl: control, userSlot: 1, scratch: root
        )

        // 1) Parent lists save, both reads of Documents/save fail with "Unable to read item at path Documents/save"
        //    -> both discovery and lock re-check refuse write with 0 copyTo
        mode = .parentListedSaveReadFailed
        XCTAssertThrowsError(try transfer.readDevice())
        XCTAssertThrowsError(try transfer.macToDevice())
        XCTAssertEqual(copyToCalls, 0, "R4-01: parent-listed save read error must abort with 0 copyTo")

        // 2) Recursive listing returns invalid children type ("bad")
        //    -> both discovery and lock re-check reject with 0 copyTo
        mode = .malformedChildrenString
        XCTAssertThrowsError(try transfer.readDevice())
        XCTAssertThrowsError(try transfer.macToDevice())
        XCTAssertEqual(copyToCalls, 0, "R4-01: malformed non-array children must abort with 0 copyTo")

        // 3) Truly empty directory (Documents has no save and subdir reports No such file) allows initial write
        mode = .trulyEmptyDevice
        let emptyContents = try transfer.readDevice()
        XCTAssertTrue(emptyContents.folders.isEmpty)
        let backup = try transfer.macToDevice(
            expectedDeviceBase: "Documents",
            expectedDeviceManifest: [],
            expectedDeviceFolders: [],
            expectedDeviceContentDigest: .some(nil)
        )
        XCTAssertNil(backup)
        XCTAssertEqual(copyToCalls, 1)
        XCTAssertEqual(copiedDestinations, ["Documents/save"])
    }

    // MARK: - R5-01: Mixed parent listing + child ENOENT, normal parent listing save + root ENOENT, explicit null nested keys all give 0 copyTo

    func testR501MixedParentSubitemENOENTRootENOENTWithParentGuardAndNullNestedKeysAllZeroCopyTo() throws {
        let macSave = root.appendingPathComponent("r501-mac/save", isDirectory: true)
        try write("mac-r501", to: macSave.appendingPathComponent("slot.sav"))

        // 0) Exact path boundary and explicit NSNull unit tests
        XCTAssertFalse(
            SaveTransfer.isMissingSubdirectoryError("No such file or directory: Documents/save/tmp", requestedPath: "Documents/save"),
            "R5-01: child path ENOENT must never match parent directory root"
        )
        XCTAssertTrue(
            SaveTransfer.isMissingSubdirectoryError("No such file or directory: Documents/save", requestedPath: "Documents/save")
        )
        for nullKey in ["children", "files", "contents"] {
            let payload = Data("{\"result\":{\"files\":[{\"name\":\"sub\",\"type\":\"directory\",\"\(nullKey)\":null}]}}".utf8)
            XCTAssertNil(
                SaveTransfer.parseListingDetailed(payload, folderPrefix: "save"),
                "R5-01: explicit null for '\(nullKey)' must invalidate entire listing"
            )
        }

        enum R5Mode {
            case mixedParentAndSubitemENOENT
            case plainParentListedSaveAndRootENOENT
            case nullChildrenKey(String)
        }
        var mode: R5Mode = .mixedParentAndSubitemENOENT
        var copyToCalls = 0

        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                switch mode {
                case .mixedParentAndSubitemENOENT:
                    // Documents contains games, same-named <titleID>, and save while games/<titleID> is absent;
                    // reading Documents/save reports child tmp ENOENT (no fatalHints)
                    if sub == "Documents" {
                        let data = Data("{\"result\":{\"files\":[{\"name\":\"games\",\"type\":\"directory\"},{\"name\":\"\(self.titleID)\",\"type\":\"directory\"},{\"name\":\"save\",\"type\":\"directory\"}]}}".utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    if sub == "Documents/games/\(self.titleID)" {
                        return (false, "No such file or directory: Documents/games/\(self.titleID)")
                    }
                    if sub == "Documents/save" {
                        return (false, "No such file or directory: Documents/save/tmp")
                    }
                    return (false, "No such file or directory: \(sub)")

                case .plainParentListedSaveAndRootENOENT:
                    // Normal parent listing save (without games/<titleID>), reading Documents/save reports root ENOENT (no fatalHints)
                    if sub == "Documents" {
                        let data = Data(#"{"result":{"files":[{"name":"save","type":"directory"}]}}"#.utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    if sub == "Documents/save" {
                        return (false, "No such file or directory: Documents/save")
                    }
                    return (false, "No such file or directory: \(sub)")

                case .nullChildrenKey(let key):
                    if sub == "Documents" {
                        let data = Data(#"{"result":{"files":[{"name":"save","type":"directory"}]}}"#.utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    if sub == "Documents/save" {
                        let data = Data("{\"result\":{\"files\":[{\"name\":\"sub\",\"type\":\"directory\",\"\(key)\":null}]}}".utf8)
                        try? data.write(to: URL(fileURLWithPath: jsonOut))
                        return (true, "")
                    }
                    return (false, "No such file or directory: \(sub)")
                }
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                copyToCalls += 1
                return (true, "")
            }
            return (false, "unsupported")
        }

        let transfer = SaveTransfer(
            titleID: titleID, macSave: macSave, device: "UDID-R501", bundle: "org.nxnative.test",
            devicectl: control, userSlot: 1, scratch: root
        )

        // 1) Mixed parent listing + child ENOENT -> rejected in discovery and lock re-check with 0 copyTo
        mode = .mixedParentAndSubitemENOENT
        XCTAssertThrowsError(try transfer.readDevice())
        XCTAssertThrowsError(try transfer.macToDevice())
        XCTAssertEqual(copyToCalls, 0, "R5-01: mixed parent + child ENOENT must abort with 0 copyTo")

        // 2) Normal parent listing save + root ENOENT (no fatalHints) -> independently proves parent guard catches ENOENT with 0 copyTo
        mode = .plainParentListedSaveAndRootENOENT
        XCTAssertThrowsError(try transfer.readDevice())
        XCTAssertThrowsError(try transfer.macToDevice())
        XCTAssertEqual(copyToCalls, 0, "R5-01: parent-listed save receiving root ENOENT must abort with 0 copyTo")

        // 3) Explicit null nested keys (children / files / contents) -> rejected in discovery and lock re-check with 0 copyTo
        for nullKey in ["children", "files", "contents"] {
            mode = .nullChildrenKey(nullKey)
            XCTAssertThrowsError(try transfer.readDevice())
            XCTAssertThrowsError(try transfer.macToDevice())
            XCTAssertEqual(copyToCalls, 0, "R5-01: explicit null '\(nullKey)' must abort with 0 copyTo")
        }
    }

    // MARK: - Real xcrun devicectl multiline stderr + structured JSON error regressions

    func testRealDevicectlENOENTStderrAndStructuredJSONAllowMissingSubdirsWhileRejectingChildPathAndNonENOENT() throws {
        let appUUID = "A335A2CC-B3CF-4C75-AC7F-EC4C1D714AE9"
        let bundleID = "org.nxnative.shell.GX4QTQ4639"

        func realDevicectlENOENTStderr(nsFilePath: String, leafName: String) -> String {
            """
            ERROR: The system failed to get a list of files on the remote device. (com.apple.dt.CoreDeviceError error 7001 (0x1B59))
                   domain = App data container for \(bundleID)
                   username = mobile
                   NSFilePath = \(nsFilePath)
                   ----------------------------------------
                       The file “\(leafName)” couldn’t be opened because there is no such file. (NSCocoaErrorDomain error 260 (0x104))
                       NSFilePath = /private/var/mobile/Containers/Data/Application/\(appUUID)/\(nsFilePath)
                       NSURL = file:///private/var/mobile/Containers/Data/Application/\(appUUID)/\(nsFilePath)
                   ----------------------------------------
                           The operation couldn’t be completed. No such file or directory (NSPOSIXErrorDomain error 2 (0x02))
            """
        }

        func realDevicectlErrorJSON(
            topDomain: String = "com.apple.dt.CoreDeviceError",
            topCode: Int = 7001,
            nsFilePath: String,
            cocoaCode: Int = 260,
            posixCode: Int = 2,
            underlyingPhysicalPath: String? = nil
        ) -> Data {
            let physical = underlyingPhysicalPath ?? "/private/var/mobile/Containers/Data/Application/\(appUUID)/\(nsFilePath)"
            let obj: [String: Any] = [
                "error": [
                    "code": topCode,
                    "domain": topDomain,
                    "userInfo": [
                        "NSFilePath": ["string": nsFilePath],
                        "NSLocalizedDescription": ["string": "The system failed to get a list of files on the remote device."],
                        "domain": ["string": "App data container for \(bundleID)"],
                        "username": ["string": "mobile"],
                        "NSUnderlyingError": [
                            "error": [
                                "code": cocoaCode,
                                "domain": "NSCocoaErrorDomain",
                                "userInfo": [
                                    "NSFilePath": ["string": physical],
                                    "NSURL": ["url": "file://\(physical)"],
                                    "NSUnderlyingError": [
                                        "error": [
                                            "code": posixCode,
                                            "domain": "NSPOSIXErrorDomain",
                                            "userInfo": [:]
                                        ]
                                    ]
                                ]
                            ]
                        ]
                    ]
                ],
                "errorSignature": "(\(topDomain) \(topCode) (NSCocoaErrorDomain \(cocoaCode) (NSPOSIXErrorDomain \(posixCode))))"
            ]
            return try! JSONSerialization.data(withJSONObject: obj)
        }

        // 1) Real devicectl ENOENT (text fallback + structured JSON) for save_device / Documents/save / Documents/games/<TID> returns true
        let missingPaths = [
            ("Documents/games/\(titleID)/save_device", "save_device"),
            ("Documents/save", "save"),
            ("Documents/games/\(titleID)", titleID),
        ]
        for (path, leaf) in missingPaths {
            let stderr = realDevicectlENOENTStderr(nsFilePath: path, leafName: leaf)
            let json = realDevicectlErrorJSON(nsFilePath: path)
            XCTAssertTrue(
                SaveTransfer.isMissingSubdirectoryError(stderr, requestedPath: path),
                "Real devicectl ENOENT stderr must be recognized for missing '\(path)'"
            )
            XCTAssertTrue(
                SaveTransfer.isMissingSubdirectoryError(stderr, requestedPath: path, jsonOutput: json),
                "Real devicectl ENOENT JSON must be recognized for missing '\(path)'"
            )
        }

        // 2) Same multiline format with child NSFilePath Documents/save/tmp or /Documents/save/tmp strictly returns false
        let childStderr = realDevicectlENOENTStderr(nsFilePath: "Documents/save/tmp", leafName: "tmp")
        let childJSON = realDevicectlErrorJSON(nsFilePath: "Documents/save/tmp")
        XCTAssertFalse(
            SaveTransfer.isMissingSubdirectoryError(childStderr, requestedPath: "Documents/save"),
            "Real devicectl child ENOENT stderr must be rejected"
        )
        XCTAssertFalse(
            SaveTransfer.isMissingSubdirectoryError(childStderr, requestedPath: "Documents/save", jsonOutput: childJSON),
            "Real devicectl child ENOENT JSON must be rejected"
        )
        XCTAssertFalse(
            SaveTransfer.isMissingSubdirectoryError("No such file or directory: /Documents/save/tmp", requestedPath: "Documents/save"),
            "Leading-slash child path /Documents/save/tmp must be rejected"
        )
        XCTAssertFalse(
            SaveTransfer.isMissingSubdirectoryError(
                "No such file or directory: /private/var/mobile/Containers/Data/Application/\(appUUID)/Documents/save/tmp",
                requestedPath: "Documents/save"
            ),
            "Absolute container child path ENOENT must be rejected"
        )
        // Matching top-level NSFilePath with child underlying path must also be rejected in JSON check
        let mismatchedUnderlyingJSON = realDevicectlErrorJSON(
            nsFilePath: "Documents/save",
            underlyingPhysicalPath: "/private/var/mobile/Containers/Data/Application/\(appUUID)/Documents/save/tmp"
        )
        XCTAssertFalse(
            SaveTransfer.isMissingSubdirectoryError(
                realDevicectlENOENTStderr(nsFilePath: "Documents/save", leafName: "save"),
                requestedPath: "Documents/save",
                jsonOutput: mismatchedUnderlyingJSON
            ),
            "Mismatched underlying physical child path in JSON must be rejected"
        )

        // 3) Missing container / disconnected / locked / permission denied / non-260/2 code all return false
        let nonMissingCases: [(String, Data?)] = [
            ("ERROR: App container not found for \(bundleID). No such file or directory", nil),
            ("ERROR: The application is not installed on the device. No such file", nil),
            ("ERROR: Device is locked; enter passcode. No such file", nil),
            ("ERROR: Device is not connected. No such file", nil),
            ("ERROR: Permission denied opening Documents/save (NSCocoaErrorDomain error 257)", nil),
            (
                realDevicectlENOENTStderr(nsFilePath: "Documents/save", leafName: "save"),
                realDevicectlErrorJSON(nsFilePath: "Documents/save", cocoaCode: 257, posixCode: 13)
            ),
            (
                realDevicectlENOENTStderr(nsFilePath: "Documents/save", leafName: "save"),
                realDevicectlErrorJSON(topDomain: "com.apple.dt.CoreDeviceError", topCode: 3002, nsFilePath: "Documents/save")
            ),
        ]
        for (stderr, json) in nonMissingCases {
            XCTAssertFalse(
                SaveTransfer.isMissingSubdirectoryError(stderr, requestedPath: "Documents/save", jsonOutput: json),
                "Non-ENOENT / fatal error must return false: \(stderr)"
            )
        }

        // 4) End-to-end resolveDevice + macToDevice on shared-shell layout (Documents/games/<TID>/save only) reads cleanly;
        // child ENOENT strictly throws with 0 copyTo
        let macSave = root.appendingPathComponent("real-devicectl-mac/save", isDirectory: true)
        try write("mac-data", to: macSave.appendingPathComponent("slot.sav"))
        var simulateChildENOENTOnDocumentsSave = false
        var copyToCalls = 0

        let control = DeviceControl { args in
            if args.prefix(3) == ["device", "info", "files"] {
                let sub = args[args.firstIndex(of: "--subdirectory")! + 1]
                let jsonOut = args[args.firstIndex(of: "--json-output")! + 1]
                if sub == "Documents" {
                    let entries = simulateChildENOENTOnDocumentsSave
                        ? #"[{"name":"games","relativePath":"games","resources":{"isDirectory":true}},{"name":"save","relativePath":"save","resources":{"isDirectory":true}},{"name":"shell-log.txt","relativePath":"shell-log.txt","resources":{"isDirectory":false}}]"#
                        : #"[{"name":"games","relativePath":"games","resources":{"isDirectory":true}},{"name":"shell-log.txt","relativePath":"shell-log.txt","resources":{"isDirectory":false}}]"#
                    let payload = Data("{\"result\":{\"files\":\(entries)}}".utf8)
                    try? payload.write(to: URL(fileURLWithPath: jsonOut))
                    return (true, "")
                }
                if sub == "Documents/games/\(self.titleID)" {
                    let payload = Data(#"{"result":{"files":[{"name":"romfs.img","relativePath":"romfs.img","resources":{"isDirectory":false}},{"name":"save","relativePath":"save","resources":{"isDirectory":true}}]}}"#.utf8)
                    try? payload.write(to: URL(fileURLWithPath: jsonOut))
                    return (true, "")
                }
                if sub == "Documents/games/\(self.titleID)/save" {
                    let payload = Data(#"{"result":{"files":[{"name":"0","relativePath":"0","resources":{"isDirectory":true}},{"name":"0/game_data.sav","relativePath":"0/game_data.sav","metadata":{"lastModDate":"2026-12-20T14:08:40.000Z","size":1024},"resources":{"isDirectory":false}}]}}"#.utf8)
                    try? payload.write(to: URL(fileURLWithPath: jsonOut))
                    return (true, "")
                }
                if sub == "Documents/save" && simulateChildENOENTOnDocumentsSave {
                    let errJSON = realDevicectlErrorJSON(nsFilePath: "Documents/save/tmp")
                    try? errJSON.write(to: URL(fileURLWithPath: jsonOut))
                    return (false, realDevicectlENOENTStderr(nsFilePath: "Documents/save/tmp", leafName: "tmp"))
                }
                let leaf = (sub as NSString).lastPathComponent
                let errJSON = realDevicectlErrorJSON(nsFilePath: sub)
                try? errJSON.write(to: URL(fileURLWithPath: jsonOut))
                return (false, realDevicectlENOENTStderr(nsFilePath: sub, leafName: leaf))
            }
            if args.prefix(3) == ["device", "copy", "to"] {
                copyToCalls += 1
                return (true, "")
            }
            return (false, "unsupported")
        }

        let transfer = SaveTransfer(
            titleID: titleID, macSave: macSave, device: "00008150-000E75901408401C", bundle: bundleID,
            devicectl: control, userSlot: 1, scratch: root
        )

        let resolved = try transfer.resolveDevice()
        XCTAssertEqual(resolved.base, "Documents/games/\(titleID)")
        XCTAssertEqual(resolved.contents.folders, ["save"])
        XCTAssertEqual(resolved.contents.manifest.map(\.path), ["save/0/game_data.sav"])
        XCTAssertEqual(resolved.contents.manifest.map(\.size), [1024])

        // Trigger child Documents/save/tmp ENOENT on Documents/save -> strictly throws with 0 copyTo
        simulateChildENOENTOnDocumentsSave = true
        XCTAssertThrowsError(try transfer.resolveDevice())
        XCTAssertThrowsError(try transfer.macToDevice())
        XCTAssertEqual(copyToCalls, 0, "Child path ENOENT in real devicectl format must abort with 0 copyTo")
    }
}
