import Foundation
import SwitchSaveSync
import XCTest
@testable import NXModel

final class CloudDirectoryWatcherTests: XCTestCase {
    func testFallbackPollsInPlaceChangesToCurrentAndLegacyManifestsAndPlaceholders() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let games = root.appendingPathComponent("A-game", isDirectory: true)
        let cloud = root.appendingPathComponent("Z-cloud", isDirectory: true)
        for folder in [games, cloud] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let current = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        let legacy = SwitchSyncedDeviceManifest.legacyCloudFileURL(in: cloud)
        for file in [current, legacy, DMSyncArchive.iCloudPlaceholderURL(for: current), DMSyncArchive.iCloudPlaceholderURL(for: legacy)] {
            try Data("original".utf8).write(to: file)
            let watcher = CloudDirectoryWatcher(maxWatchedFDs: 1, fallbackScanInterval: 0.025)
            defer { watcher.stop() }
            let changed = expectation(description: "Poll detected \(file.lastPathComponent)")
            changed.assertForOverFulfill = false
            watcher.updateWatchedPaths([games.path, cloud.path], synchronousForTesting: true) { _ in changed.fulfill() }
            XCTAssertTrue(watcher.isDegradedToFallbackScan)
            XCTAssertEqual(watcher.watchedPaths, [games.path])

            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data("changed with new size".utf8))
            try handle.close()
            await fulfillment(of: [changed], timeout: 2)
        }
    }

    func testDirectoryEventInstallsFileWatchForNewManifest() async throws {
        let cloud = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cloud) }
        let manifest = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        let watcher = CloudDirectoryWatcher(fallbackScanInterval: 60)
        defer { watcher.stop() }
        let changed = expectation(description: "Directory creation event")
        changed.assertForOverFulfill = false
        watcher.updateWatchedPaths([], prioritizedPaths: [cloud.path, manifest.path], synchronousForTesting: true) { _ in
            changed.fulfill()
        }
        XCTAssertEqual(watcher.watchedPaths, [cloud.path])

        try Data("new manifest".utf8).write(to: manifest)
        await fulfillment(of: [changed], timeout: 2)
        XCTAssertEqual(watcher.watchedPaths, [cloud.path, manifest.path])
    }

    func testPriorityCloudRootAndManifestDisplaceExistingGameWatchesAtDescriptorLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let games = try (0..<70).map { index -> String in
            let folder = root.appendingPathComponent("A-game-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.path
        }
        let cloud = root.appendingPathComponent("Z-cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let manifest = SwitchSyncedDeviceManifest.cloudFileURL(in: cloud)
        try Data().write(to: manifest)

        let watcher = CloudDirectoryWatcher()
        defer { watcher.stop() }
        watcher.updateWatchedPaths(Set(games), synchronousForTesting: true) { _ in }
        XCTAssertEqual(watcher.watchedPathCount, 64)
        let priority: Set<String> = [cloud.path, manifest.path]
        watcher.updateWatchedPaths(Set(games), prioritizedPaths: [cloud.path, manifest.path], synchronousForTesting: true) { _ in }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !priority.isSubset(of: watcher.watchedPaths) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(priority.isSubset(of: watcher.watchedPaths))
        XCTAssertTrue(watcher.isDegradedToFallbackScan)
        XCTAssertLessThanOrEqual(watcher.activeOpenFDCount, 64)
    }
}
