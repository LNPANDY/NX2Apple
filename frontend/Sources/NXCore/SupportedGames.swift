import Foundation

/// Which console generation a game profile was made for. Read from the first line of the profile's `game.tsv`, which names it
/// ("Game profile of Kirby … (Switch, update 1.1.0 …" or "Kirby Air Riders (Switch 2, update …"). A profile with no such line says
/// nothing, and the launcher then shows no edition: it never guesses one from a title ID or from the files a player has.
package enum GameEdition: Equatable {
    case switch1, switch2, unknown

    package static func parse(headerLine: String) -> GameEdition {
        guard headerLine.hasPrefix("#") else { return .unknown }
        if headerLine.range(of: "Switch 2", options: .caseInsensitive) != nil { return .switch2 }
        if headerLine.contains("(Switch") { return .switch1 }
        return .unknown
    }
}

/// One game the shipped engine has a profile for (LNPANDY/NX2Apple#301). Only what the profile states: its name, the edition its first
/// line names, the version it was brought up on, and its notes. It is not a promise that a game runs, nor a list of what a player owns.
package struct SupportedGame: Identifiable, Equatable {
    package let titleID: String
    package let name: String
    package let edition: GameEdition
    /// The version the profile's package row stands for, as the profile writes it: "1.4.1", else the package id "v393216". nil with no package row.
    package let version: String?
    /// The first paragraph of the profile's README, markup removed, at most `SupportedGames.noteLimit` characters. Empty without a README.
    package let notes: String
    package var id: String { titleID }

    package init(titleID: String, name: String, edition: GameEdition, version: String?, notes: String) {
        self.titleID = titleID; self.name = name; self.edition = edition; self.version = version; self.notes = notes
    }
}

