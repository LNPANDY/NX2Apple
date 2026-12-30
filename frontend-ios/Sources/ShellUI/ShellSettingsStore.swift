import Foundation

/// The shell-level settings, one suite shared by every game: the game-data folder, the cloud-saves folder,
/// the default performance HUD and the touch controls. A game's own settings and bookmarks win over these, and
/// these win over the built-in defaults (ShellSettingsStore priority: game > shell > built-in).
public final class ShellSettingsStore: @unchecked Sendable {
    public static let padMapKey = "padMap"
    public static let keyMapKey = "keyMap"
    public static let padMergeKey = "padMerge"
    public static let audioMixKey = "audioMix"
    public static let playersKey = "players.list"
    public static let activePlayerSlotKey = "players.activeSlot"
    public static let stickDeadzoneLeftKey = "stickDeadzoneLeft"
    public static let stickDeadzoneRightKey = "stickDeadzoneRight"
    public static let menuButtonKey = "menuButton"
    public static let rumbleGainKey = "rumbleGain"
    public static let viewportCustomKey = "viewportCustom"
    public static let viewportScaleKey = "viewportScale"
    public static let viewportXKey = "viewportX"
    public static let viewportYKey = "viewportY"
    public static let stickDeadzoneOptions = ["default", "0", "5", "10", "15", "20", "25", "30", "40", "50"]
    public static let menuButtonOptions = ["dim", "fade", "off"]
    public static let rumbleGainRange: ClosedRange<Double> = 0...16
    public static let suiteName = "shell-settings"
    public static let dataFolderKey = "globalDataBookmark"
    public static let cloudSavesKey = "globalCloudSavesBookmark"
    public static let performanceHUDKey = "performanceHUD"       // true/false; a game's own row wins when set
    public static let showFPSKey = "showFPS"                   // true/false; a game's own row wins when set
    public static let dataFolderNameKey = "globalDataFolderName"
    public static let cloudSavesNameKey = "globalCloudSavesFolderName"
    public static let touchSizeKey = "touchSize"                 // small, medium or large: DM_TOUCH_SIZE (landscape)
    /// The touch controls' sizes, as the engine reads DM_TOUCH_SIZE. Medium is the built-in size and is never stored.
    public static let touchSizes = ["small", "medium", "large"]
    public static let touchStickKey = "touchStick"               // corner, higher or inward: DM_TOUCH_STICK (landscape)
    /// Where the left stick sits, as the engine reads DM_TOUCH_STICK. The corner is the built-in place and is never stored.
    public static let touchStickPlaces = ["corner", "higher", "inward"]
    public static let touchModeKey = "touchMode"                 // 2d/3d for landscape, separate from saved positions
    public static let touchSizePortraitKey = "touchSizePortrait"
    public static let touchStickPortraitKey = "touchStickPortrait"
    public static let touchModePortraitKey = "touchModePortrait"
    public static let touchOrientationMigratedKey = "touchOrientationMigrated"
    public static let touchLayoutKey = "touchLayout"             // the player's arrangement: DM_TOUCH_LAYOUT for every game
    public static let landscapeLibraryModeKey = "landscapeLibraryMode"
    public static let signingExpiryReminderKey = "signingExpiryReminderEnabled"
    public static let dismissedSigningExpiryEpochKey = "dismissedSigningExpiryEpoch"

    public enum LandscapeLibraryMode: String, Equatable, Sendable {
        case coverFlow
        case grid
    }

    public enum TouchOrientation: String, CaseIterable, Sendable {
        case landscape, portrait
    }

    public struct TouchOrientationConfig: Equatable, Sendable {
        public var size: String
        public var stick: String
        public var mode: String
        public static let `default` = TouchOrientationConfig(size: "medium", stick: "corner", mode: "3d")
        public init(size: String = "medium", stick: String = "corner", mode: String = "3d") {
            self.size = ShellSettingsStore.touchSizes.contains(size) ? size : "medium"
            self.stick = ShellSettingsStore.touchStickPlaces.contains(stick) ? stick : "corner"
            self.mode = mode == "2d" ? "2d" : "3d"
        }
    }

