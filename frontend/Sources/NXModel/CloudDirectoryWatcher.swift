import Darwin
import Foundation
import SwitchSaveSync

/// Lightweight `DispatchSource` file/directory watcher (CODE-11 + R2-08):
/// - Opens descriptors with `O_EVTONLY | O_CLOEXEC` to avoid leaking FDs to children.
/// - Uses independent `stopGeneration` / `updateGeneration` so late callbacks after `stop()` never reinstall watches.
/// - Enforces `maxWatchedFDs` counting pending async closes (`openFDCountInternal`).
/// - Starts a bounded low-frequency fallback scanner (R2-08) when over budget or `open()` fails to cover unwatched `save*.dmsync` paths.
/// - Device manifests also use stat polling to catch provider changes that emit no vnode event.
final class CloudDirectoryWatcher: @unchecked Sendable {
    static let defaultMaxWatchedFDs = 64
    static let defaultFallbackScanInterval: TimeInterval = 5.0

    struct Change: Sendable {
        let generation: UInt64
        let paths: Set<String>
    }

    private struct Entry {
        let source: DispatchSourceFileSystemObject
        let inode: UInt64
    }

    private struct Configuration: Sendable {
        let paths: [String]
        let manifestPaths: Set<String>
        let stopGeneration: UInt64
        let updateGeneration: UInt64
    }

    private struct PathFingerprint: Equatable {
        let exists: Bool
        let inode: UInt64
        let size: Int64
        let blocks: Int64
        let flags: UInt32
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    let maxWatchedFDs: Int
    let fallbackScanInterval: TimeInterval
    private let queue = DispatchQueue(label: "org.nxnative.switchsync.cloudwatcher", qos: .utility)
    private let lock = NSLock()
    private var entriesByPath: [String: Entry] = [:]
    private var uncoveredPaths: Set<String> = []
    private var knownInodes: [String: UInt64] = [:]
    private var fingerprints: [String: [String: PathFingerprint]] = [:]
    private var fallbackTimer: DispatchSourceTimer?
    private var configuration: Configuration?
    private var needsRetryAfterClose = false
    private var onChangeHandler: (@Sendable (Change) -> Void)?
    private var updateGeneration: UInt64 = 0
    private var stopGeneration: UInt64 = 0
    private var isStopped = false
    private var degraded = false
    private var openFDCountInternal = 0

    init(
        maxWatchedFDs: Int = defaultMaxWatchedFDs,
        fallbackScanInterval: TimeInterval = defaultFallbackScanInterval
    ) {
        self.maxWatchedFDs = max(1, maxWatchedFDs)
        self.fallbackScanInterval = max(0.02, fallbackScanInterval)
    }

    deinit {
        stop()
    }

    var watchedPathCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entriesByPath.count
    }

