import Foundation

/// Languages a game's RomFS offers when the game was built without `control.nacp` (a dump folder or a NUP without control data,
/// LNPANDY/NX2Apple#668, seedds/nxnative#1208). Nintendo's first-party titles list their compiled region-language packs in
/// `System/RegionLangMask.txt` and ship one archive per pack under `Mals/<Tag>.Product.*`.
package enum RomFSLanguages {
    /// Horizon's 16 language codes and English labels in the order `dm/tools/nacp.py` (`LANGUAGES`) writes them.
    package static let table: [(code: String, label: String)] = [
        ("en-US", "American English"),
        ("en-GB", "British English"),
        ("ja", "Japanese"),
        ("fr", "French"),
        ("de", "German"),
        ("es-419", "Latin American Spanish"),
        ("es", "Spanish"),
        ("it", "Italian"),
        ("nl", "Dutch"),
        ("fr-CA", "Canadian French"),
        ("pt", "Portuguese"),
        ("ru", "Russian"),
        ("ko", "Korean"),
        ("zh-Hant", "Traditional Chinese"),
        ("zh-Hans", "Simplified Chinese"),
        ("pt-BR", "Brazilian Portuguese")
    ]

    /// Nintendo region-language tags (`System/RegionLangMask.txt`, `Mals/<Tag>.Product.*`) to Horizon language codes.
    package static let regionTags: [String: String] = [
        "USen": "en-US", "EUen": "en-GB", "JPja": "ja", "EUfr": "fr",
        "EUde": "de", "USes": "es-419", "EUes": "es", "EUit": "it",
        "EUnl": "nl", "USfr": "fr-CA", "EUpt": "pt", "EUru": "ru",
        "KRko": "ko", "TWzh": "zh-Hant", "CNzh": "zh-Hans", "USpt": "pt-BR"
    ]

    /// `[code, label]` pairs in `table` order for a set of Nintendo region-language tags.
    package static func options(forTags tags: some Sequence<String>) -> [[String]] {
        let codes = Set(tags.compactMap { regionTags[$0] })
        return table.filter { codes.contains($0.code) }.map { [$0.code, $0.label] }
    }

    /// Reads the `[code, label]` pairs from a RomFS image (`romfs.img` or a custom `<game>.img`), a RomFS tree (`romfs/`), a folder
    /// holding either, or a `.app` bundle (`Contents/Resources/romfs.img` or `Contents/Resources/romfs`). Empty when fewer than two
    /// languages are found.
    package static func options(in path: String, fm: FileManager = .default) -> [[String]] {
        guard !path.isEmpty else { return [] }
        for candidate in candidates(for: path) {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &isDir) else { continue }
            let found = isDir.boolValue ? fromDirectory(candidate, fm: fm) : cachedFromImage(candidate, fm: fm)
            if found.count > 1 { return found }
        }
        var pathIsDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &pathIsDir), pathIsDir.boolValue {
            for image in directCustomImages(in: path, fm: fm) {
                let found = cachedFromImage(image, fm: fm)
                if found.count > 1 { return found }
            }
        }
        return []
    }

    /// The default language code for a Mac `.app`: its `DMLanguage` from `Contents/Info.plist` when the game offers it, else
    /// `en-US` when offered, else the first offered language.
    package static func defaultLanguage(forApp app: String, options: [[String]]) -> String {
        let codes = Set(options.compactMap(\.first))
        if let plist = NSDictionary(contentsOfFile: app + "/Contents/Info.plist"),
           let lang = plist["DMLanguage"] as? String, codes.contains(lang) {
            return lang
        }
        if codes.contains("en-US") { return "en-US" }
        return options.first?.first ?? "en-US"
    }

    /// Whether a `DM_LANG` row is the all-languages row `dm/games/settings.py` writes for a game with no language list (no control
    /// data: a dump or a NUP, seedds/nxnative aafe01d): every language of `table`, and a note that some of them may not be in the
    /// game. A game that really supports all of them has no note, so it is not taken for this row.
    package static func isFallbackRow(options: [[String]]?, note: String) -> Bool {
        guard !note.isEmpty, let codes = options?.compactMap(\.first) else { return false }
        return Set(table.map(\.code)).isSubset(of: codes)   // a superset: the engine may add languages to its table later
    }

    /// The fallback row's options cut to the languages the RomFS offers, in the row's own order and labels. An option goes only when its
    /// code is one the RomFS tags can name (`table`) and the RomFS lacks it: a code this launcher does not know, a language the engine adds
    /// later, stays. Nil when the RomFS names fewer than two languages, or the row's default (the packed language, which the app starts
    /// with when nothing is chosen) would go: the row then stays as it is.
    package static func narrowed(_ options: [[String]], default def: String, to romfs: [[String]]) -> [[String]]? {
        let offered = Set(romfs.compactMap(\.first)), known = Set(table.map(\.code))
        guard offered.count > 1 else { return nil }
        let kept = options.filter { o in o.first.map { !known.contains($0) || offered.contains($0) } ?? false }
        return kept.count > 1 && kept.contains { $0.first == def } ? kept : nil
    }

    /// Makes `launcher.json` at `launcherPath` offer the game's real languages, from `romfs`: adds a `DM_LANG` row when the file has
    /// none, and narrows the all-languages row of a game with no language list. Used after packing a game's RomFS archive, so a newly
    /// built iOS framework is right before the Mac launcher and the shell read it. False when nothing changed.
    @discardableResult
    package static func applyToLauncherJSON(at launcherPath: String, romfs: String, defaultLanguage: String = "en-US",
                                            fm: FileManager = .default) -> Bool {
        guard let data = fm.contents(atPath: launcherPath),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var settings = root["settings"] as? [[String: Any]] else { return false }
        let opts = options(in: romfs, fm: fm)
        guard opts.count > 1 else { return false }
        func write() -> Bool {
            root["settings"] = settings
            guard let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]),
                  (try? out.write(to: URL(fileURLWithPath: launcherPath), options: .atomic)) != nil else { return false }
            return true
        }
        if let i = settings.firstIndex(where: { ($0["env"] as? String) == "DM_LANG" }) {
            let row = settings[i]
            guard isFallbackRow(options: row["options"] as? [[String]], note: row["note"] as? String ?? ""),
                  let kept = narrowed(row["options"] as? [[String]] ?? [], default: row["default"] as? String ?? "", to: opts) else { return false }
            settings[i]["options"] = kept
            settings[i]["note"] = ""
            return write()
        }
        let codes = Set(opts.compactMap(\.first))
        let def = codes.contains(defaultLanguage) ? defaultLanguage : (codes.contains("en-US") ? "en-US" : opts[0][0])
        let row: [String: Any] = [
            "env": "DM_LANG",
            "kind": "choice",
            "section": "Game",
            "label": "Game language",
            "note": "",
            "default": def,
            "level": "basic",
            "options": opts
        ]
        let after = settings.lastIndex { ($0["section"] as? String ?? "Game") == "Game" }.map { $0 + 1 } ?? 0
        settings.insert(row, at: after)
        return write()
    }

    /// What an image gave, by path, size and modification date, so the many reads of one settings sheet (it asks again at every redraw) cost
    /// one read of the index, and a file that is copied over or replaced is read again. Only a list is kept: a failure is read again.
    private final class ImageCache: @unchecked Sendable {
        private let lock = NSLock()
        private var lists: [String: [[String]]] = [:]
        func get(_ key: String) -> [[String]]? { lock.lock(); defer { lock.unlock() }; return lists[key] }
        func set(_ key: String, _ value: [[String]]) {
            lock.lock(); defer { lock.unlock() }
            if lists.count > 64 { lists.removeAll() }
            lists[key] = value
        }
    }
    private static let imageCache = ImageCache()

    private static func cachedFromImage(_ path: String, fm: FileManager) -> [[String]] {
        let a = try? fm.attributesOfItem(atPath: path)
        let key = "\(path)|\((a?[.size] as? NSNumber)?.int64Value ?? -1)|\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        if let hit = imageCache.get(key) { return hit }
        let found = fromImage(path)
        if found.count > 1 { imageCache.set(key, found) }
        return found
    }

    private static func standardImageCandidates(for path: String) -> [String] {
        [
            path + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img",
            path + "/Contents/PlugIns/GameData.bundle/Contents/Resources/RomFS.img",
            path + "/Contents/Resources/romfs.img",
            path + "/Contents/Resources/RomFS.img",
            path + "/romfs.img",
            path + "/RomFS.img"
        ]
    }

    private static func candidates(for path: String) -> [String] {
        [
            path + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img",
            path + "/Contents/PlugIns/GameData.bundle/Contents/Resources/RomFS.img",
            path + "/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs",
            path + "/Contents/Resources/romfs.img",
            path + "/Contents/Resources/RomFS.img",
            path + "/Contents/Resources/romfs",
            path + "/romfs.img",
            path + "/RomFS.img",
            path + "/romfs",
            path + "/RomFS",
            path
        ]
    }

    private static func directCustomImages(in dir: String, fm: FileManager) -> [String] {
        for std in standardImageCandidates(for: dir) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: std, isDirectory: &isDir), !isDir.boolValue {
                return []
            }
        }
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        return names.sorted().compactMap { name -> String? in
            let lower = name.lowercased()
            guard !name.hasPrefix("."),
                  name.count > 4,
                  lower.hasSuffix(".img"),
                  !lower.contains(".nxpart") else { return nil }
            let full = dir + "/" + name
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { return nil }
            return full
        }
    }

    private static func tagsFromMask(_ text: String) -> [String] {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix("/") {
                return line.split(whereSeparator: \.isWhitespace).map(String.init)
            }
        }
        return []
    }

    private static func tagsFromMals(_ names: some Sequence<String>) -> [String] {
        names.compactMap { name -> String? in
            guard name.contains(".Product."), let dot = name.firstIndex(of: ".") else { return nil }
            return String(name[..<dot])
        }
    }

    private static func fromDirectory(_ dir: String, fm: FileManager) -> [[String]] {
        let maskPath = dir + "/System/RegionLangMask.txt"
        if let data = fm.contents(atPath: maskPath), let text = String(data: data, encoding: .utf8) {
            let opts = options(forTags: tagsFromMask(text))
            if opts.count > 1 { return opts }
        }
        if let names = try? fm.contentsOfDirectory(atPath: dir + "/Mals") {
            let opts = options(forTags: tagsFromMals(names))
            if opts.count > 1 { return opts }
        }
        return []
    }

    /// Reads `System/RegionLangMask.txt` or `Mals/` from a `DMROMFS1` image (`dm/tools/romfs.py`) by seeking to the index at the
    /// end of the base image (with or without a `DMMSLTR1` shader trailer), without reading the multi-GB data region.
    private static func fromImage(_ path: String) -> [[String]] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        guard let index = RomFSImageIndex(handle) else { return [] }
        if let sys = index.findChild(in: 0, named: "System"),
           let maskIdx = index.findChild(in: sys, named: "RegionLangMask.txt"),
           let mask = index.entry(maskIdx), mask.type == 1, mask.b > 0, mask.b <= 65536,
           (try? handle.seek(toOffset: mask.a)) != nil,
           let maskData = try? handle.read(upToCount: Int(mask.b)),
           let text = String(data: maskData, encoding: .utf8) {
            let opts = options(forTags: tagsFromMask(text))
            if opts.count > 1 { return opts }
        }
        if let mals = index.findChild(in: 0, named: "Mals") {
            let names = index.children(of: mals).compactMap { index.entry($0)?.name }
            let opts = options(forTags: tagsFromMals(names))
            if opts.count > 1 { return opts }
        }
        return []
    }
}