    /// The store the app reads and writes. Tests and previews swap it.
    nonisolated(unsafe) public static var current = ShellSettingsStore()

    /// The suite itself, so the host keeps the folder bookmarks in it with its `BookmarkStore`.
    public let defaults: UserDefaults

    public init(defaults: UserDefaults = UserDefaults(suiteName: ShellSettingsStore.suiteName) ?? .standard) {
        self.defaults = defaults
        migrateOrientationSettingsIfNeeded()
    }

    private func migrateOrientationSettingsIfNeeded() {
        guard !defaults.bool(forKey: Self.touchOrientationMigratedKey) else { return }
        let hasLegacy = [Self.touchSizeKey, Self.touchStickKey, Self.touchModeKey].contains { defaults.object(forKey: $0) != nil }
        let hasPortrait = [Self.touchSizePortraitKey, Self.touchStickPortraitKey, Self.touchModePortraitKey].contains { defaults.object(forKey: $0) != nil }
        guard hasLegacy else { return }
        if !hasPortrait {
            if let s = defaults.string(forKey: Self.touchSizeKey), Self.touchSizes.contains(s) {
                defaults.set(s, forKey: Self.touchSizePortraitKey)
            }
            if let st = defaults.string(forKey: Self.touchStickKey), Self.touchStickPlaces.contains(st) {
                defaults.set(st, forKey: Self.touchStickPortraitKey)
            }
            if let m = defaults.string(forKey: Self.touchModeKey), m == "2d" || m == "3d" {
                defaults.set(m, forKey: Self.touchModePortraitKey)
            }
        }
        defaults.set(true, forKey: Self.touchOrientationMigratedKey)
    }

    private func markOrientationMigrated() {
        if !defaults.bool(forKey: Self.touchOrientationMigratedKey) {
            defaults.set(true, forKey: Self.touchOrientationMigratedKey)
        }
    }

    private static func sizeKey(for orientation: TouchOrientation) -> String {
        orientation == .landscape ? touchSizeKey : touchSizePortraitKey
    }

    private static func stickKey(for orientation: TouchOrientation) -> String {
        orientation == .landscape ? touchStickKey : touchStickPortraitKey
    }

    private static func modeKey(for orientation: TouchOrientation) -> String {
        orientation == .landscape ? touchModeKey : touchModePortraitKey
    }

    public var dataBookmark: Data? { defaults.data(forKey: Self.dataFolderKey) }
    public var cloudSavesBookmark: Data? { defaults.data(forKey: Self.cloudSavesKey) }
    /// The folders' names for the page, written by the host when the player picks them.
    public var dataFolderName: String? { defaults.string(forKey: Self.dataFolderNameKey) }
    public var cloudSavesFolderName: String? { defaults.string(forKey: Self.cloudSavesNameKey) }
    public var performanceHUD: Bool? {   // nil: no shell-level choice, the game's own row decides
        defaults.object(forKey: Self.performanceHUDKey) as? Bool
    }
    public var showFPS: Bool? {   // nil: no shell-level choice, the game's own row decides
        defaults.object(forKey: Self.showFPSKey) as? Bool
    }

    public func storeDataFolderName(_ name: String) { defaults.set(name, forKey: Self.dataFolderNameKey) }
    public func storeCloudSavesFolderName(_ name: String) { defaults.set(name, forKey: Self.cloudSavesNameKey) }
    public func clearDataFolderName() { defaults.removeObject(forKey: Self.dataFolderNameKey) }
    public func clearCloudSavesFolderName() { defaults.removeObject(forKey: Self.cloudSavesNameKey) }
    public func storePerformanceHUD(_ on: Bool) { defaults.set(on, forKey: Self.performanceHUDKey) }
    public func storeShowFPS(_ on: Bool) { defaults.set(on, forKey: Self.showFPSKey) }

