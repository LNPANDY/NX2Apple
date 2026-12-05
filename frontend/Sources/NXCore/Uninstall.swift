import Foundation

/// Uninstalling the launcher (NX Play's Uninstall): everything the app put outside its bundle, with the
/// player's games and keys left alone. What goes:
///
/// - the state folder `~/Library/Application Support/NS Port Builder/` (settings, the venv, library file)
/// - engine trees this launcher installed (`~/Library/Application Support/NX2Apple/engine/`). The shared app's folder beside
///   it (`NX2Apple/shell`, #427) stays: its frameworks cost a full rebuild, like the games they were built from.
/// - the project checkout the launcher itself cloned (`~/NX2Apple`, only when it is the launcher's own
///   download; a checkout the player made by hand is not touched)
/// - the launcher's settings (its UserDefaults domain)
///
/// What stays: the games folder and everything in it, the build output folder, `prod.keys`, Homebrew, and the
/// app itself, which goes to the Trash when the player confirms — never deleted. A folder that holds the games
/// folder or the build output folder stays as a whole.
package enum Uninstall {
    package struct Plan: Equatable {
        package var stateFolders: [String] = []
        package var checkouts: [String] = []
        /// The UserDefaults domain with the launcher's settings, nil when there is none to remove.
        package var defaultsDomain: String?
        /// Where the app lives now (goes to the Trash, not deleted): the copy it was started from, not a read-only
        /// translocated one (#873).
        package var app: String = AppUpdate.untranslocated(Bundle.main.bundleURL).path

        package init(stateFolders: [String] = [], checkouts: [String] = [], defaultsDomain: String? = nil,
                     app: String = AppUpdate.untranslocated(Bundle.main.bundleURL).path) {
            self.stateFolders = stateFolders; self.checkouts = checkouts; self.defaultsDomain = defaultsDomain; self.app = app
        }
    }

    /// The paths this install would remove, computed before anything is offered: the launcher's state
    /// folders that exist, and a checkout that is the launcher's own download (the clone destination
    /// `RepoStore.clone` uses) rather than one the player picked from anywhere on disk.
    /// `home` is passed in (NSHomeDirectory() at the call site): a computed home is not testable.
    nonisolated package static func plan(home: String, gamesFolder: String, outputFolder: String = "", checkouts: [String],
                                 defaultsDomain: String? = nil) -> Plan {
        let fm = FileManager.default
        var p = Plan(defaultsDomain: defaultsDomain)
        let kept = [gamesFolder, outputFolder].filter { !$0.isEmpty }
        let holdsPlayerFiles = { (folder: String) in kept.contains { contains(folder, $0) } }
        let state = home + "/Library/Application Support/NS Port Builder"
        if fm.fileExists(atPath: state), !holdsPlayerFiles(state) { p.stateFolders.append(state) }
        let engine = home + "/Library/Application Support/NX2Apple"
        if fm.fileExists(atPath: engine), !holdsPlayerFiles(engine) {
            // The shared app's folder stays. With it there, only the other entries go.
            if fm.fileExists(atPath: engine + "/shell") {
                for name in ((try? fm.contentsOfDirectory(atPath: engine)) ?? []).sorted() where name != "shell" { p.stateFolders.append(engine + "/" + name) }
            } else {
                p.stateFolders.append(engine)
            }
        }
        let own = home + "/NX2Apple"
        for checkout in checkouts where fm.fileExists(atPath: checkout) {
            // The launcher's own clone sits at ~/NX2Apple and is a git checkout with origin = this repo.
            // A folder the player picked from anywhere else stays: we cannot know what else lives there.
            guard checkout == own, !holdsPlayerFiles(checkout) else { continue }
            if let origin = gitOrigin(checkout), origin.contains("Lumysia/nx2apple-online") { p.checkouts.append(checkout) }
        }
        return p
    }

    /// Whether `path` is `folder` or lies inside it, after resolving symbolic links and `..`.
    nonisolated package static func contains(_ folder: String, _ path: String) -> Bool {
        let f = URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let p = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return p.count >= f.count && Array(p.prefix(f.count)) == f
    }

    nonisolated package static func gitOrigin(_ checkout: String, git: GitCheckout = SystemGitCheckout()) -> String? {
        guard git.binary != nil else { return nil }
        let r = git.run(checkout, ["remote", "get-url", "origin"])
        let url = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.ok && !url.isEmpty ? url : nil
    }

    /// Remove the plan's folders. The games folder and the app are never touched here. Returns what was
    /// removed and what failed (in use, permissions), so the confirmation can say so honestly.
    nonisolated package static func run(_ plan: Plan, movingAppToTrash: Bool = true) -> (removed: [String], failures: [String]) {
        let fm = FileManager.default
        var removed: [String] = [], failures: [String] = []
        for folder in plan.stateFolders + plan.checkouts {
            do { try fm.removeItem(atPath: folder); removed.append(folder) }
            catch { failures.append(folder + ": " + error.localizedDescription) }
        }
        if let domain = plan.defaultsDomain {
            UserDefaults.standard.removePersistentDomain(forName: domain)
            UserDefaults.standard.synchronize()
        }
        if movingAppToTrash, plan.app.hasSuffix(".app"), plan.app.contains("/Applications/") {
            if !fm.fileExists(atPath: plan.app) { failures.append(plan.app + ": not found") }
            else if !trash(plan.app) { failures.append(plan.app + ": could not move to the Trash") }
        }
        return (removed, failures)
    }

    /// To the Trash, like the Finder's delete: recoverable, never `removeItem`.
    nonisolated package static func trash(_ path: String) -> Bool {
        var url: NSURL?
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &url)
            return true
        } catch { return false }
    }
}
