import XCTest
@testable import NX2Apple
@testable import NXCore

/// The names of a game whose app has no `DMTitleNames`, from its control data: a build folder's leftover `control.nacp`, else the
/// base package read by `PackageControl`. The packages are synthetic (`ControlPackageFixture`), with made-up keys.
@MainActor final class TitleNameLookupTests: IsolatedDefaultsTestCase {
    private var temporary: URL!
    private let titleID = "01008D7016438000"

    override func setUpWithError() throws {
        TitleNameAttempts.shared.reset()
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("nxnative-title-lookup-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temporary) }

    private func nacp(_ titles: [Int: String]) -> Data {
        var t = [UInt8](repeating: 0, count: 0x4000)
        for (i, name) in titles { let b = Array(name.utf8); t.replaceSubrange((i * 0x300)..<(i * 0x300 + b.count), with: b) }
        return Data(t)
    }

    private func write(_ data: Data, _ path: String) throws -> URL {
        let url = temporary.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func game(base: String, keys: String? = nil) -> LibraryGame {
        var g = LibraryGame(titleID: titleID, name: "13기병방위권")
        g.inputs = ["base": [base], "keys": keys.map { [$0] } ?? []]
        return g
    }

    /// An earlier build's extraction is still there: its newest version's control data, no extractor needed.
    func testLeftoverControlDataOfTheNewestVersion() throws {
        let base = try write(Data(), "games/13 Sentinels.xci")
        _ = try write(nacp([12: "13기병방위권"]), "games/\(titleID)_build/extract/v0/control.nacp")
        _ = try write(nacp([12: "13기병방위권", 14: "十三机兵防卫圈"]), "games/\(titleID)_build/extract/v65536/control.nacp")
        XCTAssertEqual(TitleNameLookup.names(for: game(base: base.path)), ["ko": "13기병방위권", "zh-Hans": "十三机兵防卫圈"])
    }

    /// The base package with the keys: its Control NCA is read, no engine tool or .NET SDK is needed.
    func testControlDataFromThePackage() throws {
        typealias F = ControlPackageFixture
        let id = UInt64(titleID, radix: 16)!
        let names = [12: "13기병방위권", 13: "十三機兵防衛圈", 14: "十三机兵防卫圈"]
        let keys = try write(Data(F.keysFile().utf8), "keys/prod.keys")
        let xci = try write(Data(F.xci([("c.nca", F.controlNCA(programID: id, nacp: F.nacp(names), rightsID: nil))])), "games/13 Sentinels.xci")
        XCTAssertEqual(TitleNameLookup.names(for: game(base: xci.path, keys: keys.path)), ["ko": "13기병방위권", "zh-Hant": "十三機兵防衛圈", "zh-Hans": "十三机兵防卫圈"])
    }

    /// Nothing to read: no keys, a game folder instead of a package, a package the keys do not open.
    func testNoNamesWithoutWhatTheLookupNeeds() throws {
        let keys = try write(Data("keys".utf8), "keys/prod.keys"), base = try write(Data("nsp".utf8), "games/Game.nsp")
        XCTAssertNil(TitleNameLookup.packageInputs(of: game(base: base.path)))
        try FileManager.default.createDirectory(at: temporary.appendingPathComponent("games/Switch 2 game"), withIntermediateDirectories: true)
        XCTAssertNil(TitleNameLookup.packageInputs(of: game(base: temporary.appendingPathComponent("games/Switch 2 game").path, keys: keys.path)))
        XCTAssertNotNil(TitleNameLookup.packageInputs(of: game(base: base.path, keys: keys.path)))
        XCTAssertNil(TitleNameLookup.names(for: game(base: base.path, keys: keys.path)))
    }

    /// What the lookup found stays when the library reads the game's older app again, and an app packed with names replaces it.
    func testLookedUpNamesStayUntilAnAppHasItsOwn() throws {
        let library = GameLibrary(file: temporary.appendingPathComponent("library.json"))
        func app(_ names: [String: String]?) throws -> URL {
            let app = temporary.appendingPathComponent("apps/\(UUID().uuidString)/\(titleID).app")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            for exe in ["nxnative", "dmhost"] {
                try FileManager.default.createSymbolicLink(at: app.appendingPathComponent("Contents/MacOS/" + exe), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
            }
            var info: [String: Any] = ["DMTitleID": titleID, "CFBundleDisplayName": "13기병방위권", "CFBundleExecutable": "nxnative"]
            if let names { info["DMTitleNames"] = names }
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
            return app
        }
        let id = try library.addApp(app(nil))
        library.setTitleNames(["ko": "13기병방위권", "zh-Hans": "十三机兵防卫圈"], for: id)
        _ = try library.addApp(app(nil))
        XCTAssertEqual(library.games.first?.displayName(.zh), "十三机兵防卫圈")
        library.setTitleNames(["zh-Hans": "Other"], for: id)   // a name it has is not looked up again
        XCTAssertEqual(library.games.first?.displayName(.zh), "十三机兵防卫圈")
        _ = try library.addApp(app(["ko": "13기병방위권", "zh-Hans": "十三机兵防卫圈 (packed)"]))
        XCTAssertEqual(library.games.first?.displayName(.zh), "十三机兵防卫圈 (packed)")
    }

    private func flushTitleNameLookups() {
        let queueDrained = expectation(description: "title lookup queue drained")
        TitleNameAttempts.queue.async {
            DispatchQueue.main.async {
                queueDrained.fulfill()
            }
        }
        wait(for: [queueDrained], timeout: 5)
    }

    /// Global saved keys are used when the game folder has no local keys or when local keys cannot decrypt the package.
    func testGlobalSavedKeysFallbackResolvesTitleNamesThroughLibrary() throws {
        typealias F = ControlPackageFixture
        let id = UInt64(titleID, radix: 16)!
        let names = [12: "13기병방위권", 14: "十三机兵防卫圈"]
        let savedKeys = try write(Data(F.keysFile().utf8), "global/prod.keys")
        let staleLocalKeys = try write(Data("header_key = 00\n".utf8), "games/stale.keys")
        let xci = try write(Data(F.xci([("c.nca", F.controlNCA(programID: id, nacp: F.nacp(names), rightsID: nil))])), "games/13 Sentinels.xci")

        XCTAssertEqual(
            TitleNameLookup.names(for: game(base: xci.path, keys: staleLocalKeys.path), fallbackKeys: savedKeys.path),
            ["ko": "13기병방위권", "zh-Hans": "十三机兵防卫圈"]
        )

        let library = GameLibrary(file: temporary.appendingPathComponent("library-fallback.json"))
        library.keysFile = { savedKeys.path }
        library.upsert(game(base: xci.path))
        library.fillMissingTitleNames()
        flushTitleNameLookups()

        XCTAssertEqual(library.games.first?.displayName(.zh), "十三机兵防卫圈")
    }

    /// An initial lookup before keys are configured or while a package copy is incomplete does not permanently blacklist the game.
    func testFailedTitleNameLookupRetriesWhenSavedKeysOrPackageChangesAndSkipsUnchangedInputs() throws {
        typealias F = ControlPackageFixture
        let id = UInt64(titleID, radix: 16)!
        let nacpNames = [12: "13기병방위권", 14: "十三机兵防卫圈"]
        let savedKeys = try write(Data(F.keysFile().utf8), "global/prod.keys")
        let validXCIData = Data(F.xci([("c.nca", F.controlNCA(programID: id, nacp: F.nacp(nacpNames), rightsID: nil))]))

        // Case 1: first lookup runs with no keys configured, then succeeds after savedKeys is set.
        let xci1 = try write(validXCIData, "case1/13 Sentinels.xci")
        let library1 = GameLibrary(file: temporary.appendingPathComponent("library-retry-keys.json"))
        var currentKeys = ""
        library1.keysFile = { currentKeys }
        library1.upsert(game(base: xci1.path))

        library1.fillMissingTitleNames()
        flushTitleNameLookups()
        XCTAssertEqual(library1.games.first?.titleNames, [:])

        let unchangedNoKeysSig = TitleNameLookup.attemptSignature(for: library1.games[0], fallbackKeys: "")
        XCTAssertFalse(TitleNameAttempts.shared.begin(unchangedNoKeysSig), "unchanged inputs must not trigger a duplicate lookup")

        currentKeys = savedKeys.path
        library1.fillMissingTitleNames()
        flushTitleNameLookups()
        XCTAssertEqual(library1.games.first?.displayName(.zh), "十三机兵防卫圈")

        // Case 2: first lookup runs against a partial package copy, then retries automatically once the full file lands.
        let otherID = "01007EF00011E000"
        let otherNum = UInt64(otherID, radix: 16)!
        let otherXCIData = Data(F.xci([("c.nca", F.controlNCA(programID: otherNum, nacp: F.nacp([0: "Breath of the Wild", 14: "旷野之息"]), rightsID: nil))]))
        let partialPath = try write(Data("partial-copy".utf8), "case2/BotW.xci")

        var partialGame = LibraryGame(titleID: otherID, name: otherID)
        partialGame.inputs = ["base": [partialPath.path]]
        let library2 = GameLibrary(file: temporary.appendingPathComponent("library-retry-pkg.json"))
        library2.keysFile = { savedKeys.path }
        library2.upsert(partialGame)

        library2.fillMissingTitleNames()
        flushTitleNameLookups()
        XCTAssertEqual(library2.games.first?.titleNames, [:])

        let partialSig = TitleNameLookup.attemptSignature(for: library2.games[0], fallbackKeys: savedKeys.path)
        XCTAssertFalse(TitleNameAttempts.shared.begin(partialSig), "unchanged broken package must not repeat subprocess or file reads")

        try otherXCIData.write(to: partialPath)
        library2.fillMissingTitleNames()
        flushTitleNameLookups()
        XCTAssertEqual(library2.games.first?.displayName(.zh), "旷野之息")
    }

    /// Update packages override conflicting titles, add missing languages, fall back to base when unreadable, and upgrade library entries.
    func testUpdateControlOverridesBaseWhilePreservingBaseFallbacksAndUpgradingLibrary() throws {
        typealias F = ControlPackageFixture
        let botwID = "01007EF00011E000"
        let id = UInt64(botwID, radix: 16)!
        let keys = try write(Data(F.keysFile().utf8), "keys/prod.keys")

        let baseNSP = try write(
            Data(F.partition([("base.nca", F.controlNCA(programID: id, nacp: F.nacp([0: "Breath of the Wild (v1.0)", 2: "ゼルダの伝説 ブレス オブ ザ ワイルド"]), rightsID: nil))])),
            "botw/Base [01007EF00011E000][v0].nsp"
        )
        let updV1 = try write(
            Data(F.partition([("u1.nca", F.controlNCA(programID: id | 0x800, nacp: F.nacp([0: "The Legend of Zelda: Breath of the Wild", 14: "塞尔达传说 旷野之息 (旧译)"]), rightsID: nil))])),
            "botw/Update [01007EF00011E800][v65536].nsp"
        )
        let updV2 = try write(
            Data(F.partition([("u2.nca", F.controlNCA(programID: id | 0x800, nacp: F.nacp([14: "塞尔达传说 旷野之息", 13: "薩爾達傳說 曠野之息"]), rightsID: nil))])),
            "botw/Update [01007EF00011E800][v131072].nsp"
        )
        let brokenUpdV3 = try write(Data("unreadable-newer-update".utf8), "botw/Update [01007EF00011E800][v196608].nsp")

        // Start with base only in library, then add updates later: base-only titleNames get upgraded automatically.
        var g = LibraryGame(titleID: botwID, name: "Breath of the Wild")
        g.inputs = ["base": [baseNSP.path]]
        let lib = GameLibrary(file: temporary.appendingPathComponent("library-botw-upd.json"))
        lib.keysFile = { keys.path }
        lib.upsert(g)
        lib.fillMissingTitleNames()
        flushTitleNameLookups()
        XCTAssertEqual(lib.games.first?.titleNames, ["en-US": "Breath of the Wild (v1.0)", "ja": "ゼルダの伝説 ブレス オブ ザ ワイルド"])

        var updated = try XCTUnwrap(lib.games.first)
        updated.inputs["update"] = [updV1.path, updV2.path, brokenUpdV3.path]
        lib.upsert(updated)
        lib.fillMissingTitleNames()
        flushTitleNameLookups()

        XCTAssertEqual(lib.games.first?.titleNames, [
            "en-US": "The Legend of Zelda: Breath of the Wild",
            "ja": "ゼルダの伝説 ブレス オブ ザ ワイルド",
            "zh-Hans": "塞尔达传说 旷野之息",
            "zh-Hant": "薩爾達傳說 曠野之息",
        ])

        // Real merged (1G+1U) XCI: both Base and Update Control NCAs share the base ProgramId in their NCA headers, distinguished by displayVersion.
        var baseNACP = F.nacp([0: "Breath of the Wild (v1.0)", 2: "ゼルダの伝説"])
        baseNACP.replaceSubrange(0x3060..<0x3065, with: Array("1.0.0".utf8))
        var updNACP = F.nacp([0: "The Legend of Zelda: Breath of the Wild", 14: "塞尔达传说 旷野之息"])
        updNACP.replaceSubrange(0x3060..<0x3065, with: Array("1.6.0".utf8))
        let mergedXCI = try write(Data(F.xci([
            ("c_base.nca", F.controlNCA(programID: id, nacp: baseNACP, rightsID: nil)),
            ("c_upd.nca", F.controlNCA(programID: id, nacp: updNACP, rightsID: nil)),
        ])), "botw/Merged (1G+1U).xci")
        var mergedGame = LibraryGame(titleID: botwID, name: "Breath of the Wild")
        mergedGame.inputs = ["base": [mergedXCI.path]]
        XCTAssertEqual(TitleNameLookup.names(for: mergedGame, fallbackKeys: keys.path), [
            "en-US": "The Legend of Zelda: Breath of the Wild",
            "ja": "ゼルダの伝説",
            "zh-Hans": "塞尔达传说 旷野之息",
        ])
        XCTAssertEqual(TitleNameLookup.sourceVersion(for: mergedGame, fallbackKeys: keys.path), "1.6.0")
    }

    /// NUP SPEC §5.1 `type=9` localized titles (including PR #20 shifted meta blocks and base-only metadata) resolve and merge cleanly.
    func testNupLocalizedTitlesAndShiftedMetaAndUpdatePrecedence() throws {
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }
        func pad16(_ b: [UInt8]) -> [UInt8] { b + [UInt8](repeating: 0, count: (16 - b.count % 16) % 16) }
        func tlv(_ t: UInt16, _ payload: [UInt8]) -> [UInt8] { le16(t) + le16(0) + le32(UInt32(payload.count)) + payload }
        func locNames(_ pairs: [(String, String)]) -> [UInt8] {
            var out: [UInt8] = []
            for (tag, text) in pairs {
                let tb = Array(tag.utf8), vb = Array(text.utf8)
                out += [UInt8(tb.count)] + tb + le32(UInt32(vb.count)) + vb
            }
            return out
        }
        func makeNup(_ metas: [(kind: UInt8, version: UInt32, rawMeta: [UInt8])]) -> Data {
            let npkg = UInt32(metas.count)
            let rawTocLen = 0x30 + Int(npkg) * 0x40 + 0x18
            let blobOffset = UInt64(0x80 + ((rawTocLen + 15) & ~15))
            var blob: [UInt8] = []
            var pkgRecords: [UInt8] = []
            for m in metas {
                let metaOff = blobOffset + UInt64(blob.count)
                blob += pad16(m.rawMeta)
                var rec: [UInt8] = []
                rec += le64(0x040074A01BF12000)
                rec += le32(0) + le32(0xFFFF_FFFF) + le32(0xFFFF_FFFF)
                rec += le32(m.version) + [m.kind, 0] + le16(0) + le32(0)
                rec += le64(metaOff) + le32(UInt32(m.rawMeta.count)) + [UInt8](repeating: 0, count: 20)
                pkgRecords += rec
            }
            let toc = [0x54, 0x4F, 0x43, 0x01] + le32(npkg) + le64(1) + le64(0) + le64(UInt64(rawTocLen)) + le64(0) + le64(0)
                + pkgRecords + [UInt8](repeating: 0, count: 0x18)
            let tocPadded = pad16(toc)
            let totalSize = blobOffset + UInt64(blob.count)
            let sb = [0x4E, 0x55, 0x50, 0x01] + le16(0x80) + le16(0) + le64(0x80) + le64(UInt64(toc.count))
                + [UInt8](repeating: 0, count: 32) + le64(blobOffset) + le64(totalSize) + le32(npkg) + le32(0) + [UInt8](repeating: 0, count: 48)
            return Data(sb + tocPadded + blob)
        }

        // 1. Donkey Kong Bananza layout: base has SPEC §5.1 type=9 localized titles; update v3.2.0 only carries display version (type=4).
        let baseMeta = tlv(9, locNames([
            ("en-us", "Donkey Kong Bananza"),
            ("ja", "ドンキーコング バナンザ"),
            ("zh-hans", "咚奇刚 蕉力全开"),
            ("zh-hant", "咚奇剛 蕉力全開"),
        ]))
        let updMeta = tlv(4, Array("3.2.0".utf8))
        let dkbURL = try write(makeNup([(0, 0, baseMeta), (1, 458752, updMeta)]), "nup/DKB.nup")
        var dkb = LibraryGame(titleID: "040074A01BF12000", name: "Donkey Kong Bananza")
        dkb.inputs = ["base": [dkbURL.path]]
        XCTAssertEqual(TitleNameLookup.names(for: dkb), [
            "en-US": "Donkey Kong Bananza",
            "ja": "ドンキーコング バナンザ",
            "zh-Hans": "咚奇刚 蕉力全开",
            "zh-Hant": "咚奇剛 蕉力全開",
        ])

        // 2. Shifted meta block (nup PR #20: type=0 marker + type=8 localized titles -> shifted +1 to type=9), with update overriding zh-Hans.
        var fakeNpdm = [UInt8](repeating: 0, count: 0x98)
        fakeNpdm.replaceSubrange(0..<4, with: Array("META".utf8))
        fakeNpdm.replaceSubrange(0x70..<0x78, with: le32(0x80) + le32(0x18))
        fakeNpdm.replaceSubrange(0x80..<0x84, with: Array("ACI0".utf8))
        let shiftedBase = tlv(0, fakeNpdm) + tlv(8, locNames([("en-us", "Base Title"), ("zh-hans", "旧译名"), ("ko", "한국어 제목")]))
        let shiftedUpd = tlv(0, fakeNpdm) + tlv(8, locNames([("zh-hans", "新译名")]))
        let shiftedURL = try write(makeNup([(0, 0, shiftedBase), (1, 65536, shiftedUpd)]), "nup/Shifted.nup")
        var shiftedGame = LibraryGame(titleID: "040074A01BF12000", name: "Base Title")
        shiftedGame.inputs = ["base": [shiftedURL.path]]
        XCTAssertEqual(TitleNameLookup.names(for: shiftedGame), [
            "en-US": "Base Title",
            "zh-Hans": "新译名",
            "ko": "한국어 제목",
        ])
    }
}