    /// The touch controls' size for the given orientation: small, medium (built-in) or large.
    public func touchSize(for orientation: TouchOrientation) -> String {
        let value = defaults.string(forKey: Self.sizeKey(for: orientation)) ?? "medium"
        return Self.touchSizes.contains(value) ? value : "medium"
    }
    public func storeTouchSize(_ size: String, for orientation: TouchOrientation) {
        guard Self.touchSizes.contains(size) else { return }
        markOrientationMigrated()
        let key = Self.sizeKey(for: orientation)
        if size == "medium" { defaults.removeObject(forKey: key) } else { defaults.set(size, forKey: key) }
    }
    public var touchSize: String { touchSize(for: .landscape) }
    public func storeTouchSize(_ size: String) { storeTouchSize(size, for: .landscape) }

    /// Explicit mode (`"2d"` / `"3d"`) if stored for the orientation, or nil when inheriting built-in / profile default.
    public func storedTouchMode(for orientation: TouchOrientation) -> String? {
        guard let mode = defaults.string(forKey: Self.modeKey(for: orientation)), mode == "2d" || mode == "3d" else { return nil }
        return mode
    }
    public func touchMode(for orientation: TouchOrientation) -> String {
        storedTouchMode(for: orientation) ?? "3d"
    }
    public func storeTouchMode(_ mode: String, for orientation: TouchOrientation) {
        guard mode == "2d" || mode == "3d" else { return }
        markOrientationMigrated()
        defaults.set(mode, forKey: Self.modeKey(for: orientation))
    }
    public var touchMode: String { touchMode(for: .landscape) }
    public func storeTouchMode(_ mode: String) { storeTouchMode(mode, for: .landscape) }

    /// Where the left stick sits for the given orientation: corner (built-in), higher, or inward.
    public func touchStick(for orientation: TouchOrientation) -> String {
        let value = defaults.string(forKey: Self.stickKey(for: orientation)) ?? "corner"
        return Self.touchStickPlaces.contains(value) ? value : "corner"
    }
    public func storeTouchStick(_ place: String, for orientation: TouchOrientation) {
        guard Self.touchStickPlaces.contains(place) else { return }
        markOrientationMigrated()
        let key = Self.stickKey(for: orientation)
        if place == "corner" { defaults.removeObject(forKey: key) } else { defaults.set(place, forKey: key) }
    }
    public var touchStick: String { touchStick(for: .landscape) }
    public func storeTouchStick(_ place: String) { storeTouchStick(place, for: .landscape) }

    public func touchConfiguration(for orientation: TouchOrientation) -> TouchOrientationConfig {
        TouchOrientationConfig(size: touchSize(for: orientation),
                               stick: touchStick(for: orientation),
                               mode: touchMode(for: orientation))
    }

    public func isTouchCustomized(for orientation: TouchOrientation) -> Bool {
        let cfg = touchConfiguration(for: orientation)
        let customMode = storedTouchMode(for: orientation) == "2d"
        return cfg.size != "medium" || cfg.stick != "corner" || customMode || !touchLayout.isEmpty(for: orientation)
    }

    /// Resets only the requested orientation's preset options and coordinates without touching the opposite orientation.
    public func resetTouchConfiguration(for orientation: TouchOrientation) {
        markOrientationMigrated()
        defaults.removeObject(forKey: Self.sizeKey(for: orientation))
        defaults.removeObject(forKey: Self.stickKey(for: orientation))
        defaults.removeObject(forKey: Self.modeKey(for: orientation))
        var layout = touchLayout
        layout.reset(for: orientation)
        storeTouchLayout(layout)
    }

