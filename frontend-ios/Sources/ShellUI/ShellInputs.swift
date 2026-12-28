import Foundation
import CoreGraphics

/// The caller supplies display data. These types never load, validate, or store game data.
public enum GameState: Equatable, Sendable {
    case playable
    case needsGameData
    case needsDataUpdate(staleChain: Bool = false)
    /// Background `.nxpart` split-file assembly in `Documents/games/<titleID>/` with percentage and formatted byte counts.
    case joiningGameData(percent: Int, doneSize: String, totalSize: String)
    case needsAppUpdate
    /// `reason` is one short line for under the title, such as "Game files damaged". `detail` is a plain sentence
    /// for the player (what happened, what to do), shown under the title and in the How to fix sheet. `technical`
    /// is the underlying message, shown only as small secondary Details in the sheet.
    case broken(reason: String, detail: String = "", technical: String = "")
}

/// Mild heads-up shown when the app's provisioning profile expires within 48 hours (such as a 7-day free Apple ID signature).
public enum SigningWarning: Equatable, Sendable {
    case expiringHours(Int)
    case expiringSoon
    case expired
}

/// Warning shown in Settings when `Bundle.main.bundleIdentifier` does not match the provisioning profile's `application-identifier`.
/// On iOS, this mismatch causes `UIDocumentPickerViewController` to silently reject folder selections for Game data and Cloud saves.
public struct BundleIDMismatchWarning: Equatable, Sendable {
    public let bundleID: String
    public let profileAppID: String

    public init(bundleID: String, profileAppID: String) {
        self.bundleID = bundleID
        self.profileAppID = profileAppID
    }
}

/// Read-only summary of an imported sideload `.p12` signing certificate shown in Settings.
public struct SideloadCertificateSummary: Equatable, Sendable {
    public var commonName: String
    public var teamID: String
    public var expiresAt: Date?
    public var isExpired: Bool
    public var fingerprintHex: String

    public init(commonName: String, teamID: String, expiresAt: Date?, isExpired: Bool, fingerprintHex: String) {
        self.commonName = commonName
        self.teamID = teamID
        self.expiresAt = expiresAt
        self.isExpired = isExpired
        self.fingerprintHex = fingerprintHex
    }
}

/// Outcome of selecting a `.p12` / `.pfx` certificate file from Settings before asking for its password.
public enum SideloadCertificatePickResult: Equatable, Sendable {
    case picked(fileName: String)
    case cancelled
    case failed(String)
}

/// Player choice in `CloudSaveConflictView`.
public enum CloudSaveDecision: Equatable, Sendable {
    case useCloud
    case useDevice
    case playOffline
    case cancel
}

/// Kind of save source picked by the player from Files on iOS.
public enum SaveImportSourceKind: Equatable, Sendable {
    case jksvArchive
    case zipArchive
    case folder
    case singleFile
}

/// How imported files are applied to the game's local save directory.
public enum SaveImportMode: String, Equatable, Sendable {
    case replace
    case merge
}

/// Preflighted summary presented to the player before writing an imported save to disk.
public struct SaveImportPrompt: Identifiable, Equatable, Sendable {
    public var id: String { token }
    public var token: String
    public var gameID: String
    public var gameTitle: String
    public var sourceName: String
    public var sourceKind: SaveImportSourceKind
    public var fileCount: Int
    public var totalBytes: UInt64
    public var formattedSize: String
    public var jksvTitleID: String?
    public var targetFolders: [String]
    public var hasExistingSave: Bool
    public var defaultMode: SaveImportMode

    public init(token: String = UUID().uuidString, gameID: String, gameTitle: String, sourceName: String,
                sourceKind: SaveImportSourceKind, fileCount: Int, totalBytes: UInt64, formattedSize: String,
                jksvTitleID: String? = nil, targetFolders: [String] = ["save"],
                hasExistingSave: Bool, defaultMode: SaveImportMode = .replace) {
        self.token = token
        self.gameID = gameID
        self.gameTitle = gameTitle
        self.sourceName = sourceName
        self.sourceKind = sourceKind
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.formattedSize = formattedSize
        self.jksvTitleID = jksvTitleID
        self.targetFolders = targetFolders
        self.hasExistingSave = hasExistingSave
        self.defaultMode = defaultMode
    }
}

/// Result of picking and preflighting a save import source.
public enum SaveImportPreviewOutcome: Equatable, Sendable {
    case preview(SaveImportPrompt)
    case cancelled
    case failed(String)
}

/// Result of applying a preflighted save import.
public enum SaveImportCommitOutcome: Equatable, Sendable {
    case imported(message: String)
    case cancelled
    case failed(String)
}

/// Result of packing and presenting the export share sheet for a game's local save.
public enum SaveExportOutcome: Equatable, Sendable {
    case exported(message: String)
    case cancelled
    case failed(String)
}

/// Pre-launch cloud save prompt data supplied by `ShellHost` when both sides changed or the cloud save could not be read.
public struct CloudSavePrompt: Identifiable, Equatable, Sendable {
    public var id: String
    public var gameID: String
    public var gameTitle: String
    public var isUnreadable: Bool
    public var reason: String
    public var cloudDevice: String
    public var cloudSaved: String
    public var localSaved: String

    public init(id: String = UUID().uuidString, gameID: String, gameTitle: String, isUnreadable: Bool = false,
                reason: String = "", cloudDevice: String = "", cloudSaved: String = "", localSaved: String = "") {
        self.id = id
        self.gameID = gameID
        self.gameTitle = gameTitle
        self.isUnreadable = isUnreadable
        self.reason = reason
        self.cloudDevice = cloudDevice
        self.cloudSaved = cloudSaved
        self.localSaved = localSaved
    }
}

