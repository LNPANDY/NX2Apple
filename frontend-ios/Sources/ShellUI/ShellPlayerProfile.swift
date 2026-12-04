import Foundation

/// A local player profile in the iOS shared shell, mapped directly onto Horizon's 1...8 user slots
/// (`DM_USER` + `<DM_SAVE>.users` in `dm/host/hle_account_users.c`).
public struct ShellPlayerProfile: Codable, Equatable, Identifiable, Sendable {
    public static let defaultID = "default"

    public var id: String
    /// Stable 1-based user slot (`1...8`). Slot 1 is always the default player and cannot be removed.
    public var slot: Int
    /// Optional custom nickname (1...32 UTF-8 bytes when non-empty). Empty string shows the localized default ("Player 1").
    public var name: String

    public init(id: String, slot: Int, name: String) {
        self.id = id
        self.slot = min(max(slot, 1), ShellPlayerValidation.maxUsers)
        self.name = name
    }

    public var isDefault: Bool { slot == 1 || id == Self.defaultID }
}

/// Shared validation and naming rules matching `dm/host/account_users.h`, `hle_account_users.c`, and `save_sync.c`.
public enum ShellPlayerValidation {
    public static let maxUsers = 8
    public static let maxNicknameUTF8Bytes = 32

    /// Mirrors `dm_account_nick_valid`: 1...32 UTF-8 bytes, no ASCII control characters (`0x00...0x1F`, `0x7F`),
    /// and no leading or trailing whitespace.
    public static func isValidNickname(_ nick: String) -> Bool {
        let bytes = Array(nick.utf8)
        guard !bytes.isEmpty, bytes.count <= maxNicknameUTF8Bytes else { return false }
        if bytes.first == 0x20 || bytes.last == 0x20 { return false }
        for b in bytes {
            if b < 0x20 || b == 0x7F { return false }
        }
        if nick.trimmingCharacters(in: .whitespacesAndNewlines) != nick { return false }
        return true
    }

    /// Committed save folder name inside `Documents/games/<titleID>/`: `"save"` for slot 1, `"save_user<slot>"` for slots 2...8.
    public static func saveFolderName(slot: Int) -> String {
        guard (2...maxUsers).contains(slot) else { return "save" }
        return "save_user\(slot)"
    }

    /// Cloud archive filename: `"save.dmsync"` for slot 1, `"save_user<slot>.dmsync"` for slots 2...8.
    public static func cloudArchiveName(slot: Int) -> String {
        guard (2...maxUsers).contains(slot) else { return "save.dmsync" }
        return "save_user\(slot).dmsync"
    }

    /// Deterministic slug for newly created profiles.
    public static func slug(for name: String, taken: Set<String>) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var base = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII { base.unicodeScalars.append(scalar) }
            else if !base.isEmpty && !base.hasSuffix("-") { base += "-" }
        }
        while base.hasSuffix("-") { base.removeLast() }
        if base.isEmpty || base == ShellPlayerProfile.defaultID { base = "player" }
        var candidate = base
        var n = 2
        while taken.contains(candidate) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        return candidate
    }
}
