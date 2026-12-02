import CoreServices
import Foundation

/// Watches configured library root directories via macOS FSEvents and invokes `onChange` after a debounce window.
/// Internal build, save, log, cache, and metadata directories are filtered out so active builds or gameplay never re-trigger scans.
package final class LibraryFolderWatcher {
    private static let ignoredDirectories: Set<String> = [
        "romfs", "extract", "node_modules", "xcode", "archive", "tools", "firmware",
        "venv", "shader", "msl", "pso", "bench", "harness", "runs",
        "save", "save_device", "log",
        ".nx2apple", ".nx2apple-library", ".git", ".fseventsd", ".spotlight-v100", ".trashes",
    ]
    private static let ignoredSuffixes = ["_build", "_survey", "-work", "-backups"]
    private static let maxRelativeDepth = 5

    private let debounce: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "org.nxnative.library-folder-watcher")
    private var stream: FSEventStreamRef?
    private var watchedPaths: [String] = []
    private var filterRoots: [String] = []
    private var pendingWork: DispatchWorkItem?

    private final class ContextBox {
        weak var watcher: LibraryFolderWatcher?
        init(_ watcher: LibraryFolderWatcher) { self.watcher = watcher }
    }

    package init(debounce: TimeInterval = 1.0, onChange: @escaping @Sendable () -> Void) {
        self.debounce = debounce
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    /// Updates the watched directory set, restarting the FSEvents stream only when the normalized root list changes.
    package func update(paths: [String]) {
        let normalized = Self.normalizedRoots(paths)
        queue.sync {
            guard normalized != watchedPaths else { return }
            stopLocked()
            watchedPaths = normalized
            filterRoots = Self.expandedFilterRoots(normalized)
            guard !normalized.isEmpty else { return }
            startLocked(paths: normalized)
        }
    }

    /// Stops any active FSEvents stream and cancels pending debounced callbacks.
    package func stop() {
        queue.sync {
            stopLocked()
            watchedPaths = []
            filterRoots = []
        }
    }

    /// Returns `true` when an FSEvents path belongs to an ignored build/cache/save/log/hidden location or exceeds scan depth.
    package static func shouldIgnoreEvent(path: String, underRoots roots: [String]) -> Bool {
        let normalizedPath = trimTrailingSlash((path as NSString).standardizingPath)
        let resolvedPath = trimTrailingSlash(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        let candidateRoots = expandedFilterRoots(roots)

        guard let relative = relativeComponents(for: normalizedPath, roots: candidateRoots)
            ?? relativeComponents(for: resolvedPath, roots: candidateRoots) else {
            return true
        }
        if relative.isEmpty { return false }
        if relative.count > maxRelativeDepth { return true }

        for component in relative {
            let lower = component.lowercased()
            if lower == ".ds_store" || lower.hasPrefix("._") { return true }
            if ignoredDirectories.contains(lower) { return true }
            if ignoredSuffixes.contains(where: { lower.hasSuffix($0) }) { return true }
        }
        return false
    }

    private func startLocked(paths: [String]) {
        let box = ContextBox(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passRetained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<ContextBox>.fromOpaque(ptr).retain()
                return UnsafeRawPointer(ptr)
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<ContextBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info,
                  let watcher = Unmanaged<ContextBox>.fromOpaque(info).takeUnretainedValue().watcher,
                  let cfArray = unsafeBitCast(eventPaths, to: CFArray?.self) else { return }
            var paths: [String] = []
            paths.reserveCapacity(numEvents)
            for index in 0..<numEvents {
                if let ptr = CFArrayGetValueAtIndex(cfArray, index) {
                    let str = unsafeBitCast(ptr, to: CFString.self) as String
                    paths.append(str)
                }
            }
            watcher.handleEvents(paths)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            flags
        ) else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    private func stopLocked() {
        pendingWork?.cancel()
        pendingWork = nil
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func handleEvents(_ paths: [String]) {
        guard !filterRoots.isEmpty else { return }
        let relevant = paths.contains { !Self.shouldIgnoreEvent(path: $0, underRoots: filterRoots) }
        guard relevant else { return }
        pendingWork?.cancel()
        let callback = onChange
        let work = DispatchWorkItem { callback() }
        pendingWork = work
        queue.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    private static func normalizedRoots(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in paths where !raw.isEmpty {
            let clean = trimTrailingSlash((raw as NSString).standardizingPath)
            if !clean.isEmpty && seen.insert(clean).inserted {
                out.append(clean)
            }
        }
        return out
    }

    private static func expandedFilterRoots(_ roots: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in roots where !raw.isEmpty {
            let std = trimTrailingSlash((raw as NSString).standardizingPath)
            let resolved = trimTrailingSlash(URL(fileURLWithPath: raw).resolvingSymlinksInPath().path)
            for candidate in [std, resolved] where !candidate.isEmpty && seen.insert(candidate).inserted {
                out.append(candidate)
            }
        }
        return out
    }

    private static func relativeComponents(for path: String, roots: [String]) -> [String]? {
        for root in roots {
            if path == root { return [] }
            let prefix = root == "/" ? "/" : root + "/"
            if path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                return rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            }
        }
        return nil
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }
}
