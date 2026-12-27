import Foundation
import XCTest
@testable import NXCore

final class CheatAnalyzerTests: XCTestCase {
    func testMainFixupsMetadataParsesMainRxEndAndFallsBackToAlignedTextEnd() {
        let withRxEnd = """
        # PATCH_OFF\t0x1ea0000
        # TEXT_END\t0x12345
        # MAIN_RX_END\t0x14000
        # BUILD_ID\tcd57b23fa4bbad65803d9788c01821ee
        """
        let parsed = CheatMainFixupsMetadata.parse(withRxEnd)
        XCTAssertEqual(parsed.buildID, "CD57B23FA4BBAD65")
        XCTAssertEqual(parsed.mainRxEnd, 0x14000)

        let legacyOnlyTextEnd = """
        # TEXT_END\t0x10004
        # BUILD_ID\t1122334455667788aabbccddeeff0011
        """
        let legacy = CheatMainFixupsMetadata.parse(legacyOnlyTextEnd)
        XCTAssertEqual(legacy.buildID, "1122334455667788")
        XCTAssertEqual(legacy.mainRxEnd, 0x14000, "TEXT_END is rounded up to 16 KB page boundary")
    }

    func testTrampolinesMetadataParsesEntriesSitesAndIgnoresCaveOrMirrorRows() {
        let tsv = """
        # BUILD_ID\tCD57B23FA4BBAD65
        # MAIN_RX_END\t0x100000
        # SLOTS_USED\t2
        row_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail
        entry\tMoon Jump\tMoon Jump\tbaked_conditional\t0\t0x1\t0x400\t0xd503201f\t0x202\t
        entry\tUnbaked Speed\tUnbaked Speed\tunbaked_code\t-1\t0x0\t0x800\t0x1e202800\t0x0\tprotected
        site\tMoon Jump\tMoon Jump\tbaked_conditional\t0\t0x1\t0x400\t0xd503201f\t0x202\t
        cave\tMasterCave\tMasterCave\tbaked_static\t-1\t0x0\t0x3000\t0xd503201f\t0x0\t
        mirror\tMasterCave\tMasterCave\tbaked_static\t-1\t0x0\t0x3100\t0x1000\t0x0\tsize=16
        """
        let meta = CheatTrampolineMetadata.parse(tsv)
        XCTAssertEqual(meta.buildID, "CD57B23FA4BBAD65")
        XCTAssertEqual(meta.mainRxEnd, 0x100000)
        XCTAssertEqual(meta.slotsUsed, 2)
        XCTAssertTrue(meta.isBaked(key: "Moon Jump"))
        XCTAssertFalse(meta.isBaked(key: "Unbaked Speed"))
        XCTAssertEqual(meta.record(forKey: "Moon Jump")?.keyMask, 0x202)
    }

    func testKeyMaskFormatsSwitchButtons() {
        XCTAssertEqual(CheatKeyMask.buttonNames(for: 0), [])
        XCTAssertNil(CheatKeyMask.formattedCombo(for: 0))
        // B (bit 1 = 0x2) + ZR (bit 9 = 0x200) -> 0x202
        XCTAssertEqual(CheatKeyMask.buttonNames(for: 0x202), ["B", "ZR"])
        XCTAssertEqual(CheatKeyMask.formattedCombo(for: 0x202), "B + ZR")
        // L (bit 6 = 0x40) + D-Up (bit 13 = 0x2000)
        XCTAssertEqual(CheatKeyMask.formattedCombo(for: 0x2040), "L + D-Up")
    }

