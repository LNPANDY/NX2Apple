import XCTest
@testable import NXCore

final class RomFSDefaultsImageTests: XCTestCase {
    private var root: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nx2apple-romfs-defaults-" + UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: root)
    }

    private func writeMinimalRomFS(at path: String, indexPayload: Data, dataPayload: Data) throws -> String {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var bytes = Data("DMROMFS1".utf8)
        let indexOff: UInt64 = 32 + UInt64(dataPayload.count)
        let indexSize = UInt64(indexPayload.count)
        let entryCount: UInt64 = 1
        var leIndexOff = indexOff.littleEndian
        var leIndexSize = indexSize.littleEndian
        var leEntryCount = entryCount.littleEndian
        bytes.append(Data(bytes: &leIndexOff, count: 8))
        bytes.append(Data(bytes: &leIndexSize, count: 8))
        bytes.append(Data(bytes: &leEntryCount, count: 8))
        bytes.append(dataPayload)
        bytes.append(indexPayload)
        try bytes.write(to: URL(fileURLWithPath: path))
        let id = try XCTUnwrap(RomfsImageIdentity.computeIdentity(of: path))
        return String(format: "DMROMFSID1 title=0100DC800A602000 version=1.10.1 build=v655360 size=%llu index=%016llx",
                      id.size, id.index)
    }

    func testExtractedRomFSImagePrefersDefaultsAndRespectsExpectedIdentity() throws {
        let verDir = root + "/work/extract/v655360"
        let stockPath = verDir + "/RomFS.img"
        let defaultsPath = verDir + "/RomFS.defaults.img"

        let stockID = try writeMinimalRomFS(
            at: stockPath,
            indexPayload: Data("stock-index".utf8),
            dataPayload: Data(repeating: 0x11, count: 64)
        )
        let defaultsID = try writeMinimalRomFS(
            at: defaultsPath,
            indexPayload: Data("defaults-index-overlay".utf8),
            dataPayload: Data(repeating: 0x22, count: 128)
        )
        XCTAssertNotEqual(stockID, defaultsID)

        XCTAssertEqual(RomFSArchive.extractedRomFSImage(in: verDir), defaultsPath)
        XCTAssertEqual(RomFSArchive.extractedRomFSImage(in: verDir, expectedIdentity: defaultsID), defaultsPath)
        XCTAssertEqual(RomFSArchive.extractedRomFSImage(in: verDir, expectedIdentity: stockID), stockPath)
        XCTAssertEqual(OneGameIPA.locateExtractedRomFSImage(in: root + "/work"), defaultsPath)
    }

    func testExtractedVersionAndCleanupCoverRomFSDefaultsArtifacts() throws {
        let workDir = root + "/work2"
        let verDir = workDir + "/extract/v65536"
        let defaultsPath = verDir + "/RomFS.defaults.img"
        _ = try writeMinimalRomFS(
            at: defaultsPath,
            indexPayload: Data("defaults-only".utf8),
            dataPayload: Data(repeating: 0x33, count: 32)
        )
        try "key".write(toFile: verDir + "/RomFS.defaults.key", atomically: true, encoding: .utf8)
        try "id".write(toFile: verDir + "/RomFS.defaults.img.id", atomically: true, encoding: .utf8)
        try "fmt".write(toFile: verDir + "/RomFS.defaults.img.formats", atomically: true, encoding: .utf8)

        XCTAssertEqual(RomFSArchive.extractedVersion(in: workDir + "/extract"), "v65536")
        PostBuildCleanup.cleanWorkDirectory(workDir, removeExtractedRomFS: true)
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: defaultsPath))
        XCTAssertFalse(fm.fileExists(atPath: verDir + "/RomFS.defaults.key"))
        XCTAssertFalse(fm.fileExists(atPath: verDir + "/RomFS.defaults.img.id"))
        XCTAssertFalse(fm.fileExists(atPath: verDir + "/RomFS.defaults.img.formats"))
    }
}