public struct GameTile: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    /// One short line under the title, such as the version.
    public var subtitle: String
    public var version: String
    /// The game's 16:9 key art, such as its eShop banner. Covers, Cover Flow cards and the hero all use it.
    public var banner: Artwork?
    /// The square app icon beside metadata. Without a banner, also shown whole inside the 16:9 card.
    public var icon: Artwork?
    public var state: GameState
    /// Already localized, such as "Played today". Nil leaves the game out of Recently played.
    public var recentlyPlayed: String?
    /// The engine's manifest says it is a Switch 2 game: the detail view marks it and warns about its memory.
    public var isSwitch2: Bool
    /// True when the player has saved a custom cropped cover (`custom.jpg`) for this game.
    public var hasCustomCover: Bool
    public init(id: String, title: String, subtitle: String = "", banner: Artwork? = nil, icon: Artwork? = nil,
                state: GameState = .playable, recentlyPlayed: String? = nil, version: String = "", isSwitch2: Bool = false,
                hasCustomCover: Bool = false) {
        self.isSwitch2 = isSwitch2
        self.hasCustomCover = hasCustomCover
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.version = version
        self.banner = banner
        self.icon = icon
        self.state = state
        self.recentlyPlayed = recentlyPlayed
    }
}

public struct SettingOption: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    /// The label is a text of the game's launcher.json: it is shown in the player's language when the catalog has it.
    public init(_ value: String, _ label: String) { self.init(value, label, in: ShellStrings.bundle) }
    init(_ value: String, _ label: String, in bundle: Bundle) { id = value; self.label = ShellStrings.setting(label, bundle: bundle) }
    init(id: String, verbatimLabel: String) { self.id = id; self.label = verbatimLabel }
}

public enum SettingKind: Equatable, Sendable {
    case toggle(on: String, off: String)
    case choice([SettingOption])
    case range(min: Double, max: Double, step: Double, unit: String)
}

public struct SettingRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var note: String
    public var kind: SettingKind
    public var value: String
    /// The caller resolves dependencies and locks before supplying rows.
    public var enabled: Bool
    /// The value is the shell settings' choice, because the game has none of its own.
    public var fromShell: Bool
    /// The value comes from per-game `Documents/games/<title ID>/env.txt`, because the UI has no explicit choice.
    public var fromEnvFile: Bool
    /// The value differs from the game profile's tested default (#453): the row draws a small dot before its label.
    public var changed = false
    /// Label and note are texts of the game's launcher.json: shown in the player's language when the catalog has them.
    public init(id: String, label: String, note: String = "", kind: SettingKind, value: String, enabled: Bool = true, fromShell: Bool = false, fromEnvFile: Bool = false) {
        self.init(id: id, label: label, note: note, kind: kind, value: value, enabled: enabled, fromShell: fromShell, fromEnvFile: fromEnvFile, in: ShellStrings.bundle)
    }
    init(id: String, label: String, note: String = "", kind: SettingKind, value: String, enabled: Bool = true, fromShell: Bool = false, fromEnvFile: Bool = false, in bundle: Bundle) {
        self.id = id
        self.label = ShellStrings.setting(label, bundle: bundle)
        self.note = ShellStrings.setting(note, bundle: bundle)
        self.kind = kind
        self.value = value
        self.enabled = enabled
        self.fromShell = fromShell
        self.fromEnvFile = fromEnvFile
    }
}

public struct SettingSection: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var rows: [SettingRow]
    /// The id stays the section's name in launcher.json, the title is that name in the player's language when the catalog has it.
    public init(id: String, title: String, rows: [SettingRow]) { self.init(id: id, title: title, rows: rows, in: ShellStrings.bundle) }
    init(id: String, title: String, rows: [SettingRow], in bundle: Bundle) {
        self.id = id
        self.title = ShellStrings.setting(title, bundle: bundle)
        self.rows = rows
    }
}

public struct GameDetail: Identifiable, Equatable, Sendable {
    public var id: String { game.id }
    public var game: GameTile
    public var sections: [SettingSection]
    public var dataSource: String
    public var dataNote: String
    public var cloudSaves: String?
    public var cloudNote: String
    public var dlc: String
    public var hasModifiedSettings: Bool
    /// The data or cloud-saves folder is the shell settings' one, not one the player picked for this game.
    public var dataFromShell: Bool
    public var cloudFromShell: Bool
    /// The shell settings have a cloud-saves folder this game does not use now, so the game can follow it.
    public var cloudCanUseShell: Bool
    /// Readable timestamp label of the newest backup in `<appFolder>/save-backups/`, or nil when none exists.
    public var latestSaveBackup: String?
    /// Localized per-game play history summary ("14 hr, 25 min · Played 18 times"), or nil when never played.
    public var playSummary: String?
    /// Lightweight summary of this game's cheats for the Game Settings entry row.
    public var cheatsSummary: GameCheatsSummary?
    /// True when this game already has local save entries under `Documents/games/<titleID>/save[_device]`.
    public var hasLocalSave: Bool
    /// Optional localized summary of local save files and size (for example "3 files · 1.2 MB").
    public var localSaveSummary: String?
    /// Per-Switch LAN/hotspot save rows for this game (isolated by device ID).
    public var switchSaves: [SwitchGameRowState]
    public init(game: GameTile, sections: [SettingSection] = [], dataSource: String = "", dataNote: String = "",
                cloudSaves: String? = nil, cloudNote: String = "", dlc: String = "", hasModifiedSettings: Bool = false,
                dataFromShell: Bool = false, cloudFromShell: Bool = false, cloudCanUseShell: Bool = false,
                latestSaveBackup: String? = nil, playSummary: String? = nil, cheatsSummary: GameCheatsSummary? = nil,
                hasLocalSave: Bool = false, localSaveSummary: String? = nil,
                switchSaves: [SwitchGameRowState] = []) {
        self.game = game
        self.sections = sections
        self.dataSource = dataSource
        self.dataNote = dataNote
        self.cloudSaves = cloudSaves
        self.cloudNote = cloudNote
        self.dlc = dlc
        self.hasModifiedSettings = hasModifiedSettings
        self.dataFromShell = dataFromShell
        self.cloudFromShell = cloudFromShell
        self.cloudCanUseShell = cloudCanUseShell
        self.latestSaveBackup = latestSaveBackup
        self.playSummary = playSummary
        self.cheatsSummary = cheatsSummary
        self.hasLocalSave = hasLocalSave
        self.localSaveSummary = localSaveSummary
        self.switchSaves = switchSaves
    }
}