    /// The player's arrangement of the touch controls for every game (#414): stored as the value the engine reads, so what the
    /// settings show is what a game gets. A stored value the engine would ignore reads as the built-in layout.
    public var touchLayout: TouchLayout {
        defaults.string(forKey: Self.touchLayoutKey).flatMap { TouchLayout(encoded: $0) } ?? TouchLayout()
    }
    public func storeTouchLayout(_ layout: TouchLayout) {
        if layout.isEmpty { defaults.removeObject(forKey: Self.touchLayoutKey) } else { defaults.set(layout.encoded, forKey: Self.touchLayoutKey) }
    }
    /// Every control of one layout back to its built-in place.
    public func resetTouchLayout(_ kind: TouchLayout.Kind) {
        var layout = touchLayout
        layout.reset(kind)
        storeTouchLayout(layout)
    }

    public var padMap: PadMap { PadMap(defaults.dictionary(forKey: Self.padMapKey) as? [String: String] ?? [:]) }
    public func setPadButton(_ button: String, to output: String) {
        var map = padMap
        map.set(button, to: output)
        defaults.set(map.entries, forKey: Self.padMapKey)
    }
    public func setPadSwapAB(_ on: Bool) {
        var map = padMap
        map.setSwapAB(on)
        defaults.set(map.entries, forKey: Self.padMapKey)
    }
    public func resetPadMap() { defaults.removeObject(forKey: Self.padMapKey) }

    public var keyMap: KeyMap { KeyMap(defaults.dictionary(forKey: Self.keyMapKey) as? [String: String] ?? [:]) }
    public func setKeyFunction(_ function: String, to target: String) {
        var map = keyMap
        map.set(function, to: target)
        if map.isDefault {
            defaults.removeObject(forKey: Self.keyMapKey)
        } else {
            defaults.set(map.entries, forKey: Self.keyMapKey)
        }
    }
    public func resetKeyMap() { defaults.removeObject(forKey: Self.keyMapKey) }

    // MARK: - Local players (1...8 slots mapped to DM_USER + <DM_SAVE>.users)

    public var players: [ShellPlayerProfile] {
        var list = defaults.data(forKey: Self.playersKey).flatMap { try? JSONDecoder().decode([ShellPlayerProfile].self, from: $0) } ?? []
        if let idx = list.firstIndex(where: { $0.slot == 1 || $0.id == ShellPlayerProfile.defaultID }) {
            let def = ShellPlayerProfile(id: ShellPlayerProfile.defaultID, slot: 1, name: list[idx].name)
            list.remove(at: idx)
            list.insert(def, at: 0)
        } else {
            list.insert(ShellPlayerProfile(id: ShellPlayerProfile.defaultID, slot: 1, name: ""), at: 0)
        }
        var seenSlots: Set<Int> = [1]
        var normalized: [ShellPlayerProfile] = [list[0]]
        for item in list.dropFirst() {
            guard (2...ShellPlayerValidation.maxUsers).contains(item.slot), !seenSlots.contains(item.slot) else { continue }
            seenSlots.insert(item.slot)
            normalized.append(item)
        }
        return normalized
    }

    public var activePlayerSlot: Int {
        let saved = defaults.integer(forKey: Self.activePlayerSlotKey)
        if (1...ShellPlayerValidation.maxUsers).contains(saved), players.contains(where: { $0.slot == saved }) {
            return saved
        }
        return 1
    }

    public var activePlayer: ShellPlayerProfile {
        let list = players
        return list.first(where: { $0.slot == activePlayerSlot }) ?? list[0]
    }

    public var isPlayersFull: Bool { players.count >= ShellPlayerValidation.maxUsers }

    public func displayName(for profile: ShellPlayerProfile, defaultName: String = "Player 1") -> String {
        profile.name.isEmpty ? defaultName : profile.name
    }