    var watchedPaths: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(entriesByPath.keys)
    }

    /// Exposes currently open (including pending-close) `O_EVTONLY` FD count for tests (CODE-11 + R2-08).
    var activeOpenFDCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return openFDCountInternal
    }

    var uncoveredPathCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return uncoveredPaths.count
    }

    var isDegradedToFallbackScan: Bool {
        lock.lock()
        defer { lock.unlock() }
        return degraded
    }

    /// Lifecycle generation bumped on every `stop()` so queued main-thread callbacks ignore stopped watchers (CODE-11).
    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return stopGeneration
    }

    private static func currentInode(atPath path: String) -> UInt64? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
    }

    private static func statFingerprint(atPath path: String) -> PathFingerprint {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return PathFingerprint(exists: false, inode: 0, size: 0, blocks: 0, flags: 0, mtimeSec: 0, mtimeNsec: 0)
        }
        return PathFingerprint(
            exists: true,
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            blocks: st.st_blocks,
            flags: st.st_flags,
            mtimeSec: Int(st.st_mtimespec.tv_sec),
            mtimeNsec: Int(st.st_mtimespec.tv_nsec)
        )
    }

    private static let deviceManifestFileNames: Set<String> = {
        let names = [SwitchSyncedDeviceManifest.cloudFileName, SwitchSyncedDeviceManifest.legacyCloudFileName]
        return Set(names + names.map { ".\($0).icloud" })
    }()

    /// Poll the path and its direct save archives and device manifests.
    private static func captureUncoveredSnapshot(for path: String) -> [String: PathFingerprint] {
        var snapshot: [String: PathFingerprint] = [path: statFingerprint(atPath: path)]
        var isDir: ObjCBool = false
        let fm = FileManager.default
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
           let names = try? fm.contentsOfDirectory(atPath: path) {
            for name in names where name.hasSuffix(".dmsync") || deviceManifestFileNames.contains(name) {
                let child = (path as NSString).appendingPathComponent(name)
                snapshot[child] = statFingerprint(atPath: child)
            }
        }
        return snapshot
    }

    /// Watch priority paths first, then use the remaining descriptor budget for game saves.
    func updateWatchedPaths(
        _ rawPaths: Set<String>,
        prioritizedPaths: [String] = [],
        synchronousForTesting: Bool = false,
        onChange: @escaping @Sendable (Change) -> Void
    ) {
        var seen: Set<String> = []
        let paths = (prioritizedPaths + rawPaths.sorted()).compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let path = URL(fileURLWithPath: trimmed).standardizedFileURL.path
            return seen.insert(path).inserted ? path : nil
        }

        let manifests = prioritizedPaths
            .map { URL(fileURLWithPath: $0.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL }
            .filter { Self.deviceManifestFileNames.contains($0.lastPathComponent) }
        lock.lock()
        isStopped = false
        onChangeHandler = onChange
        updateGeneration &+= 1
        let config = Configuration(paths: paths, manifestPaths: Set(manifests.map(\.path)),
                                   stopGeneration: stopGeneration, updateGeneration: updateGeneration)
        configuration = config
        needsRetryAfterClose = false
        lock.unlock()

        let work: @Sendable () -> Void = { [weak self] in self?.reconcile(config) }
        if synchronousForTesting {
            queue.sync(execute: work)
        } else {
            queue.async(execute: work)
        }
    }

    private func reconcile(_ config: Configuration) {
        var candidates: [(path: String, inode: UInt64)] = []
        var missing: Set<String> = []
        for path in config.paths {
            if let inode = Self.currentInode(atPath: path) {
                candidates.append((path, inode))
            } else {
                missing.insert(path)
            }
        }
        let allInodes = Dictionary(uniqueKeysWithValues: candidates.map { ($0.path, $0.inode) })
        let selected = candidates.prefix(maxWatchedFDs)
        let selectedByPath = Dictionary(uniqueKeysWithValues: selected.map { ($0.path, $0.inode) })
        var uncovered = Set(candidates.dropFirst(maxWatchedFDs).map(\.path))

        lock.lock()
        guard !isStopped, configuration?.updateGeneration == config.updateGeneration else {
            lock.unlock()
            return
        }

        knownInodes = allInodes
        for (path, entry) in Array(entriesByPath) where selectedByPath[path] != entry.inode {
            entriesByPath.removeValue(forKey: path)?.source.cancel()
        }

        needsRetryAfterClose = false
        for (path, inode) in selected where entriesByPath[path] == nil {
            // Cancelled dispatch sources still own their descriptors until the cancel handler runs.
            guard openFDCountInternal < maxWatchedFDs else {
                needsRetryAfterClose = true
                uncovered.insert(path)
                continue
            }
            guard let entry = startWatching(path: path, inode: inode, generation: config.stopGeneration) else {
                uncovered.insert(path)
                continue
            }
            entriesByPath[path] = entry
        }

        degraded = !uncovered.isEmpty
        if degraded { uncovered.formUnion(missing) }
        uncoveredPaths = uncovered
        let previousSnapshots = fingerprints
        lock.unlock()

        let polledPaths = uncovered.union(config.manifestPaths)
        if polledPaths.isEmpty {
            stopFallbackTimer()
            return
        }

        var snapshots: [String: [String: PathFingerprint]] = [:]
        for path in polledPaths {
            snapshots[path] = previousSnapshots[path] ?? Self.captureUncoveredSnapshot(for: path)
        }
        lock.lock()
        guard !isStopped, configuration?.updateGeneration == config.updateGeneration else {
            lock.unlock()
            return
        }
        fingerprints = snapshots
        lock.unlock()
        ensureFallbackTimerRunning(expectedStopGen: config.stopGeneration)
    }

    // The caller holds lock and runs on queue.
    private func startWatching(path: String, inode: UInt64, generation: UInt64) -> Entry? {
        let fd = open(path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        openFDCountInternal += 1
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .attrib, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let config = self.configuration
            let callback = config?.stopGeneration == generation ? self.onChangeHandler : nil
            let before = self.knownInodes
            self.lock.unlock()
            guard let callback, let config else { return }
            var changed: Set<String> = [path]
            if !path.hasSuffix(".dmsync") || Self.currentInode(atPath: path) != inode {
                self.reconcile(config)
                // A root event may be the first signal for a newly created game directory.
                self.lock.lock()
                let after = self.knownInodes
                self.lock.unlock()
                changed.formUnion(after.keys.filter { before[$0] != after[$0] })
            }
            callback(Change(generation: generation, paths: changed))
        }
        source.setCancelHandler { [weak self] in
            close(fd)
            guard let self else { return }
            self.lock.lock()
            self.openFDCountInternal -= 1
            let retry = self.needsRetryAfterClose ? self.configuration : nil
            self.lock.unlock()
            if let retry { self.reconcile(retry) }
        }
        source.resume()
        return Entry(source: source, inode: inode)
    }

    private func ensureFallbackTimerRunning(expectedStopGen: UInt64) {
        lock.lock()
        guard !isStopped, stopGeneration == expectedStopGen else {
            lock.unlock()
            return
        }
        if fallbackTimer != nil {
            lock.unlock()
            return
        }
        let interval = fallbackScanInterval
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let intervalNs = UInt64(max(0.02, interval) * 1_000_000_000)
        timer.schedule(
            deadline: .now() + .nanoseconds(Int(intervalNs)),
            repeating: .nanoseconds(Int(intervalNs)),
            leeway: .milliseconds(10)
        )
        timer.setEventHandler { [weak self] in
            self?.pollPaths(expectedStopGen: expectedStopGen)
        }
        fallbackTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func stopFallbackTimer() {
        lock.lock()
        let timer = fallbackTimer
        fallbackTimer = nil
        fingerprints.removeAll()
        lock.unlock()
        timer?.cancel()
    }

    /// Detect changes on uncovered paths and manifest files on the utility queue.
    private func pollPaths(expectedStopGen: UInt64) {
        lock.lock()
        guard !isStopped, let config = configuration, config.stopGeneration == expectedStopGen else {
            lock.unlock()
            return
        }
        let paths = uncoveredPaths.union(config.manifestPaths)
        let prev = fingerprints
        let callback = onChangeHandler
        lock.unlock()

        var changed: Set<String> = []
        var updated: [String: [String: PathFingerprint]] = [:]
        for path in paths {
            let snap = Self.captureUncoveredSnapshot(for: path)
            updated[path] = snap
            if let old = prev[path], old != snap {
                changed.insert(path)
            }
        }

        lock.lock()
        guard !isStopped, configuration?.updateGeneration == config.updateGeneration else {
            lock.unlock()
            return
        }
        fingerprints = updated
        lock.unlock()

        if !changed.isEmpty {
            let needsReconcile = changed.contains { path in
                let oldSnap = prev[path] ?? [:]
                let newSnap = updated[path] ?? [:]
                return oldSnap[path]?.inode != newSnap[path]?.inode || Set(oldSnap.keys) != Set(newSnap.keys)
            }
            if needsReconcile {
                lock.lock()
                let before = knownInodes
                lock.unlock()
                reconcile(config)
                lock.lock()
                let after = knownInodes
                lock.unlock()
                changed.formUnion(after.keys.filter { before[$0] != after[$0] })
            }
            callback?(Change(generation: expectedStopGen, paths: changed))
        }
    }

    func stop() {
        lock.lock()
        isStopped = true
        updateGeneration &+= 1
        stopGeneration &+= 1
        degraded = false
        uncoveredPaths.removeAll()
        knownInodes.removeAll()
        fingerprints.removeAll()
        configuration = nil
        needsRetryAfterClose = false
        onChangeHandler = nil
        let all = Array(entriesByPath.values)
        entriesByPath.removeAll()
        let timer = fallbackTimer
        fallbackTimer = nil
        lock.unlock()
        timer?.cancel()
        for entry in all {
            entry.source.cancel()
        }
    }
}