    func testStaticAnalyzerClassifiesAllFourTiersAndPropagatesMasterDirtyRegisters() {
        let trampolines = CheatTrampolineMetadata.parse("""
        # BUILD_ID\tCD57B23FA4BBAD65
        # MAIN_RX_END\t0x100000
        row_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail
        entry\tBaked Jump\tBaked Jump\tbaked_conditional\t0\t0x1\t0x400\t0xd503201f\t0x202\t
        """)

        let inputs: [CheatStaticAnalyzer.InputEntry] = [
            // 0: Data write in main .data (off = 0x180020 >= rxEnd 0x100000) -> dataReady
            .init(key: "Data HP", isMaster: false, isLabel: false, isBroken: false, words: [0x0400_0000, 0x0018_0020, 0x0000_03E7]),
            // 1: Baked conditional code write with Opcode 8 (ZR + B) -> codeBaked
            .init(key: "Baked Jump", isMaster: false, isLabel: false, isBroken: false, words: [0x8000_0202, 0x0400_0000, 0x0000_0400, 0xD503_201F, 0x2000_0000]),
            // 2: Unbaked code write (off = 0x800 < rxEnd 0x100000) with Opcode 8 (L) -> codeNeedsBake
            .init(key: "Unbaked Speed", isMaster: false, isLabel: false, isBroken: false, words: [0x8000_0040, 0x0400_0000, 0x0000_0800, 0x1E20_2800, 0x2000_0000]),
            // 3: Fixed non-zero heap offset (mem=1, reg=0 clean, rel=0x4200) -> fixedHeapWarning
            .init(key: "Fixed Heap Gold", isMaster: false, isLabel: false, isBroken: false, words: [0x0410_0000, 0x0000_4200, 0x000F_423F]),
            // 4: Pointer-resolved heap write (Opcode 5 loads reg0, then Opcode 0 writes heap+reg0+0x10) -> dataReady
            .init(key: "Pointer Heap HP", isMaster: false, isLabel: false, isBroken: false, words: [0x580F_0000, 0x0020_0000, 0x041F_0000, 0x0000_0010, 0x0000_03E7]),
        ]

        let analyzed = CheatStaticAnalyzer.analyze(
            entries: inputs,
            rxEnd: 0x100000,
            trampolines: trampolines,
            buildID: "CD57B23FA4BBAD65"
        )
        XCTAssertEqual(analyzed.map(\.capability), [.dataReady, .codeBaked, .codeNeedsBake, .fixedHeapWarning, .dataReady])
        XCTAssertEqual(analyzed[1].keyMask, 0x202)
        XCTAssertEqual(analyzed[2].keyMask, 0x40)
    }

    func testStaticAnalyzerMarksDecodeFailuresAndClearsKeyMask() {
        let inputs: [CheatStaticAnalyzer.InputEntry] = [
            // Broken Master with opcode 5 followed by unknown opcode FF0 must not taint subsequent entries.
            .init(key: "Broken Master", isMaster: true, isLabel: false, isBroken: false, words: [0x580F_0000, 0x0020_0000, 0xFF00_0000]),
            // Truncated Type 0 write (needs 3 words, only 2 given)
            .init(key: "Truncated T0", isMaster: false, isLabel: false, isBroken: false, words: [0x0400_0000, 0x0000_1000]),
            // Unknown opcode FF0 preceded by key mask 0x40
            .init(key: "Unknown FF0", isMaster: false, isLabel: false, isBroken: false, words: [0x8000_0040, 0xFF00_0000, 0x0000_0001]),
            // Invalid width 0 (all-zero placeholder in a regular entry)
            .init(key: "All Zero Regular", isMaster: false, isLabel: false, isBroken: false, words: [0x0000_0000, 0x0000_0000, 0x0000_0000]),
            // Valid fixed-heap write remains fixedHeapWarning because Broken Master failed decode
            .init(key: "Fixed Heap", isMaster: false, isLabel: false, isBroken: false, words: [0x041F_0000, 0x0000_4200, 0x000F_423F]),
        ]
        let analyzed = CheatStaticAnalyzer.analyze(
            entries: inputs,
            rxEnd: 0x100000,
            trampolines: nil,
            buildID: "CD57B23FA4BBAD65"
        )
        XCTAssertEqual(analyzed.map(\.isBroken), [true, true, true, true, false])
        XCTAssertEqual(analyzed.map(\.keyMask), [0, 0, 0, 0, 0])
        XCTAssertEqual(analyzed.map(\.hasCodeWrite), [false, false, false, false, false])
        XCTAssertEqual(analyzed.map(\.hasFixedHeapOffset), [false, false, false, false, true])
        XCTAssertEqual(analyzed[4].capability, .fixedHeapWarning)
    }

    func testZingSectionMarkerDetectsStartAndEndSingleWords() {
        XCTAssertEqual(CheatStaticAnalyzer.zingSectionMarker(words: [0x2000_0000], isMaster: false, isBroken: false), true)
        XCTAssertEqual(CheatStaticAnalyzer.zingSectionMarker(words: [0x2000_0001], isMaster: false, isBroken: false), false)
        XCTAssertNil(CheatStaticAnalyzer.zingSectionMarker(words: [0x2000_0000], isMaster: true, isBroken: false))
        XCTAssertNil(CheatStaticAnalyzer.zingSectionMarker(words: [0x2000_0000, 0x0400_0000], isMaster: false, isBroken: false))
    }

