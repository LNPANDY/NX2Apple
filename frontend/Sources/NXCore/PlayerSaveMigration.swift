import Darwin
import Foundation

/// Zero-data-loss atomic migration from legacy launcher per-player folders (`<parent>/profiles/<id>/<baseName>`)
/// into upstream native multi-user save directories (`<DM_SAVE>_user<slot>`) plus `<DM_SAVE>.users` sync.
package enum PlayerSaveMigration {
    package enum MigrationResult: Equatable, Sendable {
        case migrated(from: URL, to: URL)
        case alreadyMigrated
        case skippedDefaultPlayer
        case skippedNoLegacySave
        case skippedTargetNotEmpty
        case failed(String)
    }

    /// Idempotency marker stored beside the legacy save folder (never inside it, so the legacy folder stays pristine).
    package static func markerURL(for legacySave: URL) -> URL {
        URL(fileURLWithPath: legacySave.path + ".nx2apple-migrated", isDirectory: false)
    }

    /// Synchronizes `<DM_SAVE>.users` for `profiles` and, when `active` is a non-default player (slot 2...8) with a
    /// non-empty legacy save and an empty/absent native `<DM_SAVE>_user<slot>` directory, atomically copies the legacy
    /// save into `<DM_SAVE>_user<slot>` without deleting the legacy backup.
    @discardableResult
    package static func syncUsersAndMigrate(
        baseSave: URL,
        profiles: [PlayerProfile],
        active: PlayerProfile,
        supportsNicknames: Bool = true,
        fileManager fm: FileManager = .default
    ) -> MigrationResult {
        var list = profiles
        if !list.contains(where: { $0.id == active.id }) {
            list.append(active)
        }
        _ = AccountUsersRegistry.sync(baseSave: baseSave, profiles: list, supportsNicknames: supportsNicknames, fileManager: fm)

        let slot = active.effectiveSlot
        guard !active.isDefault, (2...AccountUsersRegistry.maxUsers).contains(slot) else {
            return .skippedDefaultPlayer
        }

        let legacy = active.legacySaveFolder(base: baseSave)
        let marker = markerURL(for: legacy)
        if fm.fileExists(atPath: marker.path) {
            return .alreadyMigrated
        }
        guard CloudSaveCheck.hasEntries(legacy.path) else {
            return .skippedNoLegacySave
        }

        let target = AccountUsersRegistry.saveFolder(base: baseSave, slot: slot)
        if CloudSaveCheck.hasEntries(target.path) {
            return .skippedTargetNotEmpty
        }

        let temp = URL(fileURLWithPath: target.path + ".migrate.tmp", isDirectory: true)
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: temp.path) {
                try fm.removeItem(at: temp)
            }
            try fm.copyItem(at: legacy, to: temp)
            guard CloudSaveCheck.hasEntries(temp.path) else {
                try? fm.removeItem(at: temp)
                return .failed("Staged migration copy is empty.")
            }

            // If target already exists as an empty directory, remove it before atomic rename so no partial directory remains.
            if fm.fileExists(atPath: target.path) {
                guard !CloudSaveCheck.hasEntries(target.path) else {
                    try? fm.removeItem(at: temp)
                    return .skippedTargetNotEmpty
                }
                try fm.removeItem(at: target)
            }
            if rename(temp.path, target.path) != 0 {
                let code = errno
                try? fm.removeItem(at: temp)
                return .failed("Atomic rename failed (errno=\(code)).")
            }

            let receipt = "slot=\(slot)\ntarget=\(target.path)\n"
            try? Data(receipt.utf8).write(to: marker, options: .atomic)
            return .migrated(from: legacy, to: target)
        } catch {
            try? fm.removeItem(at: temp)
            return .failed(error.localizedDescription)
        }
    }
}
