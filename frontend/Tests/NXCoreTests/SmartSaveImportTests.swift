import Darwin
import Foundation
import XCTest
@testable import NXCore

final class SmartSaveImportTests: XCTestCase {
    private var root: URL!
    private let galaxy1TID = "010099C022B96000"
    private let galaxy2TID = "0100FD8022DAA000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("smart-save-import-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ url: URL, _ content: String = "data", modDate: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        if let modDate {
            try FileManager.default.setAttributes([.modificationDate: modDate], ofItemAtPath: url.path)
        }
    }

    private func buildPythonZip(at zipURL: URL, entries: [(name: String, data: Data)]) throws {
        let staging = root.appendingPathComponent("zip-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        var manifest: [[String: Any]] = []
        for (idx, item) in entries.enumerated() {
            let p = staging.appendingPathComponent("p-\(idx).bin")
            try item.data.write(to: p)
            manifest.append(["name": item.name, "payload": p.path])
        }
        let manifestURL = staging.appendingPathComponent("manifest.json")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        let script = """
        import json, sys, zipfile
        with open(sys.argv[1], "r", encoding="utf-8") as f:
            items = json.load(f)
        with zipfile.ZipFile(sys.argv[2], "w") as zf:
            for it in items:
                with open(it["payload"], "rb") as pf:
                    data = pf.read()
                zi = zipfile.ZipInfo(it["name"])
                zi.compress_type = zipfile.ZIP_DEFLATED
                zf.writestr(zi, data)
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", script, manifestURL.path, zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    func testCheckpointWrapperUnwrapsAndPreservesGameInternalDirectories() throws {
        let save = root.appendingPathComponent("mac/save")
        let checkpointRoot = root.appendingPathComponent("0x\(galaxy1TID) Super Mario Galaxy")
        let snapshot = checkpointRoot.appendingPathComponent("20260410-183022 Davy")
        try write(snapshot.appendingPathComponent("MarioGalaxy/GameData.bin"), "galaxy1-save")
        try write(snapshot.appendingPathComponent("MarioGalaxy/Config.bin"), "cfg")

        let plan = try SaveImport.preview([checkpointRoot], expectedTitleID: galaxy1TID, into: save)
        XCTAssertEqual(plan.kind, .checkpointFolder(titleID: galaxy1TID))
        XCTAssertNil(plan.titleIDMismatch)
        XCTAssertEqual(plan.detectedTitleID, galaxy1TID)
        XCTAssertEqual(plan.entries.map(\.displayPath).sorted(), [
            "save/MarioGalaxy/Config.bin",
            "save/MarioGalaxy/GameData.bin",
        ])

        _ = try SaveImport.execute(plan, into: save, mode: .replace, gameRunning: false, volumeHolds: { _ in true })
        XCTAssertEqual(try String(contentsOf: save.appendingPathComponent("MarioGalaxy/GameData.bin")), "galaxy1-save")
        XCTAssertFalse(FileManager.default.fileExists(atPath: save.appendingPathComponent("20260410-183022 Davy").path))

        // Selecting the inner snapshot folder directly also discovers the parent Checkpoint Title ID.
        let directPlan = try SaveImport.preview([snapshot], expectedTitleID: galaxy1TID, into: save)
        XCTAssertEqual(directPlan.kind, .checkpointFolder(titleID: galaxy1TID))
        XCTAssertNil(directPlan.titleIDMismatch)
        XCTAssertEqual(directPlan.entries.map(\.displayPath).sorted(), [
            "save/MarioGalaxy/Config.bin",
            "save/MarioGalaxy/GameData.bin",
        ])
    }

    func testTitleIDMismatchBlocksByDefaultAndAllowsExplicitOverrideForFolderAndJKSVZip() throws {
        let save = root.appendingPathComponent("mac/save")
        try write(save.appendingPathComponent("MarioGalaxy/GameData.bin"), "original-g1")

        let galaxy2Checkpoint = root.appendingPathComponent("0x\(galaxy2TID) Super Mario Galaxy 2")
        try write(galaxy2Checkpoint.appendingPathComponent("20260410-183022 Davy/MarioGalaxy/GameData.bin"), "galaxy2-save")

        // Strict preview throws by default.
        XCTAssertThrowsError(try SaveImport.preview([galaxy2Checkpoint], expectedTitleID: galaxy1TID, into: save)) { err in
            XCTAssertEqual(err as? SaveImportFailure, .titleIDMismatch(expected: galaxy1TID, found: galaxy2TID))
        }

        // UI preview records mismatch without throwing.
        let mismatchPlan = try SaveImport.preview([galaxy2Checkpoint], expectedTitleID: galaxy1TID, into: save, allowTitleIDMismatch: true)
        XCTAssertEqual(mismatchPlan.titleIDMismatch, SaveTitleIDMismatch(expected: galaxy1TID, found: galaxy2TID))

        // Executing without override still refuses.
        XCTAssertThrowsError(try SaveImport.execute(mismatchPlan, into: save, mode: .replace, gameRunning: false, volumeHolds: { _ in true })) { err in
            XCTAssertEqual(err as? SaveImportFailure, .titleIDMismatch(expected: galaxy1TID, found: galaxy2TID))
        }
        XCTAssertEqual(try String(contentsOf: save.appendingPathComponent("MarioGalaxy/GameData.bin")), "original-g1")

        // Explicit override succeeds and backs up existing save.
        let backup = try XCTUnwrap(
            try SaveImport.execute(
                mismatchPlan,
                into: save,
                mode: .replace,
                gameRunning: false,
                allowTitleIDMismatch: true,
                volumeHolds: { _ in true }
            )
        )
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("save/MarioGalaxy/GameData.bin")), "original-g1")
        XCTAssertEqual(try String(contentsOf: save.appendingPathComponent("MarioGalaxy/GameData.bin")), "galaxy2-save")

        // Same mismatch override flow works for JKSV .zip archives.
        let tidNum = try XCTUnwrap(UInt64(galaxy2TID, radix: 16))
        let zipURL = root.appendingPathComponent("galaxy2.zip")
        try buildPythonZip(at: zipURL, entries: [
            (".nx_save_meta.bin", JKSVArchive.Meta(titleID: tidNum, saveType: 1).encode()),
            ("MarioGalaxy/GameData.bin", Data("zip-g2".utf8)),
        ])
        let zipMismatch = try SaveImport.preview([zipURL], expectedTitleID: galaxy1TID, into: save, allowTitleIDMismatch: true)
        XCTAssertEqual(zipMismatch.titleIDMismatch, SaveTitleIDMismatch(expected: galaxy1TID, found: galaxy2TID))
        XCTAssertThrowsError(try SaveImport.execute(zipMismatch, into: save, mode: .replace, gameRunning: false, volumeHolds: { _ in true }))
        _ = try SaveImport.execute(zipMismatch, into: save, mode: .replace, gameRunning: false, allowTitleIDMismatch: true, volumeHolds: { _ in true })
        XCTAssertEqual(try String(contentsOf: save.appendingPathComponent("MarioGalaxy/GameData.bin")), "zip-g2")
    }

    func testUnzippedJKSVFoldersStripMetaAndRouteDeviceSaveAcrossDepths() throws {
        let save = root.appendingPathComponent("jksv/save")
        let tidNum = try XCTUnwrap(UInt64(galaxy1TID, radix: 16))
        let deviceMeta = JKSVArchive.Meta(titleID: tidNum, saveType: 3).encode()

        // Depth 2: JKSV/<Game>/<User>/<Timestamp>/.nx_save_meta.bin
        let jksvGameRoot = root.appendingPathComponent("JKSV/Super Mario Galaxy")
        let userSnapshot = jksvGameRoot.appendingPathComponent("Davy/2026.04.10 @ 18.30.22")
        try FileManager.default.createDirectory(at: userSnapshot, withIntermediateDirectories: true)
        try deviceMeta.write(to: userSnapshot.appendingPathComponent(JKSVArchive.metaFileName))
        try write(userSnapshot.appendingPathComponent("device.bin"), "device-payload")

        let plan = try SaveImport.preview([jksvGameRoot], expectedTitleID: galaxy1TID, into: save)
        XCTAssertEqual(plan.kind, .jksvFolder(titleID: galaxy1TID))
        XCTAssertEqual(plan.entries.map(\.displayPath), ["save_device/device.bin"])
        XCTAssertFalse(plan.entries.contains { $0.relativePath.contains(JKSVArchive.metaFileName) })

        _ = try SaveImport.execute(plan, into: save, mode: .replace, gameRunning: false, volumeHolds: { _ in true })
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: save.path + "_device/device.bin")), "device-payload")
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: save.path + "_device/\(JKSVArchive.metaFileName)").path))
    }

    func testMultiSnapshotCheckpointAndMultiZipFoldersSelectChosenSnapshot() throws {
        let save = root.appendingPathComponent("multi/save")
        let checkpointRoot = root.appendingPathComponent("0x\(galaxy1TID) Super Mario Galaxy")
        let older = checkpointRoot.appendingPathComponent("20260410-183022 Guest")
        let newer = checkpointRoot.appendingPathComponent("20260412-091500 Davy")
        let oldDate = Date(timeIntervalSince1970: 1_775_800_000)
        let newDate = Date(timeIntervalSince1970: 1_775_900_000)

        try write(older.appendingPathComponent("MarioGalaxy/GameData.bin"), "older-guest", modDate: oldDate)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: older.path)
        try write(newer.appendingPathComponent("MarioGalaxy/GameData.bin"), "newer-davy", modDate: newDate)
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: newer.path)

        let plan = try SaveImport.preview([checkpointRoot], expectedTitleID: galaxy1TID, into: save)
        XCTAssertEqual(plan.snapshots.count, 2)
        XCTAssertEqual(plan.selectedSnapshotID, "20260412-091500 Davy")

        let switched = plan.selectingSnapshot("20260410-183022 Guest")
        XCTAssertEqual(switched.selectedSnapshotID, "20260410-183022 Guest")
        _ = try SaveImport.execute(switched, into: save, mode: .replace, gameRunning: false, volumeHolds: { _ in true })
        XCTAssertEqual(try String(contentsOf: save.appendingPathComponent("MarioGalaxy/GameData.bin")), "older-guest")

        // Multi-zip JKSV directory also exposes a snapshot picker.
        let zipFolder = root.appendingPathComponent("JKSV-Zips [\(galaxy1TID)]")
        try FileManager.default.createDirectory(at: zipFolder, withIntermediateDirectories: true)
        let tidNum = try XCTUnwrap(UInt64(galaxy1TID, radix: 16))
        let meta = JKSVArchive.Meta(titleID: tidNum, saveType: 1).encode()
        let zipA = zipFolder.appendingPathComponent("Guest - 2026-04-10.zip")
        let zipB = zipFolder.appendingPathComponent("Davy - 2026-04-12.zip")
        try buildPythonZip(at: zipA, entries: [(".nx_save_meta.bin", meta), ("slot.bin", Data("zip-guest".utf8))])
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: zipA.path)
        try buildPythonZip(at: zipB, entries: [(".nx_save_meta.bin", meta), ("slot.bin", Data("zip-davy".utf8))])
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: zipB.path)

        let zipPlan = try SaveImport.preview([zipFolder], expectedTitleID: galaxy1TID, into: save)
        XCTAssertEqual(zipPlan.snapshots.map(\.id), ["Davy - 2026-04-12.zip", "Guest - 2026-04-10.zip"])
        let chosenZip = zipPlan.selectingSnapshot("Guest - 2026-04-10.zip")
        _ = try SaveImport.execute(chosenZip, into: save, mode: .replace, gameRunning: false, volumeHolds: { _ in true })
        XCTAssertEqual(try String(contentsOf: save.appendingPathComponent("slot.bin")), "zip-guest")
    }

    func testCheckpointRootWithSingleFlatGameFolderDoesNotStripInternalSubfolderAndRejectsSymlinks() throws {
        let save = root.appendingPathComponent("flat/save")
        let checkpointRoot = root.appendingPathComponent("0x\(galaxy1TID) Super Mario Galaxy")
        let gameInternal = checkpointRoot.appendingPathComponent("MarioGalaxy")
        try write(gameInternal.appendingPathComponent("GameData.bin"), "keep-subdir")

        let plan = try SaveImport.preview([checkpointRoot], expectedTitleID: galaxy1TID, into: save)
        XCTAssertEqual(plan.entries.map(\.displayPath), ["save/MarioGalaxy/GameData.bin"])
        XCTAssertEqual(plan.kind, .checkpointFolder(titleID: galaxy1TID))

        // Symlink inside a snapshot directory must be rejected.
        let secret = root.appendingPathComponent("secret.txt")
        try write(secret, "secret")
        let symlinkRoot = root.appendingPathComponent("0x\(galaxy1TID) Bad")
        let badSnap = symlinkRoot.appendingPathComponent("20260410-183022 Davy")
        try write(badSnap.appendingPathComponent("ok.bin"), "ok")
        try FileManager.default.createSymbolicLink(at: badSnap.appendingPathComponent("escape"), withDestinationURL: secret)

        XCTAssertThrowsError(try SaveImport.preview([symlinkRoot], expectedTitleID: galaxy1TID, into: save)) { err in
            XCTAssertEqual(err as? SaveImportFailure, .symlinkNotAllowed("20260410-183022 Davy/escape"))
        }
    }
}
