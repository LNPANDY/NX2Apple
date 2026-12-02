import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
@testable import NXCore
@testable import NXLauncher
@testable import NXModel

@MainActor final class SaveImportSheetTests: IsolatedDefaultsTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("save-import-sheet-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    func testSaveImportSheetShowsMismatchOverrideAndBlocksConfirmUntilEnabled() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let loc = Localizer(.en)
        let pad = PadFocus()
        let wrongTID = "0100FD8022DAA000"
        let expectedTID = "010099C022B96000"
        let plan = SaveImportPlan.galleryPlaceholder(
            sourceSummary: "/tmp/0x\(wrongTID) Galaxy 2/20260410-183022 Davy",
            kind: .checkpointFolder(titleID: wrongTID),
            entries: [SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/GameData.bin", byteCount: 1024)],
            hasExistingTargetSave: true,
            recommendedMode: .replace,
            detectedTitleID: wrongTID,
            titleIDMismatch: SaveTitleIDMismatch(expected: expectedTID, found: wrongTID)
        )

        var confirmed: (mode: SaveImportMode, override: Bool)?
        let view = SaveImportSheet(
            gameName: "Super Mario Galaxy",
            plan: plan,
            target: "/tmp/save/\(expectedTID)",
            cancel: {},
            confirm: { _, mode, allowMismatch in
                confirmed = (mode, allowMismatch)
            }
        )
        .environmentObject(loc)
        .environmentObject(pad)
        .launcherDropdownHost()

        let window = OffscreenWindow(size: NSSize(width: 600, height: 700))
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        let frames = pad.frames["saveimport", default: []]
        XCTAssertTrue(frames.contains { $0.id == "saveimport.override" }, "Mismatch override toggle should register")
        XCTAssertFalse(frames.contains { $0.id == "saveimport.confirm" }, "Import must be disabled until override is toggled on")

        pad.focused = "saveimport.confirm"
        pad.activate()
        XCTAssertNil(confirmed)

        pad.focused = "saveimport.override"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertTrue(
            pad.frames["saveimport", default: []].contains { $0.id == "saveimport.confirm" },
            "Toggling override must enable Import button"
        )
        pad.focused = "saveimport.confirm"
        pad.activate()
        XCTAssertEqual(confirmed?.override, true)
    }

    func testSaveImportSheetShowsSnapshotPickerWhenMultipleBackupsExist() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let loc = Localizer(.en)
        let pad = PadFocus()
        let tid = "010099C022B96000"
        let snap1 = SaveImportSnapshot.galleryPlaceholder(
            id: "20260412-091500 Davy",
            label: "20260412-091500 Davy",
            sourceSummary: "/tmp/0x\(tid)/20260412-091500 Davy",
            kind: .checkpointFolder(titleID: tid),
            entries: [SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/GameData.bin", byteCount: 2048)],
            detectedTitleID: tid
        )
        let snap2 = SaveImportSnapshot.galleryPlaceholder(
            id: "20260410-183022 Guest",
            label: "20260410-183022 Guest",
            sourceSummary: "/tmp/0x\(tid)/20260410-183022 Guest",
            kind: .checkpointFolder(titleID: tid),
            entries: [SaveImportEntry(targetFolder: "save", relativePath: "MarioGalaxy/GameData.bin", byteCount: 1024)],
            detectedTitleID: tid
        )
        let plan = SaveImportPlan.galleryPlaceholder(
            sourceSummary: snap1.sourceSummary,
            kind: .checkpointFolder(titleID: tid),
            entries: snap1.entries,
            hasExistingTargetSave: true,
            recommendedMode: .replace,
            detectedTitleID: tid,
            snapshots: [snap1, snap2],
            selectedSnapshotID: snap1.id
        )

        var confirmedSummary: String?
        let view = SaveImportSheet(
            gameName: "Super Mario Galaxy",
            plan: plan,
            target: "/tmp/save/\(tid)",
            cancel: {},
            confirm: { chosenPlan, _, _ in
                confirmedSummary = chosenPlan.sourceSummary
            }
        )
        .environmentObject(loc)
        .environmentObject(pad)
        .launcherDropdownHost()

        let window = OffscreenWindow(size: NSSize(width: 600, height: 700))
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        let frames = pad.frames["saveimport", default: []]
        XCTAssertTrue(frames.contains { $0.id == "saveimport.snapshot" }, "Multi-backup import should show snapshot picker")

        pad.focused = "saveimport.snapshot"
        pad.activate()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        pad.focused = "saveimport.confirm"
        pad.activate()
        XCTAssertEqual(confirmedSummary, snap2.sourceSummary)
    }
}
