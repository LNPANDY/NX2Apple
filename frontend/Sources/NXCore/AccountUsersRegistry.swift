import Darwin
import Foundation

/// Pure-Swift codec and atomic persistence for the engine's `<DM_SAVE>.users` local account registry
/// (`dm/host/account_users.h`, `dm/host/hle_account_users.c`).
///
/// Format:
/// - v1 (no custom nicknames): `nxnative-users-1 <hex-mask>\n`
/// - v2 (one or more custom nicknames): `nxnative-users-2 <hex-mask>\n` followed by `name <1..8> <utf8>\n` lines.
///
/// Bit 0 (slot 1) is always registered; slots 1...8 map to bits 0...7.
package enum AccountUsersRegistry {
    package static let maxUsers = 8
    package static let maxNicknameUTF8Bytes = 32

    package struct Registry: Equatable, Sendable {
        /// Bitmask of registered users (bits 0...7); bit 0 (slot 1) is always set.
        package var mask: UInt32
        /// Optional custom nicknames keyed by 1-based slot (`1...8`).
        package var nicknames: [Int: String]

        package init(mask: UInt32 = 1, nicknames: [Int: String] = [:]) {
            let clamped = (mask & ((1 << AccountUsersRegistry.maxUsers) - 1)) | 1
            self.mask = clamped
            var clean: [Int: String] = [:]
            for (slot, nick) in nicknames where (1...AccountUsersRegistry.maxUsers).contains(slot) {
                guard (clamped & (1 << (slot - 1))) != 0,
                      AccountUsersRegistry.isValidNickname(nick) else { continue }
                clean[slot] = nick
            }
            self.nicknames = clean
        }

        /// Registered 1-based slots in ascending order (`1...8`).
        package var slots: [Int] {
            (1...AccountUsersRegistry.maxUsers).filter { (mask & (1 << ($0 - 1))) != 0 }
        }

        package func contains(slot: Int) -> Bool {
            (1...AccountUsersRegistry.maxUsers).contains(slot) && (mask & (1 << (slot - 1))) != 0
        }

        package mutating func register(slot: Int, nickname: String? = nil) {
            guard (1...AccountUsersRegistry.maxUsers).contains(slot) else { return }
            mask |= (1 << (slot - 1))
            if let nickname {
                if nickname.isEmpty {
                    nicknames.removeValue(forKey: slot)
                } else if AccountUsersRegistry.isValidNickname(nickname) {
                    nicknames[slot] = nickname
                }
            }
        }
    }

    package enum ReadResult: Equatable, Sendable {
        case missing
        case valid(Registry)
        case corrupt
    }

    /// Mirrors `dm_account_nick_valid` in `dm/host/hle_account_users.c`:
    /// 1...32 UTF-8 bytes, no ASCII control characters (`0x00...0x1F`, `0x7F`), and no leading/trailing space.
    package static func isValidNickname(_ nick: String) -> Bool {
        let bytes = Array(nick.utf8)
        guard !bytes.isEmpty, bytes.count <= maxNicknameUTF8Bytes else { return false }
        if bytes.first == 0x20 || bytes.last == 0x20 { return false }
        for b in bytes {
            if b < 0x20 || b == 0x7F { return false }
        }
        if nick.trimmingCharacters(in: .whitespacesAndNewlines) != nick { return false }
        return true
    }

    /// Strips trailing `/` characters from `base` (preserving root `"/"`) to mirror `users_resolve_path` / `dm_account_save_dir`.
    package static func normalizedSavePath(_ base: URL) -> String {
        var path = base.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// `<DM_SAVE>.users` beside the game's root save directory.
    package static func registryURL(for baseSave: URL) -> URL {
        URL(fileURLWithPath: normalizedSavePath(baseSave) + ".users", isDirectory: false)
    }

    /// Per-user committed save directory: slot 1 -> `<base>`, slots 2...8 -> `<base>_user<slot>`.
    package static func saveFolder(base: URL, slot: Int) -> URL {
        let root = normalizedSavePath(base)
        guard (2...maxUsers).contains(slot) else {
            return URL(fileURLWithPath: root, isDirectory: true)
        }
        return URL(fileURLWithPath: "\(root)_user\(slot)", isDirectory: true)
    }

    /// Per-user cloud archive filename: slot 1 -> `save.dmsync`, slots 2...8 -> `save_user<slot>.dmsync`.
    package static func cloudArchiveName(slot: Int) -> String {
        guard (2...maxUsers).contains(slot) else { return "save.dmsync" }
        return "save_user\(slot).dmsync"
    }

    /// Parses a `<DM_SAVE>.users` file buffer following `users_parse_buf` in `dm/host/hle_account_users.c`.
    package static func parse(_ data: Data) -> Registry? {
        guard !data.isEmpty, data.count < 2048, !data.contains(0) else { return nil }
        guard let text = String(bytes: data, encoding: .utf8) else { return nil }

        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var lines: [String] = []
        for (idx, raw) in rawLines.enumerated() {
            if idx == rawLines.count - 1 && raw.isEmpty { break }
            var line = String(raw)
            while line.hasSuffix("\r") { line.removeLast() }
            if line.utf8.count >= 256 { return nil }
            lines.append(line)
        }
        guard let header = lines.first, !header.isEmpty else { return nil }

        let headerParts = header.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard headerParts.count == 2 else { return nil }
        let version: Int
        if headerParts[0] == "nxnative-users-1" { version = 1 }
        else if headerParts[0] == "nxnative-users-2" { version = 2 }
        else { return nil }

        let hexStr = String(headerParts[1])
        guard !hexStr.isEmpty,
              hexStr.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let mask = UInt32(hexStr, radix: 16),
              (mask & 1) != 0,
              mask < (1 << maxUsers) else { return nil }

        var nicks: [Int: String] = [:]
        var seen: UInt32 = 0
        for line in lines.dropFirst() {
            guard !line.isEmpty, version >= 2 else { return nil }
            guard line.hasPrefix("name ") else { return nil }
            let afterPrefix = line.dropFirst(5)
            guard afterPrefix.count >= 3 else { return nil }
            let slotChar = afterPrefix[afterPrefix.startIndex]
            let spaceIdx = afterPrefix.index(after: afterPrefix.startIndex)
            guard let slotDigit = slotChar.asciiValue,
                  slotDigit >= UInt8(ascii: "1"),
                  slotDigit <= UInt8(ascii: "0") + UInt8(maxUsers),
                  afterPrefix[spaceIdx] == " " else { return nil }
            let slot = Int(slotDigit - UInt8(ascii: "0"))
            let bit: UInt32 = 1 << (slot - 1)
            guard (mask & bit) != 0, (seen & bit) == 0 else { return nil }
            let nick = String(afterPrefix[afterPrefix.index(after: spaceIdx)...])
            guard isValidNickname(nick) else { return nil }
            nicks[slot] = nick
            seen |= bit
        }

        return Registry(mask: mask, nicknames: nicks)
    }

    /// Encodes a registry using v2 when any custom nickname is stored and v1 otherwise (`users_persist_locked`).
    package static func encode(_ registry: Registry) -> Data {
        let mask = (registry.mask & ((1 << maxUsers) - 1)) | 1
        let orderedNicks: [(Int, String)] = (1...maxUsers).compactMap { slot in
            guard (mask & (1 << (slot - 1))) != 0,
                  let nick = registry.nicknames[slot],
                  isValidNickname(nick) else { return nil }
            return (slot, nick)
        }
        let version = orderedNicks.isEmpty ? 1 : 2
        var text = String(format: "nxnative-users-%d %02x\n", version, mask)
        for (slot, nick) in orderedNicks {
            text += "name \(slot) \(nick)\n"
        }
        return Data(text.utf8)
    }

    /// Reads `<DM_SAVE>.users` from disk without modifying it.
    package static func read(baseSave: URL, fileManager fm: FileManager = .default) -> ReadResult {
        let url = registryURL(for: baseSave)
        guard fm.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url), let parsed = parse(data) else { return .corrupt }
        return .valid(parsed)
    }

    /// Marker the engine's parser carries when it reads `nxnative-users-2` (`dm/host/hle_account_users.c`).
    private static let v2Marker = Data("nxnative-users-2".utf8)
    private static let v2Cache = NSLock()
    nonisolated(unsafe) private static var v2Results: [String: Bool] = [:]

    /// Whether the engine embedded in the game app at `appPath` reads the v2 registry format. Scans `Contents/MacOS/dmhost`
    /// for the v2 header string (cached per path, modification date and size). Returns true when there is no such binary (iOS and other apps), so behaviour is unchanged there.
    package static func engineSupportsV2(appPath: String) -> Bool {
        // Specialized nxnative forks (Kid with Sword, No Lag Kart) only read v1 (#1868).
        if !appPath.isEmpty,
           let bundle = try? MacGameBundle.read(URL(fileURLWithPath: appPath)),
           bundle.upstream.isNxnativeVariant {
            return false
        }
        let host = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/MacOS/dmhost").path
        // Keyed by modification date and size, so a rebuilt game with a newer engine is scanned again.
        let attrs = try? FileManager.default.attributesOfItem(atPath: host)
        let stamp = "\(host)|\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\((attrs?[.size] as? NSNumber)?.intValue ?? 0)"
        v2Cache.lock()
        if let hit = v2Results[stamp] { v2Cache.unlock(); return hit }
        v2Cache.unlock()
        let result: Bool
        if let data = try? Data(contentsOf: URL(fileURLWithPath: host), options: .mappedIfSafe) {
            result = data.range(of: v2Marker) != nil
        } else {
            result = true
        }
        v2Cache.lock()
        v2Results[stamp] = result
        v2Cache.unlock()
        return result
    }

    /// Merges launcher `profiles` into `<DM_SAVE>.users`, preserving any additional slots or nicknames registered in-game.
    /// Leaves corrupt registries untouched and writes atomically via a sibling temp file + `rename()`.
    @discardableResult
    package static func sync(
        baseSave: URL,
        profiles: [PlayerProfile],
        supportsNicknames: Bool = true,
        fileManager fm: FileManager = .default
    ) -> Bool {
        let existing = read(baseSave: baseSave, fileManager: fm)
        var merged: Registry
        let existedOnDisk: Bool
        switch existing {
        case .corrupt:
            return false
        case .missing:
            merged = Registry(mask: 1, nicknames: [:])
            existedOnDisk = false
        case .valid(let current):
            merged = current
            existedOnDisk = true
        }
        // Taken before the nicknames are dropped, so a v2 file with an unchanged mask is still rewritten as v1.
        let before = merged
        // An engine that only reads v1 treats a v2 file as unreadable and mounts no save, so drop the nicknames (mask and folders stay).
        if !supportsNicknames { merged.nicknames = [:] }

        for profile in profiles {
            let slot = profile.effectiveSlot
            guard (1...maxUsers).contains(slot) else { continue }
            merged.mask |= (1 << (slot - 1))
            let trimmed = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if supportsNicknames, !trimmed.isEmpty, isValidNickname(trimmed) {
                merged.nicknames[slot] = trimmed
            }
        }

        // Avoid creating an unnecessary `.users` file for a sole default player with no custom nickname.
        if !existedOnDisk && merged.mask == 1 && merged.nicknames.isEmpty {
            return true
        }
        if existedOnDisk && merged == before {
            return true
        }

        return writeAtomically(merged, baseSave: baseSave, fileManager: fm)
    }

    @discardableResult
    package static func writeAtomically(
        _ registry: Registry,
        baseSave: URL,
        fileManager fm: FileManager = .default
    ) -> Bool {
        let target = registryURL(for: baseSave)
        let parent = target.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let temp = URL(fileURLWithPath: "\(target.path).\(getpid()).\(UUID().uuidString).tmp")
        let payload = encode(registry)
        do {
            try payload.write(to: temp, options: [])
            let fd = open(temp.path, O_RDONLY)
            if fd >= 0 {
                _ = fsync(fd)
                close(fd)
            }
            if rename(temp.path, target.path) != 0 {
                unlink(temp.path)
                return false
            }
            return true
        } catch {
            try? fm.removeItem(at: temp)
            return false
        }
    }
}
