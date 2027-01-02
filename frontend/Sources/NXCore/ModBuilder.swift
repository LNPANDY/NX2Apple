import Darwin
import Foundation

package protocol ModBuilding {
    func build(_ recipe: ModRecipe, game: ModGame, python: String) async throws
}

package struct ModBuilder: ModBuilding {
    private let runner: ProcessRunner

    package init(runner: ProcessRunner) { self.runner = runner }

    package func build(_ recipe: ModRecipe, game: ModGame, python: String) async throws {
        let fm = FileManager.default
        guard python.hasPrefix("/"), fm.isExecutableFile(atPath: python) else { throw ModBuildError.python }
        let folder = recipe.folder
        let mod = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard mod >= 0 else { throw ModBuildError.recipe }
        defer { close(mod) }
        var st = stat()
        guard fstatat(mod, "romfs", &st, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw ModBuildError.publish }

        // A private sibling on the destination volume lets us commit with one exclusive rename. Nothing is
        // extracted into the mod, including while it is being scanned, synced or run by the player.
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        let stage = ModRecipe.physical(scratch.resolvingSymlinksInPath())
        defer { try? fm.removeItem(at: stage) }
        let input = stage.appendingPathComponent("game"), out = stage.appendingPathComponent("out")
        try fm.createDirectory(at: input, withIntermediateDirectories: false)
        try fm.createDirectory(at: out, withIntermediateDirectories: false)
        do {
            let file = try game.image()
            defer { try? file.close() }
            guard let index = RomFSImageIndex(file), index.entry(0)?.type == 0 else { throw ModBuildError.image }
            try index.extract(recipe.needs, from: file, to: input)
        }
        try Task.checkCancellation()
        guard try ModRecipe(folder: folder) == recipe else { throw ModBuildError.changed }
        let launch = Self.command(recipe, python: python, input: input, out: out)
        try await run(launch)
        try Task.checkCancellation()
        guard try Self.validOutput(out) else { throw ModBuildError.output }
        try Task.checkCancellation()
        guard renameatx_np(AT_FDCWD, out.path, mod, "romfs", UInt32(RENAME_EXCL)) == 0 else { throw ModBuildError.publish }
    }

    /// Never follow a link while checking the result. Reject special files, hard links and empty overlays.
    static func validOutput(_ root: URL) throws -> Bool {
        var directories = [root], found = false
        while let parent = directories.popLast() {
            var st = stat()
            guard lstat(parent.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
            for child in try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                guard lstat(child.path, &st) == 0 else { return false }
                switch st.st_mode & S_IFMT {
                case S_IFDIR: directories.append(child)
                case S_IFREG:
                    guard st.st_nlink == 1 else { return false }
                    if !child.lastPathComponent.hasPrefix(".") { found = true }
                default: return false
                }
            }
        }
        return found
    }

    // Fail closed if macOS cannot apply the profile. Parameters are data, never interpolated into policy text.
    // A framework Python re-execs its Python.app binary. Neither interpreter may fork or use the network.
    private static let profile = """
    (version 1)
    (deny default)
    (allow process-exec (literal (param "PYTHON"))
        (literal (string-append (param "BASE") "/Resources/Python.app/Contents/MacOS/Python")))
    (allow sysctl-read file-read-metadata)
    (allow file-read* file-map-executable
        (literal "/") (subpath "/System/Library") (subpath "/usr/lib")
        (subpath "/opt/homebrew/Cellar") (subpath "/usr/local/Cellar")
        (literal "/dev/null") (literal "/dev/urandom") (literal "/dev/random")
        (subpath (param "BASE"))
        (subpath (string-append (param "VENV") "/lib"))
        (literal (string-append (param "VENV") "/pyvenv.cfg")))
    (allow file-read* (subpath (param "MOD")) (subpath (param "GAME")))
    (allow file-read* file-write* (subpath (param "OUT")))
    """

    private static func command(_ recipe: ModRecipe, python: String, input: URL, out: URL) -> ProcessLaunch {
        let py = URL(fileURLWithPath: python), resolved = ModRecipe.physical(py.resolvingSymlinksInPath())
        let base = resolved.deletingLastPathComponent().deletingLastPathComponent()
        let venv = ModRecipe.physical(py.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath())
        let mod = recipe.folder.path
        // ProcessGroups starts a Python helper before sandbox-exec. Only enter the mod folder inside the
        // sandbox, after interpreter startup, so even a sitecustomize.py beside the recipe is untrusted.
        let start = """
        import os, runpy, sys
        os.chdir(sys.argv.pop(1))
        sys.argv.pop(0)
        sys.path.insert(0, os.path.dirname(sys.argv[0]))
        runpy.run_path(sys.argv[0], run_name="__main__")
        """
        let args = recipe.build.map { $0 == "{game}" ? input.path : ($0 == "{out}" ? out.path : $0) }
        var launch = ProcessLaunch(executable: "/usr/bin/sandbox-exec",
            arguments: ["-D", "PYTHON=" + resolved.path, "-D", "BASE=" + base.path, "-D", "VENV=" + venv.path,
                        "-D", "MOD=" + mod, "-D", "GAME=" + input.path, "-D", "OUT=" + out.path,
                        "-p", profile, python, "-I", "-B", "-c", start, mod] + args,
            environment: ["PATH": "/usr/bin:/bin", "PYTHONNOUSERSITE": "1", "PYTHONDONTWRITEBYTECODE": "1"],
            directory: input.deletingLastPathComponent().path, groupPython: python)
        launch.nullInput = true
        return launch
    }

    private func run(_ launch: ProcessLaunch) async throws {
        let process = RecipeProcess()
        let status: Int32 = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                do {
                    let child = try runner.start(launch, onOutput: { process.record($0) }, onExit: {
                        continuation.resume(returning: $0)
                    })
                    process.started(child)
                } catch { continuation.resume(throwing: error) }
            }
        } onCancel: { process.cancel() }
        try Task.checkCancellation()
        if status != 0 { throw ModBuildError.failed(status, process.lastLine) }
    }
}

/// Cancellation can arrive before start returns. Wait for actual exit before cleaning up, even on Stop.
private final class RecipeProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var child: RunningProcess?
    private var cancelled = false
    private var tail = Data()

    func started(_ process: RunningProcess) {
        lock.lock(); defer { lock.unlock() }
        child = process
        if cancelled { stop() }
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        stop()
    }

    private func stop() {
        // Fork is denied by the profile. Kill the leader even if cancellation beat setpgid.
        if let child, child.isRunning, child.processIdentifier > 1 { kill(child.processIdentifier, SIGKILL) }
    }

    func record(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        tail = (tail + data.suffix(4096)).suffix(4096)
    }

    var lastLine: String {
        lock.lock(); defer { lock.unlock() }
        let text = String(decoding: tail, as: UTF8.self)
        return String((text.split(whereSeparator: \.isNewline).last ?? "").prefix(300))
    }
}
