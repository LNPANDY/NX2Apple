import Foundation
import Testing
@testable import ShellHost

@MainActor @Suite struct BookmarkStoreTests {
    private func makeStore(_ box: Sandbox, key: String = BookmarkStore.gameDataKey) -> BookmarkStore {
        BookmarkStore(defaults: box.defaults(Fixtures.orbit), key: key)
    }

    @Test func nothingStoredResolvesToNone() throws {
        let box = try Sandbox()
        let store = makeStore(box)
        #expect(store.resolve() == .none)
        #expect(!store.hasBookmark)
    }

    @Test func storesResolvesAndClears() throws {
        let box = try Sandbox()
        let folder = box.root.appendingPathComponent("Drive/Data", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = makeStore(box)
        #expect(store.store(folder))
        #expect(store.hasBookmark)
        guard case .url(let url) = store.resolve() else { Issue.record("did not resolve"); return }
        #expect(url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        // A second store over the same suite (a relaunch) resolves it too.
        guard case .url = makeStore(box).resolve() else { Issue.record("did not resolve after relaunch"); return }
        store.clear()
        #expect(store.resolve() == .none)
        #expect(!store.hasBookmark)
    }

    @Test func aMissingFolderIsNotBookmarked() throws {
        let box = try Sandbox()
        let store = makeStore(box)
        #expect(!store.store(box.root.appendingPathComponent("not-there")))
        #expect(!store.hasBookmark)
    }

    @Test func aBookmarkThatDoesNotResolveIsStale() throws {
        let box = try Sandbox()
        box.defaults(Fixtures.orbit).set(Data("not a bookmark".utf8), forKey: BookmarkStore.gameDataKey)
        let store = makeStore(box)
        #expect(store.resolve() == .stale)
        #expect(store.hasBookmark, "the data stays, the player may install the same signature again")
    }

    @Test func dataAndCloudKeepSeparateBookmarks() throws {
        let box = try Sandbox()
        let a = box.root.appendingPathComponent("A", isDirectory: true), b = box.root.appendingPathComponent("B", isDirectory: true)
        for d in [a, b] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let data = makeStore(box), cloud = makeStore(box, key: BookmarkStore.cloudSavesKey)
        #expect(data.store(a) && cloud.store(b))
        data.clear()
        #expect(data.resolve() == .none)
        guard case .url(let url) = cloud.resolve() else { Issue.record("cloud lost"); return }
        #expect(url.lastPathComponent == "B")
        #expect(BookmarkStore.gameDataKey == "pickedDataBookmark" && BookmarkStore.cloudSavesKey == "cloudSavesBookmark")
    }

    @Test func aRelocatedFolderStillResolvesToItsNewPlace() throws {
        let box = try Sandbox()
        let a = box.root.appendingPathComponent("Old", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        let store = makeStore(box)
        #expect(store.store(a))
        let moved = box.root.appendingPathComponent("New", isDirectory: true)
        try FileManager.default.moveItem(at: a, to: moved)
        guard case .url(let url) = store.resolve() else { Issue.record("did not follow the move"); return }
        #expect(url.lastPathComponent == "New")
    }

    @Test func storeKeepsSecurityScopeOpenAndDeinitReleasesIt() throws {
        let box = try Sandbox()
        let folderA = box.root.appendingPathComponent("ScopedA", isDirectory: true)
        let folderB = box.root.appendingPathComponent("ScopedB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        final class ScopeRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var started: [String] = []
            private(set) var stopped: [String] = []
            var activeCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return started.count - stopped.count
            }
            func start(_ url: URL) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                started.append(url.resolvingSymlinksInPath().path)
                return true
            }
            func stop(_ url: URL) {
                lock.lock()
                defer { lock.unlock() }
                stopped.append(url.resolvingSymlinksInPath().path)
            }
        }

        let recorder = ScopeRecorder()
        let access = BookmarkStore.ScopeAccess(start: { recorder.start($0) }, stop: { recorder.stop($0) })
        var store: BookmarkStore? = BookmarkStore(defaults: box.defaults(Fixtures.orbit), key: BookmarkStore.gameDataKey, scope: access)

        #expect(store?.store(folderA) == true)
        #expect(recorder.activeCount == 1, "store must keep the newly granted security scope open")
        #expect(recorder.stopped.isEmpty)

        guard case .url = store?.resolve() else {
            Issue.record("did not resolve")
            return
        }
        #expect(recorder.activeCount == 1)
        let startsAfterFirstResolve = recorder.started.count
        guard case .url = store?.resolve() else {
            Issue.record("did not resolve on second call")
            return
        }
        #expect(recorder.started.count == startsAfterFirstResolve, "resolving the same held path must not open a duplicate scope")
        #expect(recorder.activeCount == 1)

        #expect(store?.store(folderB) == true)
        #expect(recorder.activeCount == 1, "storing a new folder releases the previous scope and holds the new one")
        #expect(recorder.started.last == folderB.resolvingSymlinksInPath().path)

        store = nil
        #expect(recorder.activeCount == 0, "deinit must release the held security scope")
        #expect(recorder.stopped.last == folderB.resolvingSymlinksInPath().path)
    }