    func testRepoLayoutSupportsCheatDirAndExistingCheatsDir() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-cheat-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let script = tmp.appendingPathComponent("scripts/build_ipa_from_nsp.py")
        try Data("ap.add_argument('--from-seed')\n".utf8).write(to: script)
        XCTAssertFalse(RepoLayout.supportsCheatDir(tmp.path))

        try Data("ap.add_argument('--cheat-dir')\n".utf8).write(to: script)
        XCTAssertTrue(RepoLayout.supportsCheatDir(tmp.path))

        let cheatsDir = tmp.appendingPathComponent("custom-cheats")
        try FileManager.default.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
        XCTAssertNil(RepoLayout.existingCheatsDir(titleID: "010015100B514000", explicit: cheatsDir.path, home: tmp.path))

        try Data("[A]\n04000000 00100000 00000001\n".utf8).write(to: cheatsDir.appendingPathComponent("CD57B23FA4BBAD65.txt"))
        XCTAssertEqual(RepoLayout.existingCheatsDir(titleID: "010015100B514000", explicit: cheatsDir.path, home: tmp.path), cheatsDir.path)
    }

    func testFixedAddressRulesCoverRegions0And1AndStatic5WithoutPointerFalsePositives() {
        let inputs: [CheatStaticAnalyzer.InputEntry] = [
            // 0: Opcode 0 M=0 (main) -> false
            .init(key: "Main Write", isMaster: false, isLabel: false, isBroken: false, words: [0x0400_0000, 0x0018_0020, 0x0000_0001]),
            // 1: Opcode 0 M=1 (heap, clean reg) -> true
            .init(key: "Fixed Heap", isMaster: false, isLabel: false, isBroken: false, words: [0x0410_0000, 0x0000_0000, 0x0000_0001]),
            // 2: Opcode 0 M=2 (alias, clean reg) -> true
            .init(key: "Fixed Alias", isMaster: false, isLabel: false, isBroken: false, words: [0x0420_0000, 0x0000_0100, 0x0000_0001]),
            // 3: Opcode 1 M=1 X=0 (fixed heap comparison) -> true
            .init(key: "Cmp Heap", isMaster: false, isLabel: false, isBroken: false, words: [0x1411_0000, 0x0000_2000, 0x0000_0005, 0x2000_0000]),
            // 4: Opcode 5 I=0 M=1 (static load from heap) -> true
            .init(key: "Load Heap", isMaster: false, isLabel: false, isBroken: false, words: [0x5810_0000, 0x0000_4000]),
            // 5: Pointer chain: Opcode 5 static load from main (M=0, I=0, R=1) -> Opcode 5 deref (I=1, R=1) -> Opcode 0 M=1 R=1 -> false
            .init(key: "Pointer Chain", isMaster: false, isLabel: false, isBroken: false, words: [0x5801_0000, 0x0020_0000, 0x5801_1000, 0x0000_0010, 0x0411_0000, 0x0000_0020, 0x0000_0063]),
            // 6: Opcode 1 M=0 -> false
            .init(key: "Cmp Main", isMaster: false, isLabel: false, isBroken: false, words: [0x1401_0000, 0x0020_0000, 0x0000_0001, 0x2000_0000]),
        ]
        let analyzed = CheatStaticAnalyzer.analyze(
            entries: inputs,
            rxEnd: 0x100000,
            trampolines: nil,
            buildID: "CD57B23FA4BBAD65"
        )
        XCTAssertEqual(analyzed.map(\.hasFixedAddress), [false, true, true, true, true, false, false])
        XCTAssertEqual(analyzed.map(\.capability), [.dataReady, .fixedHeapWarning, .fixedHeapWarning, .fixedHeapWarning, .fixedHeapWarning, .dataReady, .dataReady])
    }

    func testTrampolinesMetadataParsesUnsafeCodeAndDetail() {
        let tsv = """
        # BUILD_ID\tCD57B23FA4BBAD65
        # MAIN_RX_END\t0x100000
        row_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail
        entry\tRisky Hook\tRisky Hook\tunsafe_code\t-1\t0x0\t0x400\t0x14000001\t0x0\tpc-relative branch target outside safe range
        """
        let meta = CheatTrampolineMetadata.parse(tsv)
        let inputs: [CheatStaticAnalyzer.InputEntry] = [
            .init(key: "Risky Hook", isMaster: false, isLabel: false, isBroken: false, words: [0x0400_0000, 0x0000_0400, 0x1400_0001]),
        ]
        let analyzed = CheatStaticAnalyzer.analyze(entries: inputs, rxEnd: 0x100000, trampolines: meta, buildID: "CD57B23FA4BBAD65")
        XCTAssertEqual(analyzed[0].capability, .unsafeCode)
        XCTAssertEqual(analyzed[0].safetyDetail, "pc-relative branch target outside safe range")
    }

    func testRepoLayoutSupportsFetchCheatsAndBuildsDirWithoutExistingFiles() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-fetch-cheats-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let script = tmp.appendingPathComponent("scripts/build_ipa_from_nsp.py")
        try Data("ap.add_argument('--cheat-dir')\n".utf8).write(to: script)
        XCTAssertFalse(RepoLayout.supportsFetchCheats(tmp.path))

        try Data("ap.add_argument('--cheat-dir')\nap.add_argument('--fetch-cheats')\n".utf8).write(to: script)
        XCTAssertTrue(RepoLayout.supportsFetchCheats(tmp.path))

        let tid = "010015100B514000"
        XCTAssertNil(RepoLayout.cheatsDirForBuild(titleID: tid, autoFetchCheats: false, home: tmp.path))
        XCTAssertEqual(
            RepoLayout.cheatsDirForBuild(titleID: tid, autoFetchCheats: true, home: tmp.path),
            tmp.appendingPathComponent("Library/Application Support/nxnative/\(tid)/cheats").path
        )
    }

    func testUnbakedCodeAndLongUTF8KeysDoNotShowAsNeedsBake() {
        let longCJK = String(repeating: "无", count: 50) // 150 UTF-8 bytes
        let truncatedCJK = CheatTrampolineMetadata.truncateUTF8Name(longCJK)
        XCTAssertEqual(truncatedCJK, String(repeating: "无", count: 42))

        let tsv = """
        # BUILD_ID CD57B23FA4BBAD65
        # MAIN_RX_END 0x100000
        # SLOTS_USED 1
        row_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail
        entry\t\(longCJK)\t\(longCJK)\tbaked_static\t0\t0x1\t0x400\t0xd503201f\t0x0\t
        entry\tConflictHook\tConflictHook\tunbaked_code\t-1\t0x0\t0x500\t0xd503201f\t0x0\tconflict with rewriter site at 0x500
        """
        let meta = CheatTrampolineMetadata.parse(tsv)
        let inputs: [CheatStaticAnalyzer.InputEntry] = [
            .init(key: truncatedCJK, isMaster: false, isLabel: false, isBroken: false, words: [0x0400_0000, 0x0000_0400, 0xD503_201F]),
            .init(key: "ConflictHook", isMaster: false, isLabel: false, isBroken: false, words: [0x0400_0000, 0x0000_0500, 0xD503_201F]),
        ]
        let analyzed = CheatStaticAnalyzer.analyze(entries: inputs, rxEnd: 0x100000, trampolines: meta, buildID: "CD57B23FA4BBAD65")
        XCTAssertEqual(analyzed[0].capability, .codeBaked)
        XCTAssertEqual(analyzed[1].capability, .unbakedCode)
        XCTAssertEqual(analyzed[1].safetyDetail, "conflict with rewriter site at 0x500")
    }

    func testIPAArchiveReaderReadsCheatTrampolinesFromStandaloneIPA() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nx-ipa-reader-\(UUID().uuidString)")
        let payloadDM = tmp.appendingPathComponent("Payload/TestGame.app/dm")
        try FileManager.default.createDirectory(at: payloadDM, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let tsv = "# BUILD_ID CD57B23FA4BBAD65\n# MAIN_RX_END 0x100000\nrow_type\tname\tcheat_key\tkind\tslot_id\tvariant_mask\ttarget_off\tpatched_word\tkey_mask\tdetail\nentry\tGod\tGod\tbaked_static\t0\t0x1\t0x400\t0xd503201f\t0x0\t\n"
        try Data(tsv.utf8).write(to: payloadDM.appendingPathComponent("cheat_trampolines.tsv"))

        let ipa = tmp.appendingPathComponent("TestGame.ipa")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = tmp
        zip.arguments = ["-qr", ipa.path, "Payload"]
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)

        let read = CheatIPAArchiveReader.readText(inIPA: ipa.path, suffix: "/dm/cheat_trampolines.tsv")
        XCTAssertNotNil(read)
        let parsed = CheatTrampolineMetadata.parse(read ?? "")
        XCTAssertTrue(parsed.isBaked(key: "God"))
    }
}
