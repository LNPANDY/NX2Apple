import Foundation
import XCTest
@testable import NXCore

final class LibraryFolderWatcherTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-watcher-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testShouldIgnoreEventFiltersBuildSavesLogsMetadataAndDeepPaths() {
        let roots = [root.path]

        XCTAssertFalse(LibraryFolderWatcher.shouldIgnoreEvent(path: root.path, underRoots: roots))
        XCTAssertFalse(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("Game [0100000000001000][v0].nsp").path, underRoots: roots))
        XCTAssertFalse(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("Sub/Game/prod.keys").path, underRoots: roots))
        XCTAssertFalse(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("keys/prod.keys").path, underRoots: roots))
        XCTAssertFalse(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("Game.app/Contents/Info.plist").path, underRoots: roots))

        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("0100000000001000_build/extract/main").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("Game/romfs/data.bin").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("shader/cache.bin").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("save/0100000000001000/slot.sav").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("save_device/0100000000001000/dev.bin").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("log/0100000000001000.log").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent(".DS_Store").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("._Game.nsp").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent(".nx2apple/state.json").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("save-backups/2026-01-01/a.bin").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: root.appendingPathComponent("1/2/3/4/5/6/deep.nsp").path, underRoots: roots))
        XCTAssertTrue(LibraryFolderWatcher.shouldIgnoreEvent(path: "/tmp/unrelated/Game.nsp", underRoots: roots))
    }

    func testWatcherFiresDebouncedOnNewPackageAndIgnoresBuildOutput() throws {
        let buildDir = root.appendingPathComponent("0100000000001000_build/extract", isDirectory: true)
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)

        let lock = NSLock()
        var callbackCount = 0
        var activeExpectation: XCTestExpectation?

        let watcher = LibraryFolderWatcher(debounce: 0.2) {
            lock.lock()
            callbackCount += 1
            let exp = activeExpectation
            lock.unlock()
            exp?.fulfill()
        }
        defer { watcher.stop() }

        watcher.update(paths: [root.path])
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        // Writing inside `<tid>_build/extract/` must not trigger a rescan.
        let ignoredExp = expectation(description: "ignored build write")
        ignoredExp.isInverted = true
        lock.lock()
        activeExpectation = ignoredExp
        lock.unlock()
        try Data("shader".utf8).write(to: buildDir.appendingPathComponent("main.bin"))
        wait(for: [ignoredExp], timeout: 0.5)

        // Adding a game package in the library root triggers one debounced callback.
        let beforeCount: Int = {
            lock.lock()
            defer { lock.unlock() }
            return callbackCount
        }()
        let addedExp = expectation(description: "new package triggers callback")
        lock.lock()
        activeExpectation = addedExp
        lock.unlock()
        try Data([0]).write(to: root.appendingPathComponent("Celeste [01002B30028F6000][v0].nsp"))
        wait(for: [addedExp], timeout: 3.0)

        lock.lock()
        let afterCount = callbackCount
        activeExpectation = nil
        lock.unlock()
        XCTAssertGreaterThan(afterCount, beforeCount)

        // Stopping the watcher prevents any further notifications.
        watcher.stop()
        let stoppedExp = expectation(description: "stopped watcher does not fire")
        stoppedExp.isInverted = true
        lock.lock()
        activeExpectation = stoppedExp
        lock.unlock()
        try Data([0]).write(to: root.appendingPathComponent("Hades [0100535012974000][v0].nsp"))
        wait(for: [stoppedExp], timeout: 0.5)
    }
}