    @Test func failedStoreClosesTemporaryScopeAndUnscopedResolveDoesNotStop() throws {
        let box = try Sandbox()
        let folder = box.root.appendingPathComponent("Plain", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        final class Counter: @unchecked Sendable {
            var starts = 0
            var stops = 0
        }

        let scoped = Counter()
        let failingStore = BookmarkStore(
            defaults: box.defaults(Fixtures.orbit),
            key: BookmarkStore.gameDataKey,
            scope: BookmarkStore.ScopeAccess(
                start: { _ in
                    scoped.starts += 1
                    return true
                },
                stop: { _ in
                    scoped.stops += 1
                }
            )
        )
        #expect(!failingStore.store(box.root.appendingPathComponent("missing-folder")))
        #expect(scoped.starts == 1 && scoped.stops == 1, "a failed store must close the scope it just opened")

        let unscoped = Counter()
        var plainStore: BookmarkStore? = BookmarkStore(
            defaults: box.defaults(Fixtures.orbit),
            key: BookmarkStore.gameDataKey,
            scope: BookmarkStore.ScopeAccess(
                start: { _ in
                    unscoped.starts += 1
                    return false
                },
                stop: { _ in
                    unscoped.stops += 1
                }
            )
        )
        #expect(plainStore?.store(folder) == true)
        guard case .url(let resolved) = plainStore?.resolve() else {
            Issue.record("unscoped bookmark should still resolve")
            return
        }
        #expect(resolved.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        plainStore?.clear()
        plainStore = nil
        #expect(unscoped.stops == 0, "must never call stopAccessingSecurityScopedResource when start returned false")
    }

    @Test func repeatedResolveAfterFailedScopeStartDoesNotRetryStart() throws {
        let box = try Sandbox()
        let folderA = box.root.appendingPathComponent("Alpha", isDirectory: true)
        let folderB = box.root.appendingPathComponent("Beta", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        final class Counter: @unchecked Sendable {
            var starts = 0
            var stops = 0
        }

        let defaults = box.defaults(Fixtures.orbit)
        let calls = Counter()
        let store = BookmarkStore(
            defaults: defaults,
            key: BookmarkStore.gameDataKey,
            scope: BookmarkStore.ScopeAccess(
                start: { _ in
                    calls.starts += 1
                    return false
                },
                stop: { _ in
                    calls.stops += 1
                }
            )
        )

        #expect(store.store(folderA))
        #expect(calls.starts == 1)
        for _ in 0..<5 {
            guard case .url(let url) = store.resolve() else {
                Issue.record("expected resolved URL even without security scope")
                return
            }
            #expect(url.resolvingSymlinksInPath().path == folderA.resolvingSymlinksInPath().path)
        }
        #expect(calls.starts == 1, "repeated resolves of an unchanged unscoped bookmark must not spam scope.start")

        #expect(store.store(folderB))
        #expect(calls.starts == 2, "storing a new URL must retry scope.start")
        for _ in 0..<3 {
            _ = store.resolve()
        }
        #expect(calls.starts == 2)

        store.clear()
        #if os(macOS)
        let createOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let createOptions: URL.BookmarkCreationOptions = []
        #endif
        let externalData = try folderA.bookmarkData(options: createOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(externalData, forKey: BookmarkStore.gameDataKey)
        _ = store.resolve()
        _ = store.resolve()
        #expect(calls.starts == 3, "replacing bookmark data after clear must attempt scope.start once")
        #expect(calls.stops == 0)
    }

    /// Regression: Repeated `BookmarkStore.resolve()` calls must hit the cache instead of calling `URL(resolvingBookmarkData:)` again,
    /// preventing ENOMEM (12) sandbox extension exhaustion on iOS, while invalidating on move, clear, or external bookmark changes.
    @Test func repeatedResolveReturnsCachedURLWithoutReResolvingBookmarkData() throws {
        let box = try Sandbox()
        let folderA = box.root.appendingPathComponent("CachedA", isDirectory: true)
        let folderB = box.root.appendingPathComponent("CachedB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)

        final class ResolverCounter: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var count = 0
            func resolve(_ data: Data, _ options: URL.BookmarkResolutionOptions) throws -> (url: URL, isStale: Bool) {
                lock.lock()
                count += 1
                lock.unlock()
                var stale = false
                let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
                return (url, stale)
            }
        }

        let counter = ResolverCounter()
        let defaults = box.defaults(Fixtures.orbit)
        let store = BookmarkStore(
            defaults: defaults,
            key: BookmarkStore.cloudSavesKey,
            scope: BookmarkStore.ScopeAccess(start: { _ in true }, stop: { _ in }),
            bookmarkResolver: { try counter.resolve($0, $1) }
        )

        #expect(store.store(folderA))
        #expect(counter.count == 1, "store verifies bookmark resolution once and primes the cache")

        for _ in 0..<20 {
            guard case .url(let resolved) = store.resolve() else {
                Issue.record("expected cached URL")
                return
            }
            #expect(resolved.resolvingSymlinksInPath().path == folderA.resolvingSymlinksInPath().path)
        }
        #expect(counter.count == 1, "20 repeated resolves must hit cache without re-resolving bookmark data")

        // Simulate relaunch: new BookmarkStore instance resolves once, then hits cache for the next 10 calls
        let relaunched = BookmarkStore(
            defaults: defaults,
            key: BookmarkStore.cloudSavesKey,
            scope: BookmarkStore.ScopeAccess(start: { _ in true }, stop: { _ in }),
            bookmarkResolver: { try counter.resolve($0, $1) }
        )
        for _ in 0..<10 {
            guard case .url(let resolved) = relaunched.resolve() else {
                Issue.record("expected resolved URL after relaunch")
                return
            }
            #expect(resolved.resolvingSymlinksInPath().path == folderA.resolvingSymlinksInPath().path)
        }
        #expect(counter.count == 2, "relaunched store should resolve once and cache the remaining 9 calls")

        // External bookmark Data change invalidates cache and resolves the new path
        #if os(macOS)
        let createOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let createOptions: URL.BookmarkCreationOptions = []
        #endif
        let dataB = try folderB.bookmarkData(options: createOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(dataB, forKey: BookmarkStore.cloudSavesKey)
        guard case .url(let resolvedB) = relaunched.resolve() else {
            Issue.record("expected resolved folderB")
            return
        }
        #expect(resolvedB.resolvingSymlinksInPath().path == folderB.resolvingSymlinksInPath().path)
        #expect(counter.count == 3)
        _ = relaunched.resolve()
        #expect(counter.count == 3)
    }

    @Test func replacingDataAtSamePathRenewsScopeAndFailedReplacementKeepsIt() throws {
        let box = try Sandbox()
        let folder = box.root
        final class Recorder: @unchecked Sendable {
            var starts = 0
            var stops = 0
        }
        let calls = Recorder()
        let defaults = box.defaults(Fixtures.orbit)
        let key = BookmarkStore.cloudSavesKey
        let store = BookmarkStore(defaults: defaults, key: key, scope: .init(
            start: { _ in calls.starts += 1; return true },
            stop: { _ in calls.stops += 1 }
        ), bookmarkResolver: { _, _ in (folder, false) })
        for byte in [1, 2] {
            defaults.set(Data([UInt8(byte)]), forKey: key)
            #expect(store.resolve() == .url(folder))
            #expect(calls.starts == byte)
            #expect(calls.stops == byte - 1)
        }
        #expect(!store.store(folder.appendingPathComponent("missing")))
        #expect(calls.starts - calls.stops == 1)
        store.clear()
        #expect(calls.starts == calls.stops)
    }
}
