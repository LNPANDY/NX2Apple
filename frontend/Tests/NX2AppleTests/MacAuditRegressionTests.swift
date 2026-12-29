import CryptoKit
import Foundation
import XCTest
@testable import NX2Apple
@testable import NXCore

@MainActor final class MacAuditRegressionTests: IsolatedDefaultsTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mac-audit-reg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        try super.tearDownWithError()
    }

    /// P0-3: TitleNameLookup must read localized names from TOC-at-end NUP containers and reject truncated/out-of-bounds ones.
    func testTitleNameLookupReadsTOCAtEndNUPAndRejectsTruncated() throws {
        func put(_ d: inout [UInt8], _ o: Int, _ v: UInt64, _ n: Int) {
            for i in 0..<n { d[o + i] = UInt8((v >> (8 * UInt64(i))) & 0xFF) }
        }
        func makeLocalizedPayload(tag: String, name: String) -> [UInt8] {
            let tagBytes = Array(tag.utf8), textBytes = Array(name.utf8)
            var p: [UInt8] = [UInt8(tagBytes.count)]
            p.append(contentsOf: tagBytes)
            var len = UInt32(textBytes.count).littleEndian
            withUnsafeBytes(of: &len) { p.append(contentsOf: $0) }
            p.append(contentsOf: textBytes)
            return p
        }
        func makeTLV(type: UInt16, payload: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: 8 + payload.count)
            put(&out, 0, UInt64(type), 2)
            put(&out, 4, UInt64(payload.count), 4)
            out.replaceSubrange(8..<(8 + payload.count), with: payload)
            return out
        }

        let meta = makeTLV(type: 9, payload: makeLocalizedPayload(tag: "en-US", name: "The Witcher 3"))
        let metaOff = 0x80
        let tocOff = ((metaOff + meta.count + 15) / 16) * 16
        let tocSize = 0x30 + 0x40
        let total = tocOff + tocSize
        var d = [UInt8](repeating: 0, count: total)
        d.replaceSubrange(0..<4, with: [0x4E, 0x55, 0x50, 0x01])
        put(&d, 0x04, 0x80, 2)
        put(&d, 0x08, UInt64(tocOff), 8)
        put(&d, 0x10, UInt64(tocSize), 8)
        put(&d, 0x38, 0xDEAD_BEEF, 8)
        put(&d, 0x40, 0x1234_5678, 8)
        put(&d, 0x48, 1, 4)
        d.replaceSubrange(metaOff..<(metaOff + meta.count), with: meta)
        d.replaceSubrange(tocOff..<(tocOff + 4), with: [0x54, 0x4F, 0x43, 0x01])
        put(&d, tocOff + 4, 1, 4)
        let pkgOff = tocOff + 0x30
        put(&d, pkgOff, 0x01003D100E9C6000, 8)
        d[pkgOff + 24] = 0
        put(&d, pkgOff + 32, UInt64(metaOff), 8)
        put(&d, pkgOff + 40, UInt64(meta.count), 4)
        let sha = Array(SHA256.hash(data: Data(d[tocOff..<total])))
        d.replaceSubrange(0x18..<0x38, with: sha)

        let nupURL = root.appendingPathComponent("Witcher3.nup")
        try Data(d).write(to: nupURL)
        let names = TitleNameLookup.readNupNames(at: nupURL.path)
        XCTAssertEqual(names["en-US"], "The Witcher 3")

        let truncatedURL = root.appendingPathComponent("Witcher3Truncated.nup")
        try Data(d.dropLast()).write(to: truncatedURL)
        XCTAssertTrue(TitleNameLookup.readNupNames(at: truncatedURL.path).isEmpty)
    }

    /// P0-4 & P2-2: DeleteGameSheet reads DefaultBuildPreference, binds plan.upstream, and drops stale async measurements.
    func testDeleteGameSheetScopeBindingGenerationGuardAndDefaultsPreference() throws {
        let tid = "0100F2C0115B6000"
        let nxApp = root.appendingPathComponent("TOTK.app")
        let mngApp = root.appendingPathComponent("TOTK [MNG].app")
        try FileManager.default.createDirectory(at: nxApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mngApp, withIntermediateDirectories: true)

        var game = LibraryGame(titleID: tid, name: "TOTK", appPath: nxApp.path)
        game.macBuilds = [
            EngineUpstreamKind.nxnative.rawValue: LibraryMacBuild(upstream: .nxnative, appPath: nxApp.path),
            EngineUpstreamKind.macNativeGames.rawValue: LibraryMacBuild(upstream: .macNativeGames, appPath: mngApp.path),
        ]

        DefaultBuildPreference.set(.macNativeGames, titleID: tid, defaults: testDefaults)
        XCTAssertEqual(DeleteGameSheet.initialUpstream(for: game, defaults: testDefaults), .macNativeGames)
        XCTAssertEqual(DeleteGameSheet.initialUpstream(for: game, defaults: nil), .nxnative)

        let singlePlan = GameDeletion.plan(for: game, shellRoot: "", upstream: .macNativeGames, measure: false)
        XCTAssertEqual(singlePlan.upstream, .macNativeGames)
        let allPlan = GameDeletion.plan(for: game, shellRoot: "", upstream: nil, measure: false)
        XCTAssertNil(allPlan.upstream)

        XCTAssertTrue(DeleteGameSheet.shouldAcceptMeasuredPlan(
            generation: 2, currentGeneration: 2, scope: .macNativeGames, activeScope: .macNativeGames
        ))
        XCTAssertFalse(DeleteGameSheet.shouldAcceptMeasuredPlan(
            generation: 1, currentGeneration: 2, scope: .macNativeGames, activeScope: .macNativeGames
        ), "stale generation must be dropped")
        XCTAssertFalse(DeleteGameSheet.shouldAcceptMeasuredPlan(
            generation: 2, currentGeneration: 2, scope: nil, activeScope: .macNativeGames
        ), "mismatched scope must be dropped")
    }

    /// P1-8: BuildSelectedSheet resolves Switch 2 Edition aliases via canonicalTitleID and respects nupSupportedTitleIDs.
    func testBuildSelectedSheetResolvesCanonicalSwitch2EditionAliasForNUP() {
        let aliasTID = "0400F2C0115B6001"
        XCTAssertEqual(
            BuildSelectedSheet.rowEngineTag(
                for: aliasTID,
                selectedTarget: BuildTarget.mac,
                activeUpstream: .macNativeGames,
                isNUP: true,
                supportsGenericNUP: true
            ),
            .macNativeGames
        )
        XCTAssertTrue(
            BuildSelectedSheet.rowAvailableTunedEngines(
                for: aliasTID,
                activeUpstream: .nxnative,
                isNUP: true,
                supportsGenericNUP: true
            ).contains(.macNativeGames)
        )
        XCTAssertEqual(
            BuildSelectedSheet.rowEngineTag(
                for: "0400486024DEC000",
                selectedTarget: BuildTarget.mac,
                activeUpstream: .macNativeGames,
                isNUP: true,
                supportsGenericNUP: false
            ),
            .macNativeGames
        )
        // Negative check: non-NUP-supported title falls back to nxnative when supportsGenericNUP is false.
        XCTAssertEqual(
            BuildSelectedSheet.rowEngineTag(
                for: aliasTID,
                selectedTarget: BuildTarget.mac,
                activeUpstream: .macNativeGames,
                isNUP: true,
                supportsGenericNUP: false
            ),
            .nxnative
        )
    }
}