/// One day bar in the Activity Log's 14-day play chart (#1161).
public struct ActivityDayBar: Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var seconds: Double

    public init(id: String, label: String, seconds: Double) {
        self.id = id
        self.label = label
        self.seconds = seconds
    }
}

/// One game row in the Activity Log (#1161).
public struct ActivityGameEntry: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var game: GameTile?
    public var seconds: Double
    public var totalTime: String
    public var sessions: Int
    public var averageTime: String
    public var daysPlayed: Int
    public var firstPlayed: String
    public var lastPlayed: String
    public var lastPlayedDate: Date
    public var isInstalled: Bool

    public init(id: String, title: String, game: GameTile? = nil, seconds: Double, totalTime: String, sessions: Int,
                averageTime: String, daysPlayed: Int, firstPlayed: String, lastPlayed: String, lastPlayedDate: Date,
                isInstalled: Bool) {
        self.id = id
        self.title = title
        self.game = game
        self.seconds = seconds
        self.totalTime = totalTime
        self.sessions = sessions
        self.averageTime = averageTime
        self.daysPlayed = daysPlayed
        self.firstPlayed = firstPlayed
        self.lastPlayed = lastPlayed
        self.lastPlayedDate = lastPlayedDate
        self.isInstalled = isInstalled
    }
}

/// Presentation-ready Activity Log snapshot supplied by `ShellHost` (#1161).
public struct ActivityLogSnapshot: Equatable, Sendable {
    public var totalTime: String
    public var totalSeconds: Double
    public var totalSessions: Int
    public var activeDaysCount: Int
    public var gamesPlayedCount: Int
    public var activeDayKeys: Set<String>
    public var recentDays: [ActivityDayBar]
    public var entries: [ActivityGameEntry]
    public var referenceDate: Date

    public init(totalTime: String, totalSeconds: Double, totalSessions: Int, activeDaysCount: Int, gamesPlayedCount: Int,
                activeDayKeys: Set<String>, recentDays: [ActivityDayBar], entries: [ActivityGameEntry], referenceDate: Date) {
        self.totalTime = totalTime
        self.totalSeconds = totalSeconds
        self.totalSessions = totalSessions
        self.activeDaysCount = activeDaysCount
        self.gamesPlayedCount = gamesPlayedCount
        self.activeDayKeys = activeDayKeys
        self.recentDays = recentDays
        self.entries = entries
        self.referenceDate = referenceDate
    }

    public static let empty = ActivityLogSnapshot(
        totalTime: "0m",
        totalSeconds: 0,
        totalSessions: 0,
        activeDaysCount: 0,
        gamesPlayedCount: 0,
        activeDayKeys: [],
        recentDays: [],
        entries: [],
        referenceDate: Date(timeIntervalSinceReferenceDate: 0)
    )
}

public struct ControllerInfo: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var player: String
    /// Nil means the controller does not report battery level.
    public var batteryPercent: Int?
    public var charging: Bool
    public init(id: String, name: String, player: String, batteryPercent: Int? = nil, charging: Bool = false) {
        self.id = id
        self.name = name
        self.player = player
        self.batteryPercent = batteryPercent
        self.charging = charging
    }
}

/// Which kind of controller a family of glyphs belongs to, from GameController's `productCategory`.
/// The buttons are read by label, as on the Mac: GameController's buttonA is the cross on a PlayStation controller,
/// A at the bottom on an Xbox controller and A on the right on a Nintendo controller, so each confirms with its own.
public enum ControllerFamily: Equatable, Sendable {
    case xbox, playStation, nintendo, neutral
    public init(productCategory: String?) {
        let c = (productCategory ?? "").lowercased().replacingOccurrences(of: "-", with: "")
        if c.contains("dual") || c.contains("playstation") { self = .playStation }
        else if c.contains("xbox") { self = .xbox }
        else if c.contains("nintendo") || c.contains("switch") || c.contains("joycon") { self = .nintendo }
        else { self = .neutral }
    }
}

/// What sent the last input, so the hints show that device's own glyphs.
public enum InputDevice: Equatable, Sendable {
    case controller(ControllerFamily)
    case keyboard
}

/// One event from the host's input adapter: a press, or a button or direction let go. `sequence` orders them.
public struct ShellInput: Equatable, Sendable {
    /// shellSettings: the shell's own settings (the gear), on the controller's Options button (#1129).
    public enum Action: Sendable { case up, down, left, right, activate, back, settings, controllers, shellSettings }
    public var sequence: Int
    public var action: Action
    public var device: InputDevice
    /// The button or direction of `action` came up. Nothing acts on it; it only restarts the window for the system's
    /// echo of a controller button (`SystemEchoWindow`).
    public var released: Bool
    public init(sequence: Int, action: Action, device: InputDevice = .controller(.neutral), released: Bool = false) {
        self.sequence = sequence
        self.action = action
        self.device = device
        self.released = released
    }
}

