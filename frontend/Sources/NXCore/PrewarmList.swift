import Foundation

/// The external Mac launcher's documented pre-game operation (docs/frontends.md). This settles
/// a community list. Compilation and any memory or time budget are owned by the running host.
package struct PrewarmList: Equatable, Sendable {
    package enum Outcome: Equatable {
        case updated(Int), reused(Int), notFound, unavailable, failed

        package init(_ result: ProcessResult) {
            struct Reply: Decodable { var result: String; var pipelines: Int? }
            guard result.started, !result.timedOut,
                  let reply = try? JSONDecoder().decode(Reply.self, from: Data(result.out.utf8)) else {
                self = .failed
                return
            }
            switch (result.status, reply.result, reply.pipelines) {
            case (0, "updated", let n?) where n >= 0: self = .updated(n)
            case (0, "up_to_date", let n?) where n >= 0: self = .reused(n)
            case (0, "not_found", _): self = .notFound
            case (2, "unavailable", _): self = .unavailable
            default: self = .failed
            }
        }

        package var settled: Bool {
            switch self {
            case .updated, .reused, .notFound: return true
            case .unavailable, .failed: return false
            }
        }
    }

    package let app: URL
    private let save: URL

    /// An old launcher ignores --update-prewarm and starts gameplay. Check the command marker
    /// and PrewarmManifestUpdate.available, including single-program NVN resources, before execution.
    package init?(app: URL, save: URL) {
        guard let bundle = try? MacGameBundle.read(app), bundle.upstream == .nxnative,
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleExecutable"] as? String == "nxnative", info["DMTitleID"] as? String == bundle.titleID,
              (info["DMLauncherCommands"] as? [String])?.contains("update-prewarm") == true else { return nil }
        let fm = FileManager.default
        func exists(_ path: String) -> Bool { fm.fileExists(atPath: app.appendingPathComponent("Contents/" + path).path) }
        let dirs = ["PlugIns/ShaderLibraries.bundle/Contents/Resources/msl", "Resources/msl"]
        guard !exists("Resources/dm/programs.txt"), !exists("Resources/dm/programs.tsv"),
              exists("Resources/dm/c1_full.tsv") || dirs.contains(where: { dir in
                  let files = try? fm.contentsOfDirectory(atPath: app.appendingPathComponent("Contents/" + dir).path)
                  return files?.contains(where: { $0.hasPrefix("b-") }) == true
              }) else { return nil }
        self.app = app
        self.save = save
    }

    package func update(runner: ProcessRunner = SystemProcessRunner()) -> Outcome {
        guard Self(app: app, save: save) == self else { return .unavailable }
        let command = ProcessLaunch(executable: app.appendingPathComponent("Contents/MacOS/nxnative").path,
                                    arguments: ["--update-prewarm"],
                                    environment: ["HOME": NSHomeDirectory(), "DM_SAVE": save.path], timeout: 90)
        return Outcome(runner.capture(command))
    }

    /// Counts of recorded rows, not unique or compiled pipelines. Mesh (M) isn't native coverage.
    /// Ignore other record types and omit counts for unreadable or oversized lists.
    package struct Recorded: Equatable, Sendable {
        package var compute = 0
        package var render = 0
        package init?(_ file: URL) {
            guard let meta = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
                  meta.isRegularFile == true, meta.isSymbolicLink != true, let size = meta.fileSize, size <= 32 * 1024 * 1024,
                  let data = try? Data(contentsOf: file), data.count == size else { return nil }
            // Keep only one row in memory, even for a file with millions of short lines.
            var rest = data[...]
            while !rest.isEmpty {
                let end = rest.firstIndex(of: 10) ?? rest.endIndex
                let line = rest[..<end]
                rest = rest[end...].dropFirst()
                guard line.count > 2, line[line.startIndex + 1] == 9 else { continue }
                switch line.first {
                case 67: compute += 1  // C
                case 82: render += 1   // R
                default: break
                }
            }
        }
    }

    package func recorded() -> Recorded? {
        Recorded(save.deletingLastPathComponent().appendingPathComponent("pso_user.tsv"))
    }
}

/// Confirmation is a fresh press followed by release. A second held device blocks the handoff.
/// Return auto-repeat, an old release or a cancelled run cannot confirm a new preparation.
package struct LaunchConfirmation {
    package enum Button: Hashable { case pad, keyboard }
    private var held = Set<Button>()
    private var armed = false
    private var pressed: Button?
    package init() {}
    package mutating func ready() { armed = true; pressed = nil }
    package mutating func cancel() { armed = false; pressed = nil }
    package mutating func change(_ button: Button, down: Bool) -> Bool {
        if down {
            if armed && held.isEmpty { pressed = button }
            held.insert(button)
            return false
        }
        guard held.remove(button) != nil, pressed == button else { return false }
        pressed = nil
        return click()
    }
    package mutating func click() -> Bool {
        guard armed, held.isEmpty else { return false }
        cancel()
        return true
    }
}