package enum SupportedGames {
    package static let noteLimit = 320

    /// Every profile under `<engineRoot>/dm/games`, by name. A folder that is not a profile (no `title_id`, no `name`) is left out.
    /// When `includeMacNativeGames` is true, any missing title among the 12 MacNativeGames-supported games is appended cleanly.
    package static func list(engineRoot: String, includeMacNativeGames: Bool = false) -> [SupportedGame] {
        var loaded: [SupportedGame] = []
        if !engineRoot.isEmpty {
            let games = URL(fileURLWithPath: engineRoot).appendingPathComponent("dm/games")
            let folders = (try? FileManager.default.contentsOfDirectory(atPath: games.path)) ?? []
            loaded = folders.compactMap { read(games.appendingPathComponent($0)) }
        }
        if includeMacNativeGames {
            loaded = withMacNativeGames(loaded)
        }
        return loaded.sorted { left, right in
            let order = left.name.localizedStandardCompare(right.name)
            return order == .orderedSame ? left.titleID < right.titleID : order == .orderedAscending
        }
    }

    private static let macNativeGamesFallbackEntries: [SupportedGame] = [
        SupportedGame(
            titleID: "0100F2C0115B6000",
            name: "The Legend of Zelda: Tears of the Kingdom",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "01007EF00011E000",
            name: "The Legend of Zelda: Breath of the Wild",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "0400486024DEC000",
            name: "The Legend of Zelda: Ocarina of Time",
            edition: .switch2,
            version: nil,
            notes: "Switch 2 edition supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "040074A01BF12000",
            name: "Donkey Kong Bananza",
            edition: .switch2,
            version: nil,
            notes: "Switch 2 release supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "0400A3A01EE4C000",
            name: "Pokémon Pokopia",
            edition: .switch2,
            version: nil,
            notes: "Switch 2 release supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "0400F2C0115B6000",
            name: "The Legend of Zelda: Tears of the Kingdom – Nintendo Switch 2 Edition",
            edition: .switch2,
            version: nil,
            notes: "Switch 2 edition supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "04007EF00011E000",
            name: "The Legend of Zelda: Breath of the Wild – Nintendo Switch 2 Edition",
            edition: .switch2,
            version: nil,
            notes: "Switch 2 edition supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "0400380020056000",
            name: "Splatoon Raiders",
            edition: .switch2,
            version: nil,
            notes: "Switch 2 release supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "010093801237C000",
            name: "Metroid Dread",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "0100FE701475A000",
            name: "Teenage Mutant Ninja Turtles: Shredder's Revenge",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "01006F8002326000",
            name: "Animal Crossing: New Horizons",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "01008CF01BAAC000",
            name: "The Legend of Zelda: Echoes of Wisdom",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
        SupportedGame(
            titleID: "0100000000010000",
            name: "Super Mario Odyssey",
            edition: .switch1,
            version: nil,
            notes: "Supported by MacNativeGames for macOS native builds."
        ),
    ]

    /// Whether `titleID` is a known Switch 2 title in the shipped engine profile or in MacNativeGames' Switch 2 roster.
    package static func isKnownSwitch2Title(_ titleID: String, engineRoot: String) -> Bool {
        if GameFolder.profileIsSwitch2(titleID, engineRoot: engineRoot) { return true }
        guard let canonical = MacNativeGamesBuilder.canonicalTitleID(titleID) else { return false }
        if canonical.caseInsensitiveCompare(titleID) != .orderedSame,
           GameFolder.profileIsSwitch2(canonical, engineRoot: engineRoot) {
            return true
        }
        return macNativeGamesFallbackEntries.contains {
            $0.edition == .switch2 && $0.titleID.caseInsensitiveCompare(canonical) == .orderedSame
        }
    }

    /// Ensures all 12 MacNativeGames-supported titles appear in `games` without duplicating existing profiles.
    package static func withMacNativeGames(_ games: [SupportedGame]) -> [SupportedGame] {
        var existingIDs = Set(games.map { $0.titleID.uppercased() })
        var out = games
        for fallback in macNativeGamesFallbackEntries {
            let tid = fallback.titleID.uppercased()
            if existingIDs.insert(tid).inserted {
                out.append(fallback)
            }
        }
        return out.sorted { left, right in
            let order = left.name.localizedStandardCompare(right.name)
            return order == .orderedSame ? left.titleID < right.titleID : order == .orderedAscending
        }
    }

    package static func read(_ folder: URL) -> SupportedGame? {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("game.tsv"), encoding: .utf8) else { return nil }
        var titleID = "", name = "", package = ""
        var builds: [String: String] = [:]   // package id -> display version
        var first = ""
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index == 0 { first = String(line) }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 2, !cols[0].hasPrefix("#") else { continue }
            switch cols[0] {
            case "title_id": titleID = cols[1].uppercased()
            case "name": name = cols[1]
            case "package": if package.isEmpty { package = cols[1] }
            case "build": if cols.count >= 3, builds[cols[1]] == nil { builds[cols[1]] = cols[2] }
            default: break
            }
        }
        guard titleID.count == 16, !name.isEmpty else { return nil }
        let shown = builds[package].flatMap { $0.isEmpty || $0 == "?" ? nil : $0 } ?? (package.isEmpty ? nil : package)
        return SupportedGame(titleID: titleID, name: name, edition: GameEdition.parse(headerLine: first), version: shown,
                             notes: notes(readme: folder.appendingPathComponent("README.md")))
    }

    /// The first paragraph after the README's title line, with backticks and links reduced to their words, cut at a sentence end when too long.
    package static func notes(readme: URL) -> String {
        guard let text = try? String(contentsOf: readme, encoding: .utf8) else { return "" }
        var paragraph: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.hasPrefix("|") || line.hasPrefix("- ") { if !paragraph.isEmpty { break }; continue }
            if line.isEmpty { if !paragraph.isEmpty { break }; continue }
            paragraph.append(line)
        }
        var out = paragraph.joined(separator: " ").replacingOccurrences(of: "`", with: "")
        out = out.replacingOccurrences(of: "\\[([^\\]]*)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        if out.count > noteLimit {
            let cut = String(out.prefix(noteLimit))
            if let end = cut.lastIndex(of: "."), cut.distance(from: cut.startIndex, to: end) > noteLimit / 2 { out = String(cut[...end]) }
            else { out = cut.trimmingCharacters(in: .whitespaces) + "…" }
        }
        return out
    }
}
