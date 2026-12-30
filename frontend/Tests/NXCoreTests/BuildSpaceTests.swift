import XCTest
@testable import NXCore

/// #966: the check before a build compares the game files' size, the least a build needs, with the free space.
final class BuildSpaceTests: XCTestCase {
    func testShortWhenTheFreeSpaceIsBelowTheFilesAlone() {
        XCTAssertTrue(BuildSpace(needed: 10, available: 9).isShort)
        XCTAssertFalse(BuildSpace(needed: 10, available: 10).isShort)
    }

    func testSizeCountsFilesAndFoldersAndIgnoresMissingPaths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("space-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: dir.appendingPathComponent("a.bin"))
        try Data(count: 50).write(to: dir.appendingPathComponent("sub/b.bin"))
        XCTAssertEqual(BuildSpace.size(of: [dir.path, dir.appendingPathComponent("a.bin").path, "/nonexistent-\(UUID())", ""]), 250)
    }

    func testAvailableLooksAtTheNearestExistingParent() {
        XCTAssertNotNil(BuildSpace.available(at: NSTemporaryDirectory() + "not-yet/made"))
    }

    /// #1155: macOS answers 0 (or nil) for `volumeAvailableCapacityForImportantUsage` on exFAT external drives,
    /// while `statfs` (`DriveCopy.volume`) reports the drive's real free space.
    func testAvailableFallsBackToStatfsWhenImportantUsageReportsZeroOrNil() {
        let probe = NSTemporaryDirectory() + "not-yet/made"
        XCTAssertEqual(
            BuildSpace.available(at: probe, importantCapacity: { _ in 0 }, fallbackCapacity: { _, _ in 120_000_000_000 }),
            120_000_000_000
        )
        XCTAssertEqual(
            BuildSpace.available(at: probe, importantCapacity: { _ in nil }, fallbackCapacity: { _, _ in 120_000_000_000 }),
            120_000_000_000
        )
        // Truly full volume: both report 0, so 0 is preserved and blocks the build.
        XCTAssertEqual(
            BuildSpace.available(at: probe, importantCapacity: { _ in 0 }, fallbackCapacity: { _, _ in 0 }),
            0
        )
        // Positive important-usage capacity (e.g. APFS with purgeable space) wins without calling fallback.
        XCTAssertEqual(
            BuildSpace.available(at: probe, importantCapacity: { _ in 80_000_000_000 }, fallbackCapacity: { _, _ in 40_000_000_000 }),
            80_000_000_000
        )
        // Unreadable volume on both paths returns nil so preflight skips rather than false-blocking.
        XCTAssertNil(BuildSpace.available(at: probe, importantCapacity: { _ in nil }, fallbackCapacity: { _, _ in nil }))
        XCTAssertNil(BuildSpace.available(at: ""))
    }

    /// #2051: NUP and dump builds write `RomFS.img.inputs.json` instead of `extract.key`, and unfinished
    /// extractions leave `RomFS.img.part` behind.
    func testFinishedExtractionRecognizesNupAndDumpInputsMarkerAndRejectsIncomplete() throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("finished-extract-" + UUID().uuidString)
        defer { try? fm.removeItem(at: workDir) }
        let versionDir = workDir.appendingPathComponent("extract/v0")
        try fm.createDirectory(at: versionDir.appendingPathComponent("ExeFS"), withIntermediateDirectories: true)
        try Data(count: 64).write(to: versionDir.appendingPathComponent("ExeFS/main"))
        try Data(count: 4096).write(to: versionDir.appendingPathComponent("RomFS.img"))

        // Neither `extract.key` nor `RomFS.img.inputs.json` present: not counted.
        XCTAssertEqual(BuildSpace.finishedExtraction(in: workDir.path, fm: fm), 0)

        // NUP / dump completion marker (`RomFS.img.inputs.json`) without `extract.key`: counted.
        let inputsMarker = versionDir.appendingPathComponent("RomFS.img.inputs.json")
        try Data("{}".utf8).write(to: inputsMarker)
        let expected = BuildSpace.size(of: [versionDir.path], fm: fm)
        XCTAssertGreaterThan(expected, 0)
        XCTAssertEqual(BuildSpace.finishedExtraction(in: workDir.path, fm: fm), expected)

        // Unfinished `.part` alongside files: not counted.
        let partFile = versionDir.appendingPathComponent("RomFS.img.part")
        try Data(count: 128).write(to: partFile)
        XCTAssertEqual(BuildSpace.finishedExtraction(in: workDir.path, fm: fm), 0)

        // Removing `.part` and switching to `extract.key` still counts.
        try fm.removeItem(at: partFile)
        try fm.removeItem(at: inputsMarker)
        XCTAssertEqual(BuildSpace.finishedExtraction(in: workDir.path, fm: fm), 0)
        try Data("fingerprint\n".utf8).write(to: versionDir.appendingPathComponent("extract.key"))
        XCTAssertEqual(
            BuildSpace.finishedExtraction(in: workDir.path, fm: fm),
            BuildSpace.size(of: [versionDir.path], fm: fm)
        )
    }
}
