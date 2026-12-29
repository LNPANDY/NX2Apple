import Foundation

/// A game's Mac app as the library reads it: its title ID, its bundle name and its names by language (`DMTitleNames`).
package struct MacGameBundle {
    package let titleID: String
    package let name: String
    package let version: String?
    package let shaderChain: String?
    let displayName: String?
    package var titleNames: [String: String] = [:]
    package var upstream: EngineUpstreamKind = .nxnative

    package enum Invalid: LocalizedError {
        case notGame, missingData
        package var errorDescription: String? {
            L10n.string(self == .missingData ? "ios.ui.missingDataChip" : "library.notGame", Lang.initial())
        }
    }

    private struct CachedEntry {
        let plistInode: UInt64
        let plistSize: UInt64
        let plistModified: TimeInterval
        let executable: String
        let titleID: String
        let displayName: String?
        let version: String?
        let shaderChain: String?
        let requiresRomFS: Bool
        let titleNames: [String: String]
        let upstream: EngineUpstreamKind
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: CachedEntry] = [:]

    private static func isHexTitleID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard raw.range(of: "^[0-9A-Fa-f]{16}$", options: .regularExpression) != nil else { return nil }
        return raw.uppercased()
    }

    private static func hasRequiredBinaries(in bundleURL: URL, executable: String, upstream: EngineUpstreamKind, fm: FileManager) -> Bool {
        guard fm.isExecutableFile(atPath: bundleURL.appendingPathComponent("Contents/MacOS/" + executable).path) else {
            return false
        }
        switch upstream {
        case .nxnative, .kidWithSword, .noLagKart:
            return fm.isExecutableFile(atPath: bundleURL.appendingPathComponent("Contents/MacOS/dmhost").path)
        case .macNativeGames:
            return true
        case .nxkit:
            return executable == NxkitBuilder.hostName && fm.fileExists(atPath: bundleURL.appendingPathComponent("Contents/Resources/nxkit").path)
        case .s2arm:
            if executable == "s2arm-host" {
                return fm.fileExists(atPath: bundleURL.appendingPathComponent("Contents/MacOS/libs2a_vaguard.dylib").path)
            }
            return true
        }
    }

    package static func read(_ url: URL) throws -> MacGameBundle {
        guard url.pathExtension.lowercased() == "app" else { throw Invalid.notGame }
        let bundleURL = url.standardizedFileURL
        let bundleKey = bundleURL.path
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        let fm = FileManager.default
        guard let attr = try? fm.attributesOfItem(atPath: plistURL.path),
              let plistSize = attr[.size] as? UInt64,
              let plistModified = (attr[.modificationDate] as? Date)?.timeIntervalSince1970 else {
            removeCached(bundleKey)
            throw Invalid.notGame
        }
        let plistInode = attr[.systemFileNumber] as? UInt64 ?? 0
        if let entry = cached(bundleKey),
           entry.plistInode == plistInode,
           entry.plistSize == plistSize,
           entry.plistModified == plistModified {
            guard hasRequiredBinaries(in: bundleURL, executable: entry.executable, upstream: entry.upstream, fm: fm) else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            guard requiredDataExists(in: bundleURL, required: entry.requiresRomFS) else {
                removeCached(bundleKey)
                throw Invalid.missingData
            }
            return MacGameBundle(titleID: entry.titleID, name: entry.displayName ?? url.deletingPathExtension().lastPathComponent,
                                 version: entry.version, shaderChain: entry.shaderChain, displayName: entry.displayName,
                                 titleNames: entry.titleNames, upstream: entry.upstream)
        }
        LauncherWork.count(.infoPlistRead)
        guard let data = try? Data(contentsOf: plistURL),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            removeCached(bundleKey)
            throw Invalid.notGame
        }

        if let pkgType = info["CFBundlePackageType"] as? String, pkgType != "APPL" {
            removeCached(bundleKey)
            throw Invalid.notGame
        }

        let rawExplicit = (info["DMUpstream"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let explicitUpstream = (rawExplicit?.isEmpty == false) ? rawExplicit : nil
        if let explicitUpstream {
            guard EngineUpstreamKind(rawValue: explicitUpstream) != nil else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
        }

        let bundleID = (info["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        let upstream: EngineUpstreamKind
        let upperID: String
        if explicitUpstream == "macnativegames" || (explicitUpstream == nil && (EngineUpstream.macNativeGamesBundleTitleIDs[bundleID] != nil || bundleID.hasPrefix("org.macnativegames."))) {
            if bundleID.contains(".shaders.") || bundleID.contains(".data.") || bundleID == "org.macnativegames.launcher" {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            guard let resolvedID = isHexTitleID(info["DMTitleID"] as? String)
                    ?? isHexTitleID(info["MNGTitleID"] as? String)
                    ?? EngineUpstream.macNativeGamesBundleTitleIDs[bundleID] else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            upstream = .macNativeGames
            upperID = resolvedID
        } else if explicitUpstream == "s2arm" || (explicitUpstream == nil && (bundleID == "org.s2arm.macos.game" || bundleID.hasPrefix("org.s2arm."))) {
            guard let resolvedID = isHexTitleID(info["DMTitleID"] as? String)
                    ?? isHexTitleID(info["S2ATitleID"] as? String) else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            upstream = .s2arm
            upperID = resolvedID
        } else if explicitUpstream == "nxkit" || (explicitUpstream == nil && (bundleID.hasPrefix("org.nxkit.game.") || (info["CFBundleExecutable"] as? String) == NxkitBuilder.hostName)) {
            // nxkit's Info.plist has no DM keys: the title ID is the 16 hex digits at the end of `org.nxkit.game.<id>`
            let suffix = bundleID.hasPrefix("org.nxkit.game.") ? String(bundleID.dropFirst("org.nxkit.game.".count)) : nil
            guard let resolvedID = isHexTitleID(info["DMTitleID"] as? String) ?? isHexTitleID(suffix) else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            upstream = .nxkit
            upperID = resolvedID
        } else if explicitUpstream == EngineUpstreamKind.kidWithSword.rawValue {
            guard let resolvedID = isHexTitleID(info["DMTitleID"] as? String) else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            upstream = .kidWithSword
            upperID = resolvedID
        } else if explicitUpstream == EngineUpstreamKind.noLagKart.rawValue {
            guard let resolvedID = isHexTitleID(info["DMTitleID"] as? String) else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            upstream = .noLagKart
            upperID = resolvedID
        } else {
            guard let resolvedID = isHexTitleID(info["DMTitleID"] as? String) else {
                removeCached(bundleKey)
                throw Invalid.notGame
            }
            let bundleFallback: EngineUpstreamKind?
            if bundleID == "org.nxnative.\(resolvedID.lowercased()).\(EngineUpstreamKind.kidWithSword.rawValue)" {
                bundleFallback = .kidWithSword
            } else if bundleID == "org.nxnative.\(resolvedID.lowercased()).\(EngineUpstreamKind.noLagKart.rawValue)" {
                bundleFallback = .noLagKart
            } else {
                bundleFallback = nil
            }
            upstream = BuiltUpstreamRegistry.lookup(
                appPath: bundleKey,
                titleID: resolvedID,
                plistSize: plistSize,
                plistModified: plistModified
            ) ?? bundleFallback ?? .nxnative
            upperID = resolvedID
        }

        guard let executable = info["CFBundleExecutable"] as? String,
              !executable.isEmpty, executable != ".", executable != "..", !executable.contains("/"),
              hasRequiredBinaries(in: bundleURL, executable: executable, upstream: upstream, fm: fm) else {
            removeCached(bundleKey)
            throw Invalid.notGame
        }

        let title = [info["CFBundleDisplayName"], info["CFBundleName"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let ver = displayVersion(info)
        let chain = info["DMChain"] as? String
        let names = GameTitleNames.read(info)
        let requiresRomFS = info["DMRomfsMarker"] != nil
        guard requiredDataExists(in: bundleURL, required: requiresRomFS) else { throw Invalid.missingData }
        storeCached(CachedEntry(plistInode: plistInode, plistSize: plistSize, plistModified: plistModified,
                                executable: executable, titleID: upperID, displayName: title, version: ver,
                                shaderChain: chain, requiresRomFS: requiresRomFS, titleNames: names, upstream: upstream), for: bundleKey)
        return MacGameBundle(titleID: upperID, name: title ?? url.deletingPathExtension().lastPathComponent,
                             version: ver, shaderChain: chain, displayName: title,
                             titleNames: names, upstream: upstream)
    }

    /// Current packages declare DMRomfsMarker and ship a RomFS image or tree. Older bundles keep their existing contract.
    private static func requiredDataExists(in app: URL, required: Bool) -> Bool {
        guard required else { return true }
        let path = app.path
        return romfsImagePath(inApp: path) != nil || romfsDirectoryPath(inApp: path) != nil
    }

    // MARK: - Bundle asset path resolution (nested .bundle with legacy Contents/Resources fallback)

    /// Ordered candidates for a Mac app bundle's primary `romfs.img` (`GameData.bundle` first, legacy `Contents/Resources` second).
    package nonisolated static func romfsImageCandidates(inApp appPath: String) -> [String] {
        guard !appPath.isEmpty else { return [] }
        let base = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        return [
            base + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img",
            base + "/Contents/Resources/romfs.img",
        ]
    }

    /// Resolves the existing `romfs.img` file inside a Mac `.app` bundle, checking `GameData.bundle` first and falling back to `Contents/Resources`.
    package nonisolated static func romfsImagePath(inApp appPath: String, fm: FileManager = .default) -> String? {
        for candidate in romfsImageCandidates(inApp: appPath) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    /// Ordered candidates for a Mac app bundle's extracted `romfs` directory (`GameData.bundle` first, legacy `Contents/Resources` second).
    package nonisolated static func romfsDirectoryCandidates(inApp appPath: String) -> [String] {
        guard !appPath.isEmpty else { return [] }
        let base = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        return [
            base + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs",
            base + "/Contents/Resources/romfs",
        ]
    }

    /// Resolves the existing `romfs` directory inside a Mac `.app` bundle.
    package nonisolated static func romfsDirectoryPath(inApp appPath: String, fm: FileManager = .default) -> String? {
        for candidate in romfsDirectoryCandidates(inApp: appPath) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    /// Resolves the `.id` sidecar for a RomFS image inside a Mac `.app` bundle: sibling `<imagePath>.id` first, then `Contents/Resources/romfs.img.id`.
    package nonisolated static func romfsIdentityPath(
        forImage imagePath: String,
        inApp appPath: String? = nil,
        fm: FileManager = .default
    ) -> String? {
        guard !imagePath.isEmpty else { return nil }
        var isDir: ObjCBool = false
        let sibling = imagePath + ".id"
        if fm.fileExists(atPath: sibling, isDirectory: &isDir), !isDir.boolValue {
            return sibling
        }
        // `RomFS.defaults.img` may share its stock sibling's `RomFS.img.id` sidecar in the same directory.
        let fileName = (imagePath as NSString).lastPathComponent
        if fileName.caseInsensitiveCompare("RomFS.defaults.img") == .orderedSame {
            let dir = (imagePath as NSString).deletingLastPathComponent
            if !dir.isEmpty {
                let stockSidecar = (dir as NSString).appendingPathComponent("RomFS.img.id")
                let stockURL = URL(fileURLWithPath: stockSidecar)
                let isSymlink = (try? stockURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                if !isSymlink, fm.fileExists(atPath: stockSidecar, isDirectory: &isDir), !isDir.boolValue {
                    let resolvedDir = URL(fileURLWithPath: dir).resolvingSymlinksInPath().standardizedFileURL.path
                    let resolvedSidecar = stockURL.resolvingSymlinksInPath().standardizedFileURL.path
                    if (resolvedSidecar as NSString).deletingLastPathComponent == resolvedDir {
                        return stockSidecar
                    }
                }
            }
        }
        let resolvedApp: String?
        if let appPath, !appPath.isEmpty {
            resolvedApp = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        } else if let range = imagePath.range(of: "/Contents/PlugIns/GameData.bundle/Contents/Resources/") {
            resolvedApp = String(imagePath[..<range.lowerBound])
        } else {
            resolvedApp = nil
        }
        if let resolvedApp {
            let bundleSidecar = resolvedApp + "/Contents/Resources/romfs.img.id"
            if fm.fileExists(atPath: bundleSidecar, isDirectory: &isDir), !isDir.boolValue {
                return bundleSidecar
            }
        }
        return nil
    }

    /// Resolves `msl` directory inside a Mac `.app` bundle (`ShaderLibraries.bundle` first, legacy `Contents/Resources/msl` second).
    package nonisolated static func mslDirectoryPath(inApp appPath: String, fm: FileManager = .default) -> String? {
        resolveBundleDirectory(
            inApp: appPath,
            nestedRelative: "Contents/PlugIns/ShaderLibraries.bundle/Contents/Resources/msl",
            legacyRelative: "Contents/Resources/msl",
            fm: fm
        )
    }

    /// Resolves `aoc` directory inside a Mac `.app` bundle (`AddOnContent.bundle` first, legacy `Contents/Resources/aoc` second).
    package nonisolated static func aocDirectoryPath(inApp appPath: String, fm: FileManager = .default) -> String? {
        resolveBundleDirectory(
            inApp: appPath,
            nestedRelative: "Contents/PlugIns/AddOnContent.bundle/Contents/Resources/aoc",
            legacyRelative: "Contents/Resources/aoc",
            fm: fm
        )
    }

    /// Resolves `pso` directory inside a Mac `.app` bundle (`PipelineArchive.bundle` first, legacy `Contents/Resources/pso` second).
    package nonisolated static func psoDirectoryPath(inApp appPath: String, fm: FileManager = .default) -> String? {
        resolveBundleDirectory(
            inApp: appPath,
            nestedRelative: "Contents/PlugIns/PipelineArchive.bundle/Contents/Resources/pso",
            legacyRelative: "Contents/Resources/pso",
            fm: fm
        )
    }

    /// Resolves sub-program RomFS (`romfs.img` or `romfs`) inside a Mac `.app` bundle (`GameData<N>.bundle/Contents/Resources/p<N>` first, legacy `Contents/Resources/p<N>` second).
    package nonisolated static func subprogramRomfsPath(
        inApp appPath: String,
        index: Int,
        fm: FileManager = .default
    ) -> String? {
        guard !appPath.isEmpty, index >= 0 else { return nil }
        let base = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        let fileCandidates = [
            base + "/Contents/PlugIns/GameData\(index).bundle/Contents/Resources/p\(index)/romfs.img",
            base + "/Contents/Resources/p\(index)/romfs.img",
        ]
        for candidate in fileCandidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return resolveBundleDirectory(
            inApp: appPath,
            nestedRelative: "Contents/PlugIns/GameData\(index).bundle/Contents/Resources/p\(index)/romfs",
            legacyRelative: "Contents/Resources/p\(index)/romfs",
            fm: fm
        )
    }

    private nonisolated static func resolveBundleDirectory(
        inApp appPath: String,
        nestedRelative: String,
        legacyRelative: String,
        fm: FileManager
    ) -> String? {
        guard !appPath.isEmpty else { return nil }
        let base = appPath.hasSuffix("/") ? String(appPath.dropLast()) : appPath
        for rel in [nestedRelative, legacyRelative] {
            let candidate = base + "/" + rel
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    private static func cached(_ key: String) -> CachedEntry? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cache[key]
    }

    private static func storeCached(_ entry: CachedEntry, for key: String) {
        cacheLock.lock()
        if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
        cache[key] = entry
        cacheLock.unlock()
    }

    private static func removeCached(_ key: String) {
        cacheLock.lock()
        cache.removeValue(forKey: key)
        cacheLock.unlock()
    }

    package static func invalidateCache(forApp path: String) {
        guard !path.isEmpty else { return }
        removeCached(URL(fileURLWithPath: path).standardizedFileURL.path)
    }

    /// The version of the package the app was packed with. A Mac app packed with DMPackageVersion states it in DMDisplayVersion, else
    /// (an update packed from a dump or a NUP without control data) only as the packed version, whose CFBundleShortVersionString is 1.0
    /// and not what runs (#953). The base game packed without a display version (v0) states none. An older app states it in
    /// CFBundleShortVersionString. Unknown stays nil: it is never guessed from the base game or from CFBundleVersion.
    static func displayVersion(_ info: [String: Any]) -> String? {
        let trimmed = { (key: String) in ((info[key] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let package = trimmed("DMPackageVersion")
        let version: String
        if !package.isEmpty {
            let display = trimmed("DMDisplayVersion")
            version = !display.isEmpty ? display : package == "v0" ? "" : package
        } else {
            version = trimmed("CFBundleShortVersionString")
        }
        return version.isEmpty ? nil : version
    }
}
