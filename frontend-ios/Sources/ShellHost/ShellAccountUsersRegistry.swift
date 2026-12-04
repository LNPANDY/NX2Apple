import Darwin
import Foundation
import ShellUI

/// Byte-compatible `<DM_SAVE>.users` (`nxnative-users-1` / `nxnative-users-2`) registry codec and atomic writer for iOS `ShellHost`,
/// mirroring `dm/host/hle_account_users.c`. Preserves any extra user slots or nicknames created in-game.
public enum ShellAccountUsersRegistry {
    public struct Registry: Equatable, Sendable {
        public var mask: UInt32
        public var nicknames: [Int: String]

        public init(mask: UInt32 = 1, nicknames: [Int: String] = [:]) {
            let clamped = (mask & ((1 << ShellPlayerValidation.maxUsers) - 1)) | 1
            self.mask = clamped
            var clean: [Int: String] = [:]
            for (slot, nick) in nicknames where (1...ShellPlayerValidation.maxUsers).contains(slot) {
                guard (clamped & (1 << (slot - 1))) != 0,
                      ShellPlayerValidation.isValidNickname(nick) else { continue }
                clean[slot] = nick
            }
            self.nicknames = clean
        }

        public var slots: [Int] {
            (1...ShellPlayerValidation.maxUsers).filter { (mask & (1 << ($0 - 1))) != 0 }
        }
    }

    public enum ReadResult: Equatable, Sendable {
        case missing
        case valid(Registry)
        case corrupt
    }

    public static func normalizedSavePath(_ saveURL: URL) -> String {
        var path = saveURL.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    public static func registryURL(for saveURL: URL) -> URL {
        URL(fileURLWithPath: normalizedSavePath(saveURL) + ".users", isDirectory: false)
    }

    public static func parse(_ data: Data) -> Registry? {
        guard !data.isEmpty, data.count < 2048, !data.contains(0),
              let text = String(bytes: data, encoding: .utf8) else { return nil }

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
        let parts = header.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2 else { return nil }

        let version: Int
        if parts[0] == "nxnative-users-1" { version = 1 }
        else if parts[0] == "nxnative-users-2" { version = 2 }
        else { return nil }

        let hexStr = String(parts[1])
        guard !hexStr.isEmpty,
              hexStr.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let mask = UInt32(hexStr, radix: 16),
              (mask & 1) != 0,
              mask < (1 << ShellPlayerValidation.maxUsers) else { return nil }

        var nicks: [Int: String] = [:]
        var seen: UInt32 = 0
        for line in lines.dropFirst() {
            guard !line.isEmpty, version >= 2, line.hasPrefix("name ") else { return nil }
            let rest = line.dropFirst(5)
            guard rest.count >= 3 else { return nil }
            let slotChar = rest[rest.startIndex]
            let spaceIdx = rest.index(after: rest.startIndex)
            guard let slotDigit = slotChar.asciiValue,
                  slotDigit >= UInt8(ascii: "1"),
                  slotDigit <= UInt8(ascii: "0") + UInt8(ShellPlayerValidation.maxUsers),
                  rest[spaceIdx] == " " else { return nil }
            let slot = Int(slotDigit - UInt8(ascii: "0"))
            let bit: UInt32 = 1 << (slot - 1)
            guard (mask & bit) != 0, (seen & bit) == 0 else { return nil }
            let nick = String(rest[rest.index(after: spaceIdx)...])
            guard ShellPlayerValidation.isValidNickname(nick) else { return nil }
            nicks[slot] = nick
            seen |= bit
        }

        return Registry(mask: mask, nicknames: nicks)
    }

    public static func encode(_ registry: Registry) -> Data {
        let mask = (registry.mask & ((1 << ShellPlayerValidation.maxUsers) - 1)) | 1
        let orderedNicks: [(Int, String)] = (1...ShellPlayerValidation.maxUsers).compactMap { slot in
            guard (mask & (1 << (slot - 1))) != 0,
                  let nick = registry.nicknames[slot],
                  ShellPlayerValidation.isValidNickname(nick) else { return nil }
            return (slot, nick)
        }
        let version = orderedNicks.isEmpty ? 1 : 2
        var out = String(format: "nxnative-users-%d %02x\n", version, mask)
        for (slot, nick) in orderedNicks {
            out += "name \(slot) \(nick)\n"
        }
        return Data(out.utf8)
    }

    public static func read(saveURL: URL, fileManager fm: FileManager = .default) -> ReadResult {
        let url = registryURL(for: saveURL)
        guard fm.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url), let parsed = parse(data) else { return .corrupt }
        return .valid(parsed)
    }

    @discardableResult
    public static func sync(
        saveURL: URL,
        profiles: [ShellPlayerProfile],
        fileManager fm: FileManager = .default
    ) -> Bool {
        let existing = read(saveURL: saveURL, fileManager: fm)
        var merged: Registry
        let existed: Bool
        switch existing {
        case .corrupt:
            return false
        case .missing:
            merged = Registry(mask: 1, nicknames: [:])
            existed = false
        case .valid(let current):
            merged = current
            existed = true
        }

        let before = merged
        for profile in profiles where (1...ShellPlayerValidation.maxUsers).contains(profile.slot) {
            merged.mask |= (1 << (profile.slot - 1))
            let trimmed = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, ShellPlayerValidation.isValidNickname(trimmed) {
                merged.nicknames[profile.slot] = trimmed
            }
        }

        if !existed && merged.mask == 1 && merged.nicknames.isEmpty {
            return true
        }
        if existed && merged == before {
            return true
        }

        let target = registryURL(for: saveURL)
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temp = URL(fileURLWithPath: "\(target.path).\(getpid()).\(UUID().uuidString).tmp")
            try encode(merged).write(to: temp, options: [])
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
            return false
        }
    }
}
