import CryptoKit
import Darwin
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import SwitchSaveSync

final class DMSyncArchiveTests: XCTestCase {
    private var root: URL!
    private let titleID = "0100ABCDEF000000"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("switch-dmsync-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeGoldenFixture(at save: URL) throws -> Date {
        let fm = FileManager.default
        try fm.createDirectory(at: save.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: save.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try fm.createDirectory(atPath: save.path + "_device", withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: save.appendingPathComponent("a"))
        let b = save.appendingPathComponent("sub/b")
        try Data("xy".utf8).write(to: b)
        XCTAssertEqual(setxattr(b.path, "org.d2rmobile.guest-name", "B", 1, 0, XATTR_NOFOLLOW), 0)
        try Data("finder".utf8).write(to: save.appendingPathComponent(".DS_Store"))
        try Data("dev".utf8).write(to: URL(fileURLWithPath: save.path + "_device/d"))
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: when], ofItemAtPath: b.path)
        try fm.setAttributes([.modificationDate: when.addingTimeInterval(-50)], ofItemAtPath: save.appendingPathComponent("a").path)
        try fm.setAttributes([.modificationDate: when.addingTimeInterval(-60)], ofItemAtPath: save.path + "_device/d")
        return when
    }

    func testGoldenVectorMatchesSaveSyncCByteForByte() throws {
        let save = root.appendingPathComponent("save")
        let when = try makeGoldenFixture(at: save)

        let scanned = try XCTUnwrap(DMSyncArchive.scanLocal(save: save))
        XCTAssertEqual(scanned.snapshot.hash, "13ccb164be7f3e628ab478bd309e41d8")
        XCTAssertEqual(scanned.snapshot.saved, when)
        XCTAssertEqual(scanned.files, 3)
        XCTAssertFalse(scanned.hasSizeRecord)

        let bundle = root.appendingPathComponent("cloud/\(titleID)/save.dmsync")
        let packed = try XCTUnwrap(DMSyncArchive.writeAtomically(save: save, titleID: titleID, device: "Switch OLED", to: bundle))
        XCTAssertEqual(packed.snapshot.hash, "13ccb164be7f3e628ab478bd309e41d8")
        XCTAssertEqual(packed.snapshot.device, "Switch OLED")
        XCTAssertEqual(packed.snapshot.titleID, titleID)

        let unpackedRoot = root.appendingPathComponent("unpacked")
        let unpacked = try XCTUnwrap(DMSyncArchive.readArchive(at: bundle, into: unpackedRoot))
        XCTAssertEqual(unpacked.snapshot.hash, "13ccb164be7f3e628ab478bd309e41d8")
        XCTAssertEqual(DMSyncArchive.scanLocal(save: unpackedRoot.appendingPathComponent("save"))?.snapshot.hash,
                       "13ccb164be7f3e628ab478bd309e41d8")
    }

    func testEntryType3SizeRecordsPackScanUnpackAndMatchCanonicalHash() throws {
        let fm = FileManager.default
        let save = root.appendingPathComponent("save")
        let baseDate = try makeGoldenFixture(at: save)

        // Write save.size and save_device.size with extra whitespace and verify normalized "<size> <journal>\n" participates in hash and newest
        let sizeFile = URL(fileURLWithPath: save.path + ".size")
        let devSizeFile = URL(fileURLWithPath: save.path + "_device.size")
        try Data("  33554432   4194304 \r\n".utf8).write(to: sizeFile)
        try Data("16777216 0\n".utf8).write(to: devSizeFile)
        let newerSizeDate = baseDate.addingTimeInterval(3600)
        try fm.setAttributes([.modificationDate: newerSizeDate], ofItemAtPath: sizeFile.path)
        try fm.setAttributes([.modificationDate: baseDate.addingTimeInterval(1800)], ofItemAtPath: devSizeFile.path)

        let scanned = try XCTUnwrap(DMSyncArchive.scanLocal(save: save))
        XCTAssertTrue(scanned.hasSizeRecord)
        XCTAssertNotEqual(scanned.snapshot.hash, "13ccb164be7f3e628ab478bd309e41d8",
                          "Hash must change after adding .size records to match save_sync.c")
        XCTAssertEqual(scanned.snapshot.saved, newerSizeDate)

        let bundle = root.appendingPathComponent("with-size.dmsync")
        let packed = try XCTUnwrap(DMSyncArchive.packSave(save: save, titleID: titleID, device: "Mac16,1", to: bundle))
        XCTAssertEqual(packed.snapshot.hash, scanned.snapshot.hash)
        XCTAssertEqual(packed.snapshot.saved, newerSizeDate)
        XCTAssertTrue(packed.hasSizeRecord)

        // Verify unpacking into a clean directory restores normalized save.size / save_device.size with matching rescan hash
        let unpackedRoot = root.appendingPathComponent("unpacked-size")
        let unpacked = try XCTUnwrap(DMSyncArchive.readArchive(at: bundle, into: unpackedRoot))
        XCTAssertEqual(unpacked.snapshot.hash, packed.snapshot.hash)
        XCTAssertTrue(unpacked.hasSizeRecord)
        XCTAssertEqual(try Data(contentsOf: unpackedRoot.appendingPathComponent("save.size")), Data("33554432 4194304\n".utf8))
        XCTAssertEqual(try Data(contentsOf: unpackedRoot.appendingPathComponent("save_device.size")), Data("16777216 0\n".utf8))

        let rescanned = try XCTUnwrap(DMSyncArchive.scanLocal(save: unpackedRoot.appendingPathComponent("save")))
        XCTAssertEqual(rescanned.snapshot.hash, packed.snapshot.hash)
        XCTAssertEqual(rescanned.snapshot.saved, newerSizeDate)

        // Packing user slot only (includeDevice = false) must omit save_device.size
        let userOnlyBundle = root.appendingPathComponent("user-only.dmsync")
        let userOnlyPacked = try XCTUnwrap(DMSyncArchive.packSave(
            save: save, titleID: titleID, device: "Mac16,1", to: userOnlyBundle, includeDevice: false
        ))
        let userOnlyOut = root.appendingPathComponent("user-only-out")
        _ = try XCTUnwrap(DMSyncArchive.readArchive(at: userOnlyBundle, into: userOnlyOut))
        XCTAssertTrue(fm.fileExists(atPath: userOnlyOut.appendingPathComponent("save.size").path))
        XCTAssertFalse(fm.fileExists(atPath: userOnlyOut.appendingPathComponent("save_device.size").path))
        XCTAssertEqual(
            DMSyncArchive.scanLocal(save: userOnlyOut.appendingPathComponent("save"), includeDevice: false)?.snapshot.hash,
            userOnlyPacked.snapshot.hash
        )
    }

    func testSizeRecordParserAndMalformedType3ArchiveRejections() throws {
        XCTAssertEqual(DMSyncArchive.parseSizeRecord(Data("65536 4096\n".utf8))?.dataSize, 65536)
        XCTAssertEqual(DMSyncArchive.parseSizeRecord(Data("65536 0".utf8))?.journalSize, 0)
        XCTAssertNil(DMSyncArchive.parseSizeRecord(Data("0 4096\n".utf8)))
        XCTAssertNil(DMSyncArchive.parseSizeRecord(Data("-1 4096\n".utf8)))
        XCTAssertNil(DMSyncArchive.parseSizeRecord(Data("65536 -1\n".utf8)))
        XCTAssertNil(DMSyncArchive.parseSizeRecord(Data("65536 4096 extra\n".utf8)))
        XCTAssertNil(DMSyncArchive.parseSizeRecord(Data("65536\0 4096\n".utf8)))
        XCTAssertNil(DMSyncArchive.parseSizeRecord(Data(repeating: 0x31, count: 128)))

        // Build an invalid DMSYNC1 archive with type == 3 only and no regular files; must be rejected (matches save_sync.c line 325)
        let onlySizeURL = root.appendingPathComponent("only-size.dmsync")
        var body = Data()
        let pathBytes = Array("save.size".utf8)
        let payload = Array("65536 4096\n".utf8)
        var eh = [UInt8](repeating: 0, count: 24)
        eh[0] = 3
        eh[2] = UInt8(pathBytes.count)
        eh[8] = UInt8(payload.count)
        body.append(contentsOf: eh)
        body.append(contentsOf: pathBytes)
        body.append(contentsOf: payload)

        var hdr = Data(repeating: 0, count: 144)
        hdr.replaceSubrange(0..<8, with: Data("DMSYNC1\n".utf8))
        hdr[8] = 1 // version = 1
        hdr[12] = 1 // entries = 1
        var raw = Data()
        raw.append(hdr)
        raw.append(body)
        raw.append(Data("DMSYNCE\n".utf8))
        try raw.write(to: onlySizeURL)
        XCTAssertNil(DMSyncArchive.readArchive(at: onlySizeURL, into: root.appendingPathComponent("bad-out")))
    }

    func testThreeWaySyncDecisionMatrix() {
        let a = DMSyncSnapshot(hash: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        let b = DMSyncSnapshot(hash: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        let c = DMSyncSnapshot(hash: "cccccccccccccccccccccccccccccccc")

        XCTAssertEqual(ThreeWaySync.decide(local: .empty, baseHash: nil, remote: .empty), .same)
        XCTAssertEqual(ThreeWaySync.decide(local: a, baseHash: a.hash, remote: a), .same)
        XCTAssertEqual(ThreeWaySync.decide(local: .empty, baseHash: nil, remote: b), .onlyRemoteChanged)
        XCTAssertEqual(ThreeWaySync.decide(local: a, baseHash: a.hash, remote: b), .onlyRemoteChanged)
        XCTAssertEqual(ThreeWaySync.decide(local: b, baseHash: a.hash, remote: a), .onlyLocalChanged)
        XCTAssertEqual(ThreeWaySync.decide(local: a, baseHash: nil, remote: .empty), .noRemoteSave)
        XCTAssertEqual(ThreeWaySync.decide(local: a, baseHash: a.hash, remote: .empty), .missingRemoteSave)
        XCTAssertEqual(ThreeWaySync.decide(local: b, baseHash: a.hash, remote: c), .bothChanged)
        XCTAssertEqual(ThreeWaySync.decide(local: b, baseHash: nil, remote: c), .bothChanged)
        XCTAssertEqual(ThreeWaySync.decide(local: a, baseHash: a.hash, remote: nil), .unreadable)

        XCTAssertTrue(ThreeWayOutcome.bothChanged.requiresUserChoice)
        XCTAssertTrue(ThreeWayOutcome.missingRemoteSave.requiresUserChoice)
        XCTAssertTrue(ThreeWayOutcome.unreadable.requiresUserChoice)
        XCTAssertFalse(ThreeWayOutcome.onlyRemoteChanged.requiresUserChoice)
        XCTAssertFalse(ThreeWayOutcome.onlyLocalChanged.requiresUserChoice)
    }

    /// CR-13: Verifies Swift `readArchive` validation of `guest` names, per-level mappings, and collision/type conflicts,
    /// plus byte-level Swift -> C++ -> Swift round-trip with host `dmsync.cpp` using dual `.size` and `guest-name`.
    func testGuestConflictRejectionAndSwiftCppRoundTripFixture() throws {
        let fm = FileManager.default
        let titleID = "01008CF01BAAC000"

        // 1. Build a source directory with guest-name xattr and dual .size records
        let srcRoot = root.appendingPathComponent("swift-src", isDirectory: true)
        let saveDir = srcRoot.appendingPathComponent("save", isDirectory: true)
        let devDir = srcRoot.appendingPathComponent("save_device", isDirectory: true)
        let aliasDir = saveDir.appendingPathComponent("alias", isDirectory: true)
        try fm.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: devDir, withIntermediateDirectories: true)

        let guestVal = Array("RealDir".utf8)
        XCTAssertEqual(setxattr(aliasDir.path, "org.d2rmobile.guest-name", guestVal, guestVal.count, 0, XATTR_NOFOLLOW), 0)
        try Data("guest-child-payload".utf8).write(to: aliasDir.appendingPathComponent("data.bin"))
        try Data("dev-payload".utf8).write(to: devDir.appendingPathComponent("shared.dat"))
        try Data("33554432 4194304\n".utf8).write(to: URL(fileURLWithPath: saveDir.path + ".size"))
        try Data("8388608 1048576\n".utf8).write(to: URL(fileURLWithPath: saveDir.path + "_device.size"))

        let swiftBundle = root.appendingPathComponent("swift-packed.dmsync")
        let packed = try XCTUnwrap(DMSyncArchive.packSave(
            save: saveDir, titleID: titleID, device: "TestMac", to: swiftBundle, includeDevice: true
        ))
        XCTAssertEqual(packed.files, 2)
        XCTAssertTrue(packed.hasSizeRecord)
        XCTAssertTrue(packed.hasDeviceSave)
        let swiftHash = try XCTUnwrap(packed.snapshot.hash)

        // 2. Construct valid-hash archives with duplicate targets, type conflicts, and invalid guest names; Swift must reject all (CR-13)
        func writeSyntheticArchive(_ entries: [(kind: UInt8, path: String, guest: String, data: Data)], to url: URL) throws {
            var sha = CryptoKit.SHA256()
            var body = Data()
            var files = 0
            for e in entries {
                let p = Array(e.path.utf8)
                let g = Array(e.guest.utf8)
                let sz = e.kind == 1 ? UInt64(0) : UInt64(e.data.count)
                var eh = [UInt8](repeating: 0, count: 24)
                eh[0] = e.kind
                eh[2] = UInt8(p.count & 0xff); eh[3] = UInt8((p.count >> 8) & 0xff)
                eh[4] = UInt8(g.count & 0xff); eh[5] = UInt8((g.count >> 8) & 0xff)
                for b in 0..<8 { eh[8 + b] = UInt8((sz >> (b * 8)) & 0xff) }
                sha.update(data: eh.prefix(16))
                sha.update(data: p)
                if !g.isEmpty { sha.update(data: g) }
                if sz > 0 { sha.update(data: e.data) }
                body.append(contentsOf: eh)
                body.append(contentsOf: p)
                body.append(contentsOf: g)
                if sz > 0 { body.append(e.data) }
                if e.kind == 2 { files += 1 }
            }
            let digest = sha.finalize()
            let hash = files > 0 ? digest.prefix(16).map { String(format: "%02x", $0) }.joined() : ""
            var hdr = [UInt8](repeating: 0, count: 144)
            for (i, b) in Array("DMSYNC1\n".utf8).enumerated() { hdr[i] = b }
            hdr[8] = 1
            let cnt = UInt32(entries.count)
            for b in 0..<4 { hdr[12 + b] = UInt8((cnt >> (b * 8)) & 0xff) }
            for (i, b) in Array(hash.utf8).enumerated() { hdr[16 + i] = b }
            for (i, b) in Array(titleID.utf8).enumerated() { hdr[56 + i] = b }
            var full = Data(hdr)
            full.append(body)
            full.append(Data("DMSYNCE\n".utf8))
            try full.write(to: url)
        }

        let dupURL = root.appendingPathComponent("dup-guest.dmsync")
        try writeSyntheticArchive([
            (2, "save/a", "Same.sav", Data("1".utf8)),
            (2, "save/b", "Same.sav", Data("2".utf8)),
        ], to: dupURL)
        XCTAssertNil(DMSyncArchive.readArchive(at: dupURL, into: nil))

        let badGuestURL = root.appendingPathComponent("bad-guest.dmsync")
        try writeSyntheticArchive([
            (2, "save/a", "../escape", Data("1".utf8)),
        ], to: badGuestURL)
        XCTAssertNil(DMSyncArchive.readArchive(at: badGuestURL, into: nil))

        let typeClashURL = root.appendingPathComponent("type-clash.dmsync")
        try writeSyntheticArchive([
            (1, "save/dir_a", "Node", Data()),
            (2, "save/file_b", "Node", Data("x".utf8)),
        ], to: typeClashURL)
        XCTAssertNil(DMSyncArchive.readArchive(at: typeClashURL, into: nil))

        // 3. Real Swift -> C++ -> Swift interop fixture (runs when clang++ and switch-sync sources are available)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SwitchSaveSyncTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SwitchSaveSync
            .deletingLastPathComponent() // repo root
        let cppSourceDir = repoRoot.appendingPathComponent("switch-sync/sysmodule/source", isDirectory: true)
        let cppTestFile = repoRoot.appendingPathComponent("switch-sync/sysmodule/tests/host_dmsync_test.cpp")
        guard fm.fileExists(atPath: cppTestFile.path) else { return }

        let binURL = root.appendingPathComponent("host_dmsync_fixture_bin")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/clang++")
        compile.arguments = [
            "-std=c++17", "-I\(cppSourceDir.path)",
            cppSourceDir.appendingPathComponent("crypto.cpp").path,
            cppSourceDir.appendingPathComponent("dmsync.cpp").path,
            cppSourceDir.appendingPathComponent("protocol.cpp").path,
            cppTestFile.path,
            "-o", binURL.path,
        ]
        try compile.run()
        compile.waitUntilExit()
        XCTAssertEqual(compile.terminationStatus, 0, "clang++ fixture build should succeed")

        // Swift -> C++ unpack check (verifies guest directory lands at RealDir/data.bin and dual .size parsing)
        let cppUserOut = root.appendingPathComponent("cpp-unpacked-user", isDirectory: true)
        let cppDevOut = root.appendingPathComponent("cpp-unpacked-dev", isDirectory: true)
        try fm.createDirectory(at: cppUserOut, withIntermediateDirectories: true)
        try fm.createDirectory(at: cppDevOut, withIntermediateDirectories: true)

        let unpackProc = Process()
        unpackProc.executableURL = binURL
        unpackProc.arguments = ["--verify-unpack", swiftBundle.path, titleID, cppUserOut.path, cppDevOut.path]
        let unpackPipe = Pipe()
        unpackProc.standardOutput = unpackPipe
        try unpackProc.run()
        unpackProc.waitUntilExit()
        XCTAssertEqual(unpackProc.terminationStatus, 0)
        let unpackOut = String(decoding: unpackPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(unpackOut.contains("HASH=\(swiftHash)"))
        XCTAssertTrue(unpackOut.contains("USER_SIZE=33554432 4194304"))
        XCTAssertTrue(unpackOut.contains("DEV_SIZE=8388608 1048576"))
        XCTAssertEqual(try Data(contentsOf: cppUserOut.appendingPathComponent("RealDir/data.bin")), Data("guest-child-payload".utf8))
        XCTAssertEqual(try Data(contentsOf: cppDevOut.appendingPathComponent("shared.dat")), Data("dev-payload".utf8))
        XCTAssertFalse(fm.fileExists(atPath: cppUserOut.appendingPathComponent("alias").path))

        // C++ -> Swift repack check (including dual .size)
        let cppBundle = root.appendingPathComponent("cpp-repacked.dmsync")
        let packProc = Process()
        packProc.executableURL = binURL
        packProc.arguments = [
            "--pack", cppUserOut.path, cppDevOut.path,
            "33554432 4194304", "8388608 1048576",
            titleID, cppBundle.path,
        ]
        let packPipe = Pipe()
        packProc.standardOutput = packPipe
        try packProc.run()
        packProc.waitUntilExit()
        XCTAssertEqual(packProc.terminationStatus, 0)
        let packOut = String(decoding: packPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        let swiftVerifyDir = root.appendingPathComponent("swift-roundtrip", isDirectory: true)
        let swiftVerified = try XCTUnwrap(DMSyncArchive.readArchive(at: cppBundle, into: swiftVerifyDir))
        XCTAssertEqual(swiftVerified.files, 2)
        XCTAssertTrue(swiftVerified.hasSizeRecord)
        XCTAssertTrue(swiftVerified.hasDeviceSave)
        XCTAssertTrue(packOut.contains("HASH=\(swiftVerified.snapshot.hash ?? "")"))
        // CR-06 end-to-end assertion: canonicalNativeHash of a Swift guest-name archive
        // must byte-match the hash produced by C++ unpacking RealDir/data.bin and repacking natively.
        let swiftGuestRead = try XCTUnwrap(DMSyncArchive.readArchive(at: swiftBundle, into: nil))
        XCTAssertTrue(swiftGuestRead.hasGuestNames)
        XCTAssertNotEqual(swiftGuestRead.snapshot.hash, swiftGuestRead.canonicalNativeHash)
        XCTAssertEqual(swiftGuestRead.canonicalNativeHash, swiftVerified.snapshot.hash)
        XCTAssertEqual(try Data(contentsOf: swiftVerifyDir.appendingPathComponent("save/RealDir/data.bin")), Data("guest-child-payload".utf8))
        XCTAssertEqual(try Data(contentsOf: swiftVerifyDir.appendingPathComponent("save.size")), Data("33554432 4194304\n".utf8))
        XCTAssertEqual(try Data(contentsOf: swiftVerifyDir.appendingPathComponent("save_device.size")), Data("8388608 1048576\n".utf8))

        // CR-06a: Swift must also reject .DS_Store / ._foo segments and guest-name aliases (single file, mixed files, directory alias)
        XCTAssertFalse(DMSyncArchive.isValidGuestName(".DS_Store"))
        XCTAssertFalse(DMSyncArchive.isValidGuestName("._hidden"))
        XCTAssertFalse(DMSyncArchive.isSafeArchivePath("save/.DS_Store"))
        XCTAssertFalse(DMSyncArchive.isSafeArchivePath("save/dir/._meta"))

        func buildRawGuestArchive(entries: [(kind: UInt8, rel: String, guest: String, data: Data)]) throws -> URL {
            var sha = SHA256()
            var body = Data()
            for e in entries {
                let relBytes = Array(e.rel.utf8)
                let guestBytes = Array(e.guest.utf8)
                var eh = [UInt8](repeating: 0, count: 24)
                eh[0] = e.kind
                eh[2] = UInt8(relBytes.count & 0xff); eh[3] = UInt8((relBytes.count >> 8) & 0xff)
                eh[4] = UInt8(guestBytes.count & 0xff); eh[5] = UInt8((guestBytes.count >> 8) & 0xff)
                let sz = UInt64(e.kind == 2 ? e.data.count : 0)
                for i in 0..<8 { eh[8 + i] = UInt8((sz >> (i * 8)) & 0xff) }
                sha.update(data: eh.prefix(16))
                sha.update(data: relBytes)
                if !guestBytes.isEmpty { sha.update(data: guestBytes) }
                if e.kind == 2 && !e.data.isEmpty { sha.update(data: e.data) }
                body.append(contentsOf: eh)
                body.append(contentsOf: relBytes)
                body.append(contentsOf: guestBytes)
                if e.kind == 2 { body.append(e.data) }
            }
            let hashHex = sha.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
            var hdr = [UInt8](repeating: 0, count: 144)
            hdr.replaceSubrange(0..<8, with: "DMSYNC1\n".utf8)
            hdr[8] = 1
            let cnt = UInt32(entries.count)
            for i in 0..<4 { hdr[12 + i] = UInt8((cnt >> (i * 8)) & 0xff) }
            hdr.replaceSubrange(16..<48, with: hashHex.utf8)
            hdr.replaceSubrange(56..<(56 + titleID.utf8.count), with: titleID.utf8)
            var full = Data(hdr)
            full.append(body)
            full.append(contentsOf: "DMSYNCE\n".utf8)
            let url = root.appendingPathComponent("ds-alias-\(UUID().uuidString).dmsync")
            try full.write(to: url)
            return url
        }

        let singleDS = try buildRawGuestArchive(entries: [(2, "save/a.sav", ".DS_Store", Data("x".utf8))])
        let mixedDS = try buildRawGuestArchive(entries: [
            (2, "save/good.sav", "", Data("ok".utf8)),
            (2, "save/bad.sav", ".DS_Store", Data("bad".utf8)),
        ])
        let dirDS = try buildRawGuestArchive(entries: [
            (1, "save/alias", ".DS_Store", Data()),
            (2, "save/alias/x.sav", "", Data("inside".utf8)),
        ])
        XCTAssertNil(DMSyncArchive.readArchive(at: singleDS, into: nil))
        XCTAssertNil(DMSyncArchive.readArchive(at: mixedDS, into: nil))
        XCTAssertNil(DMSyncArchive.readArchive(at: dirDS, into: nil))
    }
}