/// The host's input events in order, the last `kept` of them. The host appends each press and release; the library acts
/// on every event it has not seen yet. One value would keep only the last event written between two view updates, so a
/// press could be lost, or a release, which left a button counted as held (`SystemEchoWindow`).
public struct ShellInputLog: Equatable, Sendable {
    public static let kept = 64
    public private(set) var events: [ShellInput] = []
    public init() {}
    /// The sequence of the last event, 0 with none yet.
    public var last: Int { events.last?.sequence ?? 0 }
    public mutating func append(_ action: ShellInput.Action, device: InputDevice = .controller(.neutral), released: Bool = false) {
        events.append(ShellInput(sequence: last + 1, action: action, device: device, released: released))
        if events.count > Self.kept { events.removeFirst(events.count - Self.kept) }
    }
    /// The events after `sequence`, oldest first.
    public func since(_ sequence: Int) -> [ShellInput] { events.filter { $0.sequence > sequence } }
}

/// A controller element the button test lights up, named by its place on an Xbox controller (GameController's names).
public enum PadElement: String, CaseIterable, Sendable {
    case a, b, x, y, leftBumper, rightBumper, leftTrigger, rightTrigger, leftStick, rightStick, view, menu, home, up, down, left, right
}

/// A controller's whole state for the button test: what is held, the sticks from -1 to 1 (up is positive) and the
/// triggers from 0 to 1. The host sends it only while the test is open.
public struct PadSnapshot: Equatable, Sendable {
    public var name: String
    public var pressed: Set<PadElement>
    public var leftStick: CGPoint
    public var rightStick: CGPoint
    public var leftTrigger: Double
    public var rightTrigger: Double
    public init(name: String = "", pressed: Set<PadElement> = [], leftStick: CGPoint = .zero, rightStick: CGPoint = .zero,
                leftTrigger: Double = 0, rightTrigger: Double = 0) {
        self.name = name
        self.pressed = pressed
        self.leftStick = leftStick
        self.rightStick = rightStick
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
    }
}

