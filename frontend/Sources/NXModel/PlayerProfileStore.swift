import Combine
import Foundation
import NXCore

/// The players of this Mac and which one plays now (PlayerProfile). Play reads `active` and starts the game with that player's
/// slot (`DM_USER` for nxnative) or isolated save folder (`nxkit`). Up to 8 players match Switch / upstream `DM_USERS`.
@MainActor package final class PlayerProfileStore: ObservableObject {
    package static let listKey = "players.list"
    package static let activeKey = "players.active"

    @Published package private(set) var profiles: [PlayerProfile]
    @Published package private(set) var activeID: String

    private let defaults: UserDefaults
    private let defaultName: () -> String

    /// - Parameter defaultName: the default player's name when the player has not renamed it (the launcher's language).
    package init(defaults: UserDefaults = .standard, defaultName: @escaping () -> String = { "Player 1" }) {
        self.defaults = defaults; self.defaultName = defaultName
        var list = (defaults.data(forKey: Self.listKey)).flatMap { try? JSONDecoder().decode([PlayerProfile].self, from: $0) } ?? []
        var mutated = false
        if let defIdx = list.firstIndex(where: \.isDefault) {
            if defIdx != 0 {
                let def = list.remove(at: defIdx)
                list.insert(def, at: 0)
                mutated = true
            }
            if list[0].slot != 1 {
                list[0].slot = 1
                mutated = true
            }
        } else {
            list.insert(PlayerProfile(id: PlayerProfile.defaultID, name: "", slot: 1), at: 0)
            mutated = true
        }

        // Preserve any valid unique slots already stored, then assign free slots (2...8) to legacy profiles missing one.
        var usedSlots: Set<Int> = [1]
        for i in list.indices where !list[i].isDefault {
            if let existing = list[i].slot, (2...PlayerProfile.maxPlayers).contains(existing), !usedSlots.contains(existing) {
                usedSlots.insert(existing)
            } else {
                list[i].slot = nil
                mutated = true
            }
        }
        for i in list.indices where !list[i].isDefault && list[i].slot == nil {
            if let free = (2...PlayerProfile.maxPlayers).first(where: { !usedSlots.contains($0) }) {
                list[i].slot = free
                usedSlots.insert(free)
                mutated = true
            }
        }

        profiles = list
        let saved = defaults.string(forKey: Self.activeKey) ?? PlayerProfile.defaultID
        activeID = list.contains(where: { $0.id == saved }) ? saved : PlayerProfile.defaultID
        if mutated && defaults.data(forKey: Self.listKey) != nil {
            save()
        }
    }

    package var active: PlayerProfile { profiles.first { $0.id == activeID } ?? profiles[0] }
    package var isFull: Bool { nextAvailableSlot == nil || profiles.count >= PlayerProfile.maxPlayers }

    private var nextAvailableSlot: Int? {
        let taken = Set(profiles.map(\.effectiveSlot))
        return (2...PlayerProfile.maxPlayers).first { !taken.contains($0) }
    }

    /// The name to show: the default player is "Player 1" in the launcher's language until it is renamed.
    package func displayName(_ profile: PlayerProfile) -> String { profile.name.isEmpty ? defaultName() : profile.name }

    /// Whether `name` may be used for a new player or as `id`'s new name: valid Horizon nickname (1..32 UTF-8 bytes,
    /// no ASCII control characters) and unique among players (case-insensitive).
    package func canUse(name: String, for id: String? = nil) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AccountUsersRegistry.isValidNickname(trimmed) else { return false }
        return !profiles.contains { $0.id != id && displayName($0).caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// Adds a player and makes them the one who plays. Returns nil when full (8 players) or `canUse` refuses the name.
    @discardableResult package func create(name: String) -> PlayerProfile? {
        guard !isFull, let slot = nextAvailableSlot, canUse(name: name) else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = PlayerProfile(
            id: PlayerProfile.slug(for: trimmed, taken: Set(profiles.map(\.id))),
            name: trimmed,
            slot: slot
        )
        profiles.append(profile)
        activeID = profile.id
        save()
        return profile
    }

    package func select(_ id: String) {
        guard id != activeID, profiles.contains(where: { $0.id == id }) else { return }
        activeID = id
        save()
    }

    /// A new name only: the slot and folder stay, so the saves stay with the player.
    package func rename(_ id: String, to name: String) {
        guard canUse(name: name, for: id), let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        save()
    }

    /// Takes the player off the list. Their save folders stay on disk.
    /// The default player cannot be removed: their saves are the game's usual ones.
    package func remove(_ id: String) {
        guard id != PlayerProfile.defaultID else { return }
        profiles.removeAll { $0.id == id }
        if activeID == id { activeID = PlayerProfile.defaultID }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: Self.listKey) }
        defaults.set(activeID, forKey: Self.activeKey)
    }
}