    public func canUsePlayerName(_ name: String, forSlot slot: Int? = nil, defaultName: String = "Player 1") -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ShellPlayerValidation.isValidNickname(trimmed) else { return false }
        return !players.contains {
            $0.slot != slot && displayName(for: $0, defaultName: defaultName).caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    public func selectPlayer(slot: Int) {
        guard players.contains(where: { $0.slot == slot }) else { return }
        if slot == 1 {
            defaults.removeObject(forKey: Self.activePlayerSlotKey)
        } else {
            defaults.set(slot, forKey: Self.activePlayerSlotKey)
        }
    }

    @discardableResult
    public func createPlayer(name: String, defaultName: String = "Player 1") -> ShellPlayerProfile? {
        var list = players
        guard list.count < ShellPlayerValidation.maxUsers, canUsePlayerName(name, defaultName: defaultName) else { return nil }
        let takenSlots = Set(list.map(\.slot))
        guard let nextSlot = (2...ShellPlayerValidation.maxUsers).first(where: { !takenSlots.contains($0) }) else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = ShellPlayerValidation.slug(for: trimmed, taken: Set(list.map(\.id)))
        let created = ShellPlayerProfile(id: id, slot: nextSlot, name: trimmed)
        list.append(created)
        savePlayers(list, activeSlot: nextSlot)
        return created
    }

    @discardableResult
    public func renamePlayer(slot: Int, to name: String, defaultName: String = "Player 1") -> Bool {
        var list = players
        guard let idx = list.firstIndex(where: { $0.slot == slot }),
              canUsePlayerName(name, forSlot: slot, defaultName: defaultName) else { return false }
        list[idx].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        savePlayers(list, activeSlot: activePlayerSlot)
        return true
    }

    public func removePlayer(slot: Int) {
        guard slot != 1 else { return }
        var list = players
        list.removeAll { $0.slot == slot }
        let nextActive = activePlayerSlot == slot ? 1 : activePlayerSlot
        savePlayers(list, activeSlot: nextActive)
    }

    private func savePlayers(_ list: [ShellPlayerProfile], activeSlot: Int) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Self.playersKey)
        }
        if activeSlot == 1 {
            defaults.removeObject(forKey: Self.activePlayerSlotKey)
        } else {
            defaults.set(activeSlot, forKey: Self.activePlayerSlotKey)
        }
    }

    // MARK: - Global controller, menu button, rumble & viewport defaults

    public var stickDeadzoneLeft: String {
        let value = defaults.string(forKey: Self.stickDeadzoneLeftKey) ?? "default"
        return Self.stickDeadzoneOptions.contains(value) ? value : "default"
    }
    public func storeStickDeadzoneLeft(_ value: String) {
        guard Self.stickDeadzoneOptions.contains(value) else { return }
        if value == "default" { defaults.removeObject(forKey: Self.stickDeadzoneLeftKey) }
        else { defaults.set(value, forKey: Self.stickDeadzoneLeftKey) }
    }

    public var stickDeadzoneRight: String {
        let value = defaults.string(forKey: Self.stickDeadzoneRightKey) ?? "default"
        return Self.stickDeadzoneOptions.contains(value) ? value : "default"
    }
    public func storeStickDeadzoneRight(_ value: String) {
        guard Self.stickDeadzoneOptions.contains(value) else { return }
        if value == "default" { defaults.removeObject(forKey: Self.stickDeadzoneRightKey) }
        else { defaults.set(value, forKey: Self.stickDeadzoneRightKey) }
    }

    public var menuButton: String {
        let value = defaults.string(forKey: Self.menuButtonKey) ?? "dim"
        return Self.menuButtonOptions.contains(value) ? value : "dim"
    }
    public func storeMenuButton(_ value: String) {
        guard Self.menuButtonOptions.contains(value) else { return }
        if value == "dim" { defaults.removeObject(forKey: Self.menuButtonKey) }
        else { defaults.set(value, forKey: Self.menuButtonKey) }
    }

    public var rumbleGain: Double {
        guard let raw = defaults.object(forKey: Self.rumbleGainKey) as? Double, raw.isFinite else { return 1.0 }
        return min(max(raw, Self.rumbleGainRange.lowerBound), Self.rumbleGainRange.upperBound)
    }
    public func storeRumbleGain(_ value: Double) {
        let clamped = min(max((value * 2).rounded() / 2, Self.rumbleGainRange.lowerBound), Self.rumbleGainRange.upperBound)
        if abs(clamped - 1.0) < 1e-6 {
            defaults.removeObject(forKey: Self.rumbleGainKey)
        } else {
            defaults.set(clamped, forKey: Self.rumbleGainKey)
        }
    }

    public var viewportCustom: Bool { defaults.bool(forKey: Self.viewportCustomKey) }
    public func storeViewportCustom(_ on: Bool) {
        if on { defaults.set(true, forKey: Self.viewportCustomKey) }
        else { defaults.removeObject(forKey: Self.viewportCustomKey) }
    }

    public var viewportScale: Double {
        guard let raw = defaults.object(forKey: Self.viewportScaleKey) as? Double, raw.isFinite else { return 1.0 }
        return min(max(raw, 0.60), 1.00)
    }
    public func storeViewportScale(_ value: Double) {
        let clamped = min(max((value * 20).rounded() / 20, 0.60), 1.00)
        if abs(clamped - 1.0) < 1e-6 { defaults.removeObject(forKey: Self.viewportScaleKey) }
        else { defaults.set(clamped, forKey: Self.viewportScaleKey) }
    }

    public var viewportX: Double {
        guard let raw = defaults.object(forKey: Self.viewportXKey) as? Double, raw.isFinite else { return 0.0 }
        return min(max(raw, -1.00), 1.00)
    }
    public func storeViewportX(_ value: Double) {
        let clamped = min(max((value * 4).rounded() / 4, -1.00), 1.00)
        if abs(clamped) < 1e-6 { defaults.removeObject(forKey: Self.viewportXKey) }
        else { defaults.set(clamped, forKey: Self.viewportXKey) }
    }

    public var viewportY: Double {
        guard let raw = defaults.object(forKey: Self.viewportYKey) as? Double, raw.isFinite else { return 0.0 }
        return min(max(raw, -1.00), 1.00)
    }
    public func storeViewportY(_ value: Double) {
        let clamped = min(max((value * 4).rounded() / 4, -1.00), 1.00)
        if abs(clamped) < 1e-6 { defaults.removeObject(forKey: Self.viewportYKey) }
        else { defaults.set(clamped, forKey: Self.viewportYKey) }
    }

    /// Whether every connected controller and touch controls drive player 1 together (`DM_PAD_MERGE`).
    public var padMerge: Bool { defaults.bool(forKey: Self.padMergeKey) }
    public func storePadMerge(_ on: Bool) {
        if on {
            defaults.set(true, forKey: Self.padMergeKey)
        } else {
            defaults.removeObject(forKey: Self.padMergeKey)
        }
    }

    /// Whether game audio mixes with other apps instead of interrupting background playback (`DM_AUDIO_MIX`).
    public var audioMix: Bool { defaults.bool(forKey: Self.audioMixKey) }
    public func storeAudioMix(_ on: Bool) {
        if on {
            defaults.set(true, forKey: Self.audioMixKey)
        } else {
            defaults.removeObject(forKey: Self.audioMixKey)
        }
    }

    /// The landscape library layout style: 3D cover flow (default) or a square-icon grid.
    public var landscapeLibraryMode: LandscapeLibraryMode {
        guard let raw = defaults.string(forKey: Self.landscapeLibraryModeKey),
              let mode = LandscapeLibraryMode(rawValue: raw) else {
            return .coverFlow
        }
        return mode
    }
    public func storeLandscapeLibraryMode(_ mode: LandscapeLibraryMode) {
        if mode == .coverFlow {
            defaults.removeObject(forKey: Self.landscapeLibraryModeKey)
        } else {
            defaults.set(mode.rawValue, forKey: Self.landscapeLibraryModeKey)
        }
    }

    /// Whether to show the signing expiry reminder banner in the library (default true).
    public var signingExpiryReminderEnabled: Bool {
        guard let stored = defaults.object(forKey: Self.signingExpiryReminderKey) as? Bool else {
            return true
        }
        return stored
    }
    public func storeSigningExpiryReminderEnabled(_ on: Bool) {
        if on {
            defaults.removeObject(forKey: Self.signingExpiryReminderKey)
        } else {
            defaults.set(false, forKey: Self.signingExpiryReminderKey)
        }
    }

    /// Unix timestamp (seconds) of the provisioning profile `ExpirationDate` dismissed by the player, or 0 when none.
    public var dismissedSigningExpiryEpoch: Int64 {
        guard let number = defaults.object(forKey: Self.dismissedSigningExpiryEpochKey) as? NSNumber else {
            return 0
        }
        return number.int64Value
    }
    public func storeDismissedSigningExpiryEpoch(_ epoch: Int64) {
        if epoch <= 0 {
            defaults.removeObject(forKey: Self.dismissedSigningExpiryEpochKey)
        } else {
            defaults.set(NSNumber(value: epoch), forKey: Self.dismissedSigningExpiryEpochKey)
        }
    }

    /// DM_PAD_MAP is deliberately excluded. The host merges it per button at launch.
    /// The shell's value for each `DM_*` switch a game's own settings leave alone.
    public var gameDefaults: [String: String] {
        var values = performanceHUD.map { ["DM_METAL_HUD": $0 ? "1" : "0"] } ?? [:]
        if let showFPS { values["DM_SHOW_FPS"] = showFPS ? "1" : "0" }
        if padMerge { values["DM_PAD_MERGE"] = "1" }
        if audioMix { values["DM_AUDIO_MIX"] = "1" }
        let landscapeSize = touchSize(for: .landscape)
        let portraitSize = touchSize(for: .portrait)
        if landscapeSize != "medium" { values["DM_TOUCH_SIZE"] = landscapeSize }
        if portraitSize != "medium" || portraitSize != landscapeSize { values["DM_TOUCH_SIZE_PORTRAIT"] = portraitSize }

        let landscapeStick = touchStick(for: .landscape)
        let portraitStick = touchStick(for: .portrait)
        if landscapeStick != "corner" { values["DM_TOUCH_STICK"] = landscapeStick }
        if portraitStick != "corner" || portraitStick != landscapeStick { values["DM_TOUCH_STICK_PORTRAIT"] = portraitStick }

        let landscapeMode = storedTouchMode(for: .landscape)
        let portraitMode = storedTouchMode(for: .portrait)
        if let landscapeMode {
            values["DM_PROF_PAD_LAYOUT"] = landscapeMode == "3d" ? "1" : "0"
        }
        if let portraitMode {
            values["DM_PAD_LAYOUT_PORTRAIT"] = portraitMode == "3d" ? "1" : "0"
        } else if landscapeMode != nil {
            // Keep an explicit landscape mode from overriding portrait when portrait was left built-in (3d).
            values["DM_PAD_LAYOUT_PORTRAIT"] = "1"
        }

        let layout = touchLayout.encoded
        if !layout.isEmpty { values["DM_TOUCH_LAYOUT"] = layout }
        if stickDeadzoneLeft != "default" { values["DM_STICK_DEADZONE_L"] = stickDeadzoneLeft }
        if stickDeadzoneRight != "default" { values["DM_STICK_DEADZONE_R"] = stickDeadzoneRight }
        if menuButton != "dim" { values["DM_MENU_BUTTON"] = menuButton }
        if abs(rumbleGain - 1.0) >= 1e-6 {
            values["DM_RUMBLE_GAIN"] = String(format: "%.1f", rumbleGain)
        }
        if viewportCustom {
            values["DM_VIEWPORT_CUSTOM"] = "1"
            if abs(viewportScale - 1.0) >= 1e-6 { values["DM_VIEWPORT_SCALE"] = String(format: "%.2f", viewportScale) }
            if abs(viewportX) >= 1e-6 { values["DM_VIEWPORT_X"] = String(format: "%.2f", viewportX) }
            if abs(viewportY) >= 1e-6 { values["DM_VIEWPORT_Y"] = String(format: "%.2f", viewportY) }
        }
        return values
    }
}