/// All effects leave the package through these closures. The game ID is always explicit.
public struct ShellActions {
    public var onSelect: (String) -> Void
    public var onPlay: (String) -> Void
    public var onChange: (_ gameID: String, _ settingID: String, _ value: String) -> Void
    public var onPickGameData: (String) -> Void
    public var onUseAppData: (String) -> Void
    public var onPickCloudSaves: (String) -> Void
    public var onDisableCloudSaves: (String) -> Void
    public var onResetDefaults: (String) -> Void
    public var onShowLog: (String) -> Void
    public var onAppUpdate: () -> Void
    public var onBack: () -> Void
    public var onPickShellData: () -> Void
    public var onPickShellCloud: () -> Void
    public var onUseShellCloud: (String) -> Void
    public var onClearShellData: () -> Void
    public var onClearShellCloud: () -> Void
    public var onGlobalPadMapChange: (String, String) -> Void
    public var onGlobalPadMapReset: () -> Void
    public var onGlobalKeyMapChange: (String, String) -> Void
    public var onGlobalKeyMapReset: () -> Void
    public var onSelectPlayer: (Int) -> Void
    public var onCreatePlayer: (String) -> Bool
    public var onRenamePlayer: (Int, String) -> Bool
    public var onRemovePlayer: (Int) -> Void
    /// The button test opened (true) or closed: the host sends `PadSnapshot`s only in between.
    public var onButtonTest: (Bool) -> Void
    /// Toggles `DM_PAD_MERGE` so every connected controller and touch controls drive player 1 together.
    public var onPadMergeChange: (Bool) -> Void
    /// Restores the newest backup in `<appFolder>/save-backups/` for `gameID` after backing up the current local save.
    public var onRestoreSaveBackup: (String) -> Void
    /// Deletes the game's data on this device and takes it off the list. `saves`: its saves go too.
    public var onDeleteGame: (_ gameID: String, _ saves: Bool) -> Void
    /// Opens the system Game Controller settings (or fallback app settings) to configure Home Button Override.
    public var onOpenHomeButtonSettings: () -> Void
    /// Copies the game's Apple Shortcuts `nx2apple://launch?id=...` deep-link URL to the clipboard.
    public var onCopyShortcutURL: ((String) -> Void)?
    /// Saves a square game icon to Photos, copies the title, and opens Shortcuts to add a Home Screen icon.
    public var onAddToHomeScreen: (@MainActor (String) async -> Bool)?
    /// Saves a square game icon to Photos, copies the title, optionally starts the floating PiP step guide, and opens Shortcuts.
    public var onAddToHomeScreenWithGuide: (@MainActor (String, Bool) async -> Bool)?
    /// Pre-warms the floating PiP step guide when the Add to Home Screen sheet opens.
    public var onPrepareHomeScreenGuide: (@MainActor (String) -> Void)?
    /// Releases a pre-warmed floating PiP step guide if the sheet closes without launching Shortcuts.
    public var onCancelPreparedHomeScreenGuide: (@MainActor () -> Void)?
    /// Persists a user-cropped 16:9 JPEG cover for `gameID` and refreshes its artwork.
    public var onSaveCustomCover: ((_ gameID: String, _ jpegData: Data) -> Void)?
    /// Removes the user's custom cover for `gameID` and restores the default banner/icon.
    public var onResetCustomCover: ((_ gameID: String) -> Void)?
    /// Opens the system file picker for a `.p12` / `.pfx` certificate file and stages it in the host.
    public var onPickSideloadCertificateFile: (@MainActor () async -> SideloadCertificatePickResult)?
    /// Validates and saves the staged `.p12` certificate using `password`; returns nil on success or a localized error message.
    public var onConfirmSideloadCertificatePassword: (@MainActor (_ password: String) async -> String?)?
    /// Discards any staged `.p12` bytes when the password prompt is dismissed.
    public var onCancelSideloadCertificateImport: (@MainActor () -> Void)?
    /// Removes the stored sideload `.p12` certificate from Keychain.
    public var onRemoveSideloadCertificate: (@MainActor () -> Void)?
    /// Loads the current cheats snapshot for `gameID` (synchronous fallback for previews/tests).
    public var onLoadCheats: ((_ gameID: String) -> GameCheatsSnapshot)?
    /// Loads the current cheats snapshot for `gameID` off the main thread.
    public var onLoadCheatsAsync: (@MainActor (_ gameID: String) async -> GameCheatsSnapshot)?
    /// Sets the per-game cheats master switch (`.cheats-off-<TID>`) and returns the refreshed snapshot.
    public var onToggleCheatMaster: ((_ gameID: String, _ on: Bool) -> GameCheatsSnapshot)?
    /// Sets the per-game cheats master switch off the main thread and returns the refreshed snapshot.
    public var onToggleCheatMasterAsync: (@MainActor (_ gameID: String, _ on: Bool) async -> GameCheatsSnapshot)?
    /// Toggles one switchable cheat entry in `<BID>.enabled` and returns the refreshed snapshot.
    public var onToggleCheatEntry: ((_ gameID: String, _ key: String, _ on: Bool) -> GameCheatsSnapshot)?
    /// Toggles one switchable cheat entry off the main thread and returns the refreshed snapshot.
    public var onToggleCheatEntryAsync: (@MainActor (_ gameID: String, _ key: String, _ on: Bool) async -> GameCheatsSnapshot)?
    /// Opens the system file picker to import a `.txt` cheat file for `gameID`.
    public var onImportCheatFile: (@MainActor (_ gameID: String) async -> CheatImportOutcome)?
    /// Confirms saving a build-mismatched `.txt` file under the game's current build ID.
    public var onConfirmMismatchCheatImport: ((_ gameID: String, _ token: String) -> CheatImportOutcome)?
    /// Confirms saving a build-mismatched `.txt` file off the main thread.
    public var onConfirmMismatchCheatImportAsync: (@MainActor (_ gameID: String, _ token: String) async -> CheatImportOutcome)?
    /// Discards any staged build-mismatched cheat file import.
    public var onCancelMismatchCheatImport: ((_ gameID: String) -> Void)?
    /// Dismisses the 30-second crash guard fuse alert for `gameID` and returns the refreshed snapshot.
    public var onDismissCheatFuseAlert: ((_ gameID: String) -> GameCheatsSnapshot)?
    /// Dismisses the 30-second crash guard fuse alert off the main thread and returns the refreshed snapshot.
    public var onDismissCheatFuseAlertAsync: (@MainActor (_ gameID: String) async -> GameCheatsSnapshot)?
    /// Fetches online cheats for `gameID` and returns the refreshed snapshot, fetch receipt, or interactive preview.
    public var onFetchCheats: (@MainActor (_ gameID: String) async -> CheatFetchOutcome)?
    /// Merges non-duplicate online cheats from `preview` into the game's existing cheat file after backup.
    public var onMergeOnlineCheats: (@MainActor (_ gameID: String, _ preview: GameCheatOnlinePreview) async -> CheatOnlineApplyOutcome)?
    /// Replaces the game's existing cheat file with `preview.onlineText` after backup.
    public var onReplaceOnlineCheats: (@MainActor (_ gameID: String, _ preview: GameCheatOnlinePreview) async -> CheatOnlineApplyOutcome)?
    /// Deletes the current cheat file for `gameID` and prevents bundled re-seeding.
    public var onDeleteCheatFile: ((_ gameID: String) -> GameCheatsSnapshot)?
    /// Deletes the current cheat file off the main thread and prevents bundled re-seeding.
    public var onDeleteCheatFileAsync: (@MainActor (_ gameID: String) async -> GameCheatsSnapshot)?
    /// Opens the Files picker to select and preflight a save folder, `.zip` archive, or individual save file.
    public var onPickSaveImport: (@MainActor (_ gameID: String) async -> SaveImportPreviewOutcome)?
    /// Commits a previously preflighted save import with the player's chosen replace/merge mode.
    public var onConfirmSaveImport: (@MainActor (_ gameID: String, _ token: String, _ mode: SaveImportMode) async -> SaveImportCommitOutcome)?
    /// Releases any staged save import preview when cancelled or dismissed.
    public var onCancelSaveImport: ((_ gameID: String, _ token: String) -> Void)?
    /// Packs the game's local save as a JKSV-compatible `.zip` and opens the system share/export sheet.
    public var onExportSave: (@MainActor (_ gameID: String) async -> SaveExportOutcome)?
    /// Scans LAN and Personal Hotspot (`172.20.10.x`) for Switch consoles running NXSaveSync.
    public var onDiscoverSwitches: (@MainActor () async -> Void)?
    /// Adds or updates a Switch console pairing record (device ID + 64-hex link key). Returns nil on success or a localized error.
    public var onSaveSwitchDevice: (@MainActor (_ deviceID: String, _ name: String, _ host: String, _ linkKeyHex: String) async -> String?)?
    /// Removes a paired Switch console from the local device registry.
    public var onRemoveSwitchDevice: (@MainActor (_ deviceID: String) async -> Void)?
    /// Queries all registered Switch consoles for `gameID` and updates per-device save rows.
    public var onRefreshSwitchSaves: (@MainActor (_ gameID: String) async -> Void)?
    /// Pulls a save directly from one Switch console to this iOS device (backing up any existing local save first).
    public var onPullSwitchToLocal: (@MainActor (_ gameID: String, _ deviceID: String) async -> SwitchSyncActionOutcome)?
    /// Pushes this iOS device's local save directly to one Switch console with CAS verification.
    public var onPushLocalToSwitch: (@MainActor (_ gameID: String, _ deviceID: String) async -> SwitchSyncActionOutcome)?
    /// Syncs a Switch console through the local isolated relay into the single iCloud `save.dmsync` file.
    /// Carries the dialog's bound cloud/Switch snapshot hashes for conflict resolutions (CR-09).
    public var onRelaySyncSwitchWithCloud: (@MainActor (_ gameID: String, _ deviceID: String, _ preferSwitch: Bool?, _ expectedCloudHash: String?, _ expectedSwitchHash: String?) async -> SwitchSyncActionOutcome)?
    /// R2-02: Receives the full immutable authorization snapshot frozen before presenting the confirmation sheet for re-verification inside the save lock.
    public var onExecuteSwitchManualAction: (@MainActor (_ gameID: String, _ request: SwitchManualActionRequest) async -> SwitchSyncActionOutcome)?
    /// R3-01: Notifies the host immediately when the foreground auto-sync toggle changes so active tokens invalidate.
    public var onAutoSyncSwitchChanged: (@MainActor (_ enabled: Bool) -> Void)?
    /// Syncs paired Switch devices and keys (consumes Mac seed and merges with iCloud).
    public var onSyncSwitchDevices: (@MainActor () async -> Void)?
    /// Copies the Switch sync key to the clipboard (kept for signature compatibility; button removed from UI).
    public var onCopySwitchLinkKey: (@MainActor (_ keyHex: String) -> Void)?
    /// Renames a paired Switch and syncs to the iCloud manifest.
    public var onRenameSwitchDevice: (@MainActor (_ deviceID: String, _ newName: String) async -> String?)?
    /// Starts a WarpPoint v2 encrypted mutual pairing request (caller pre-generates requestID to support in-flight cancellation).
    public var onStartSwitchPairing: (@MainActor (_ target: SwitchNearbySummary, _ requestID: String) async -> SwitchPairingStartResult)?
    /// Polls WarpPoint pairing status and saves/syncs credentials once approved.
    public var onPollSwitchPairing: (@MainActor (_ target: SwitchNearbySummary, _ requestID: String) async -> SwitchPairingPollResult)?
    /// Cancels the active pending WarpPoint pairing request.
    public var onCancelSwitchPairing: (@MainActor (_ target: SwitchNearbySummary, _ requestID: String) async -> Void)?
    /// Scans the global iCloud saves folder and intersects with a paired Switch before confirming overwrites.
    public var onPreviewPullCloudToSwitch: (@MainActor (_ deviceID: String) async -> SwitchCloudPullPreviewResult)?
    /// Executes a confirmed one-way iCloud -> Switch pull with local backups and CAS verification.
    public var onExecutePullCloudToSwitch: (@MainActor (_ plan: SwitchCloudPullPlan, _ onProgress: @MainActor @Sendable (Int, Int, String) -> Void) async -> SwitchCloudPullExecutionResult)?

