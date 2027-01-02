import Foundation

/// A player of this Mac: each one keeps their own saves, so one player's progress never overwrites another's.
///
/// For `DmSaveEngine` (nxnative), players map directly onto upstream Horizon local accounts (`DM_USER=1..8` and
/// `<DM_SAVE>.users`): slot 1 keeps `<DM_SAVE>` and `save.dmsync`, while slots 2...8 use `<DM_SAVE>_user<slot>` and
/// `save_user<slot>.dmsync` with independent cloud sync. Non-`DmSaveEngine` engines (such as `nxkit`) keep per-player
/// isolated folders under `<parent>/profiles/<id>/<baseName>`.
package struct PlayerProfile: Codable, Equatable, Identifiable, Sendable {
    package static let defaultID = "default"
    package static let maxPlayers = AccountUsersRegistry.maxUsers

    package var id: String     // stable profile identifier
    package var name: String
    /// Stable 1-based Switch user slot (`1...8`). Optional for lossless decoding of legacy `players.list` JSON.
    package var slot: Int?

    package init(id: String, name: String, slot: Int? = nil) {
        self.id = id
        self.name = name
        self.slot = id == Self.defaultID ? 1 : slot
    }

    package var isDefault: Bool { id == Self.defaultID }

    /// Effective 1-based user slot (`1...8`). Default player is always slot 1; legacy non-default profiles default to slot 2
    /// until assigned a unique slot by `PlayerProfileStore`.
    package var effectiveSlot: Int {
        if isDefault { return 1 }
        if let slot, (2...Self.maxPlayers).contains(slot) { return slot }
        return 2
    }

    /// A folder name for a new player: lowercase letters, digits and dashes from the name, made unique among `taken`.
    package static func slug(for name: String, taken: Set<String>) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var base = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII { base.unicodeScalars.append(scalar) }
            else if !base.isEmpty && !base.hasSuffix("-") { base += "-" }
        }
        while base.hasSuffix("-") { base.removeLast() }
        if base.isEmpty || base == defaultID { base = "player" }
        var candidate = base, n = 2
        while taken.contains(candidate) { candidate = "\(base)-\(n)"; n += 1 }
        return candidate
    }

    /// Legacy isolated save folder beside the game's usual one: `<parent>/profiles/<id>/<name>`.
    /// Still used by non-`DmSaveEngine` engines (like `nxkit`) and as the migration source for `DmSaveEngine`.
    package func legacySaveFolder(base: URL) -> URL {
        guard !isDefault else { return base }
        return base.deletingLastPathComponent().appendingPathComponent("profiles").appendingPathComponent(id)
            .appendingPathComponent(base.lastPathComponent)
    }

    /// The player's committed save folder for `engine`.
    /// - `DmSaveEngine`: `<base>` for slot 1, `<base>_user<slot>` for slots 2...8 (`dm_account_save_dir`).
    /// - Other engines: `<base>` for default, `<parent>/profiles/<id>/<name>` for non-default.
    package func saveFolder(base: URL, engine: any SaveEngine = DmSaveEngine()) -> URL {
        guard !isDefault else { return base }
        if engine is DmSaveEngine {
            return AccountUsersRegistry.saveFolder(base: base, slot: effectiveSlot)
        }
        return legacySaveFolder(base: base)
    }

    /// What Play adds to the game's environment for this player, given the game's usual root save folder.
    /// - `DmSaveEngine`: keeps `DM_SAVE` at the game's root save path and enables native multi-user cloud sync
    ///   (`save_user<slot>.dmsync`), always passing `DM_USER=<slot>` (including slot 1 so stale `account.user`
    ///   preferences never hijack User 1) and `DM_NICK` for a renamed slot 1.
    /// - Other engines (`nxkit`, etc.): keeps legacy per-player `saveKey` override, `psoUserKey`, and `syncKey=0`.
    package func environment(base: URL, existing: [String: String] = [:], engine: any SaveEngine = DmSaveEngine()) -> [String: String] {
        guard engine.managesSavesInLauncher else { return [:] }
        if engine is DmSaveEngine {
            var env: [String: String] = [:]
            let explicitUser = existing["DM_USER"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if explicitUser.isEmpty {
                env["DM_USER"] = String(effectiveSlot)
            }
            if isDefault {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let explicitNick = existing["DM_NICK"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !trimmed.isEmpty, AccountUsersRegistry.isValidNickname(trimmed), explicitNick.isEmpty {
                    env["DM_NICK"] = trimmed
                }
            }
            return env
        }
        var env = engine.playerEnvironment(name: name)
        guard !isDefault else { return name.isEmpty ? [:] : env }
        env[engine.saveKey] = legacySaveFolder(base: base).path
        if let key = engine.psoUserKey, existing[key] == nil {
            env[key] = base.deletingLastPathComponent().appendingPathComponent("pso_user.tsv").path
        }
        env[engine.syncKey] = "0"
        return env
    }
}