    public var supportsHomeScreen: Bool {
        onAddToHomeScreenWithGuide != nil || onAddToHomeScreen != nil || onCopyShortcutURL != nil
    }

    public var supportsCustomCover: Bool {
        onSaveCustomCover != nil
    }

    public var supportsSideloadCertificate: Bool {
        onPickSideloadCertificateFile != nil && onConfirmSideloadCertificatePassword != nil
    }

    public var supportsCheats: Bool {
        onLoadCheatsAsync != nil || onLoadCheats != nil
    }

    public var supportsSaves: Bool {
        onPickSaveImport != nil || onExportSave != nil
    }

    public var supportsSwitchSync: Bool {
        onDiscoverSwitches != nil || onStartSwitchPairing != nil || onRefreshSwitchSaves != nil
    }

    public init(onSelect: @escaping (String) -> Void = { _ in }, onPlay: @escaping (String) -> Void = { _ in },
                onChange: @escaping (String, String, String) -> Void = { _, _, _ in },
                onPickGameData: @escaping (String) -> Void = { _ in }, onUseAppData: @escaping (String) -> Void = { _ in },
                onPickCloudSaves: @escaping (String) -> Void = { _ in }, onDisableCloudSaves: @escaping (String) -> Void = { _ in },
                onResetDefaults: @escaping (String) -> Void = { _ in }, onShowLog: @escaping (String) -> Void = { _ in },
                onAppUpdate: @escaping () -> Void = {}, onBack: @escaping () -> Void = {},
                onPickShellData: @escaping () -> Void = {}, onPickShellCloud: @escaping () -> Void = {},
                onUseShellCloud: @escaping (String) -> Void = { _ in }, onClearShellData: @escaping () -> Void = {},
                onClearShellCloud: @escaping () -> Void = {},
                onGlobalPadMapChange: @escaping (String, String) -> Void = { _, _ in },
                onGlobalPadMapReset: @escaping () -> Void = {},
                onGlobalKeyMapChange: @escaping (String, String) -> Void = { _, _ in },
                onGlobalKeyMapReset: @escaping () -> Void = {},
                onSelectPlayer: @escaping (Int) -> Void = { _ in },
                onCreatePlayer: @escaping (String) -> Bool = { _ in false },
                onRenamePlayer: @escaping (Int, String) -> Bool = { _, _ in false },
                onRemovePlayer: @escaping (Int) -> Void = { _ in },
                onButtonTest: @escaping (Bool) -> Void = { _ in },
                onPadMergeChange: @escaping (Bool) -> Void = { _ in },
                onRestoreSaveBackup: @escaping (String) -> Void = { _ in },
                onDeleteGame: @escaping (String, Bool) -> Void = { _, _ in },
                onOpenHomeButtonSettings: @escaping () -> Void = {},
                onCopyShortcutURL: ((String) -> Void)? = nil,
                onAddToHomeScreen: (@MainActor (String) async -> Bool)? = nil,
                onAddToHomeScreenWithGuide: (@MainActor (String, Bool) async -> Bool)? = nil,
                onPrepareHomeScreenGuide: (@MainActor (String) -> Void)? = nil,
                onCancelPreparedHomeScreenGuide: (@MainActor () -> Void)? = nil,
                onSaveCustomCover: ((_ gameID: String, _ jpegData: Data) -> Void)? = nil,
                onResetCustomCover: ((_ gameID: String) -> Void)? = nil,
                onPickSideloadCertificateFile: (@MainActor () async -> SideloadCertificatePickResult)? = nil,
                onConfirmSideloadCertificatePassword: (@MainActor (_ password: String) async -> String?)? = nil,
                onCancelSideloadCertificateImport: (@MainActor () -> Void)? = nil,
                onRemoveSideloadCertificate: (@MainActor () -> Void)? = nil,
                onLoadCheats: ((_ gameID: String) -> GameCheatsSnapshot)? = nil,
                onLoadCheatsAsync: (@MainActor (_ gameID: String) async -> GameCheatsSnapshot)? = nil,
                onToggleCheatMaster: ((_ gameID: String, _ on: Bool) -> GameCheatsSnapshot)? = nil,
                onToggleCheatMasterAsync: (@MainActor (_ gameID: String, _ on: Bool) async -> GameCheatsSnapshot)? = nil,
                onToggleCheatEntry: ((_ gameID: String, _ key: String, _ on: Bool) -> GameCheatsSnapshot)? = nil,
                onToggleCheatEntryAsync: (@MainActor (_ gameID: String, _ key: String, _ on: Bool) async -> GameCheatsSnapshot)? = nil,
                onImportCheatFile: (@MainActor (_ gameID: String) async -> CheatImportOutcome)? = nil,
                onConfirmMismatchCheatImport: ((_ gameID: String, _ token: String) -> CheatImportOutcome)? = nil,
                onConfirmMismatchCheatImportAsync: (@MainActor (_ gameID: String, _ token: String) async -> CheatImportOutcome)? = nil,
                onCancelMismatchCheatImport: ((_ gameID: String) -> Void)? = nil,
                onDismissCheatFuseAlert: ((_ gameID: String) -> GameCheatsSnapshot)? = nil,
                onDismissCheatFuseAlertAsync: (@MainActor (_ gameID: String) async -> GameCheatsSnapshot)? = nil,
                onFetchCheats: (@MainActor (_ gameID: String) async -> CheatFetchOutcome)? = nil,
                onMergeOnlineCheats: (@MainActor (_ gameID: String, _ preview: GameCheatOnlinePreview) async -> CheatOnlineApplyOutcome)? = nil,
                onReplaceOnlineCheats: (@MainActor (_ gameID: String, _ preview: GameCheatOnlinePreview) async -> CheatOnlineApplyOutcome)? = nil,
                onDeleteCheatFile: ((_ gameID: String) -> GameCheatsSnapshot)? = nil,
                onDeleteCheatFileAsync: (@MainActor (_ gameID: String) async -> GameCheatsSnapshot)? = nil,
                onPickSaveImport: (@MainActor (_ gameID: String) async -> SaveImportPreviewOutcome)? = nil,
                onConfirmSaveImport: (@MainActor (_ gameID: String, _ token: String, _ mode: SaveImportMode) async -> SaveImportCommitOutcome)? = nil,
                onCancelSaveImport: ((_ gameID: String, _ token: String) -> Void)? = nil,
                onExportSave: (@MainActor (_ gameID: String) async -> SaveExportOutcome)? = nil,
                onDiscoverSwitches: (@MainActor () async -> Void)? = nil,
                onSaveSwitchDevice: (@MainActor (_ deviceID: String, _ name: String, _ host: String, _ linkKeyHex: String) async -> String?)? = nil,
                onRemoveSwitchDevice: (@MainActor (_ deviceID: String) async -> Void)? = nil,
                onRefreshSwitchSaves: (@MainActor (_ gameID: String) async -> Void)? = nil,
                onPullSwitchToLocal: (@MainActor (_ gameID: String, _ deviceID: String) async -> SwitchSyncActionOutcome)? = nil,
                onPushLocalToSwitch: (@MainActor (_ gameID: String, _ deviceID: String) async -> SwitchSyncActionOutcome)? = nil,
                onRelaySyncSwitchWithCloud: (@MainActor (_ gameID: String, _ deviceID: String, _ preferSwitch: Bool?, _ expectedCloudHash: String?, _ expectedSwitchHash: String?) async -> SwitchSyncActionOutcome)? = nil,
                onExecuteSwitchManualAction: (@MainActor (_ gameID: String, _ request: SwitchManualActionRequest) async -> SwitchSyncActionOutcome)? = nil,
                onAutoSyncSwitchChanged: (@MainActor (_ enabled: Bool) -> Void)? = nil,
                onSyncSwitchDevices: (@MainActor () async -> Void)? = nil,
                onCopySwitchLinkKey: (@MainActor (_ keyHex: String) -> Void)? = nil,
                onRenameSwitchDevice: (@MainActor (_ deviceID: String, _ newName: String) async -> String?)? = nil,
                onStartSwitchPairing: (@MainActor (_ target: SwitchNearbySummary, _ requestID: String) async -> SwitchPairingStartResult)? = nil,
                onPollSwitchPairing: (@MainActor (_ target: SwitchNearbySummary, _ requestID: String) async -> SwitchPairingPollResult)? = nil,
                onCancelSwitchPairing: (@MainActor (_ target: SwitchNearbySummary, _ requestID: String) async -> Void)? = nil,
                onPreviewPullCloudToSwitch: (@MainActor (_ deviceID: String) async -> SwitchCloudPullPreviewResult)? = nil,
                onExecutePullCloudToSwitch: (@MainActor (_ plan: SwitchCloudPullPlan, _ onProgress: @MainActor @Sendable (Int, Int, String) -> Void) async -> SwitchCloudPullExecutionResult)? = nil) {
        self.onSelect = onSelect
        self.onPlay = onPlay
        self.onChange = onChange
        self.onPickGameData = onPickGameData
        self.onUseAppData = onUseAppData
        self.onPickCloudSaves = onPickCloudSaves
        self.onDisableCloudSaves = onDisableCloudSaves
        self.onResetDefaults = onResetDefaults
        self.onShowLog = onShowLog
        self.onAppUpdate = onAppUpdate
        self.onBack = onBack
        self.onPickShellData = onPickShellData
        self.onPickShellCloud = onPickShellCloud
        self.onUseShellCloud = onUseShellCloud
        self.onClearShellData = onClearShellData
        self.onClearShellCloud = onClearShellCloud
        self.onGlobalPadMapChange = onGlobalPadMapChange
        self.onGlobalPadMapReset = onGlobalPadMapReset
        self.onGlobalKeyMapChange = onGlobalKeyMapChange
        self.onGlobalKeyMapReset = onGlobalKeyMapReset
        self.onSelectPlayer = onSelectPlayer
        self.onCreatePlayer = onCreatePlayer
        self.onRenamePlayer = onRenamePlayer
        self.onRemovePlayer = onRemovePlayer
        self.onButtonTest = onButtonTest
        self.onPadMergeChange = onPadMergeChange
        self.onRestoreSaveBackup = onRestoreSaveBackup
        self.onDeleteGame = onDeleteGame
        self.onOpenHomeButtonSettings = onOpenHomeButtonSettings
        self.onCopyShortcutURL = onCopyShortcutURL
        self.onAddToHomeScreen = onAddToHomeScreen
        self.onAddToHomeScreenWithGuide = onAddToHomeScreenWithGuide
        self.onPrepareHomeScreenGuide = onPrepareHomeScreenGuide
        self.onCancelPreparedHomeScreenGuide = onCancelPreparedHomeScreenGuide
        self.onSaveCustomCover = onSaveCustomCover
        self.onResetCustomCover = onResetCustomCover
        self.onPickSideloadCertificateFile = onPickSideloadCertificateFile
        self.onConfirmSideloadCertificatePassword = onConfirmSideloadCertificatePassword
        self.onCancelSideloadCertificateImport = onCancelSideloadCertificateImport
        self.onRemoveSideloadCertificate = onRemoveSideloadCertificate
        self.onLoadCheats = onLoadCheats
        self.onLoadCheatsAsync = onLoadCheatsAsync
        self.onToggleCheatMaster = onToggleCheatMaster
        self.onToggleCheatMasterAsync = onToggleCheatMasterAsync
        self.onToggleCheatEntry = onToggleCheatEntry
        self.onToggleCheatEntryAsync = onToggleCheatEntryAsync
        self.onImportCheatFile = onImportCheatFile
        self.onConfirmMismatchCheatImport = onConfirmMismatchCheatImport
        self.onConfirmMismatchCheatImportAsync = onConfirmMismatchCheatImportAsync
        self.onCancelMismatchCheatImport = onCancelMismatchCheatImport
        self.onDismissCheatFuseAlert = onDismissCheatFuseAlert
        self.onDismissCheatFuseAlertAsync = onDismissCheatFuseAlertAsync
        self.onFetchCheats = onFetchCheats
        self.onMergeOnlineCheats = onMergeOnlineCheats
        self.onReplaceOnlineCheats = onReplaceOnlineCheats
        self.onDeleteCheatFile = onDeleteCheatFile
        self.onDeleteCheatFileAsync = onDeleteCheatFileAsync
        self.onPickSaveImport = onPickSaveImport
        self.onConfirmSaveImport = onConfirmSaveImport
        self.onCancelSaveImport = onCancelSaveImport
        self.onExportSave = onExportSave
        self.onDiscoverSwitches = onDiscoverSwitches
        self.onSaveSwitchDevice = onSaveSwitchDevice
        self.onRemoveSwitchDevice = onRemoveSwitchDevice
        self.onRefreshSwitchSaves = onRefreshSwitchSaves
        self.onPullSwitchToLocal = onPullSwitchToLocal
        self.onPushLocalToSwitch = onPushLocalToSwitch
        self.onRelaySyncSwitchWithCloud = onRelaySyncSwitchWithCloud
        self.onExecuteSwitchManualAction = onExecuteSwitchManualAction
        self.onAutoSyncSwitchChanged = onAutoSyncSwitchChanged
        self.onSyncSwitchDevices = onSyncSwitchDevices
        self.onCopySwitchLinkKey = onCopySwitchLinkKey
        self.onRenameSwitchDevice = onRenameSwitchDevice
        self.onStartSwitchPairing = onStartSwitchPairing
        self.onPollSwitchPairing = onPollSwitchPairing
        self.onCancelSwitchPairing = onCancelSwitchPairing
        self.onPreviewPullCloudToSwitch = onPreviewPullCloudToSwitch
        self.onExecutePullCloudToSwitch = onExecutePullCloudToSwitch
    }
}
