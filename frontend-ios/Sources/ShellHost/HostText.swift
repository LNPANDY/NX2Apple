import Foundation
import ShellUI

/// The host layer's own words, from `Resources/Localizable.xcstrings` (English source, like ShellUI). The catalog is generated from
/// `frontend/l10n/*.json` (`ios.host.*`) by `tools/l10n_shell_catalogs.py`: change a text there, not in the catalog.
func hostText(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: HostStrings.bundle)
}

enum HostStrings {
    /// Visual QA renders one language's `.lproj` whatever the Mac's language is, as `ShellStrings.captureBundle` does. Nil in the app.
    nonisolated(unsafe) static var captureBundle: Bundle?
    static var bundle: Bundle { captureBundle ?? .module }
}

/// What is wrong with a bundle that cannot run at all. Each cause has one plain sentence for the player.
public enum ProblemCause: Equatable, Sendable {
    case manifestMissing, manifestDamaged, manifestUnsupported
    case settingsMissing, settingsDamaged, settingsUnsupported
    case codeMissing
    case filesDamaged

    /// The short state label, which says the same thing as `message`.
    public var label: String {
        switch self {
        case .manifestMissing: hostText("Game manifest missing")
        case .manifestDamaged: hostText("Can't read this game")
        case .manifestUnsupported: hostText("Manifest not supported")
        case .settingsMissing: hostText("Settings list missing")
        case .settingsDamaged: hostText("Settings list damaged")
        case .settingsUnsupported: hostText("Settings list not supported")
        case .codeMissing: hostText("Game code missing")
        case .filesDamaged: hostText("Game files damaged")
        }
    }

    /// What happened and what to do, for the player. The technical message stays in `GameProblem.detail`.
    public var message: String {
        switch self {
        case .manifestMissing: hostText("This game's manifest is missing. Rebuild the game in the launcher on your computer.")
        case .manifestDamaged: hostText("This game's manifest is damaged. Rebuild the game in the launcher on your computer.")
        case .manifestUnsupported, .settingsUnsupported:
            hostText("This game was built for a different version of this app. Update the app or rebuild the game in the launcher on your computer.")
        case .settingsMissing: hostText("This game's settings list is missing. Rebuild the game in the launcher on your computer.")
        case .settingsDamaged: hostText("This game's settings list is damaged. Rebuild the game in the launcher on your computer.")
        case .codeMissing: hostText("The game's code is missing from this app. Rebuild and reinstall it.")
        case .filesDamaged: hostText("This game's files are damaged. Rebuild the game in the launcher on your computer.")
        }
    }
}

/// Why a game cannot be shown as playable: `reason` is the short line under the title, `cause` says which of the
/// known problems it is, `detail` is the technical message (logged and shown as Details, never as the hero text).
/// `reason` and `detail` are already localized.
public struct GameProblem: Error, Equatable, Sendable, LocalizedError {
    public var cause: ProblemCause
    public var reason: String
    public var detail: String
    public init(cause: ProblemCause = .filesDamaged, reason: String, detail: String = "") {
        self.cause = cause; self.reason = reason; self.detail = detail
    }
    public var errorDescription: String? { detail.isEmpty ? reason : "\(reason): \(detail)" }

    /// The broken state a tile shows: the short reason, the player's sentence and the technical message.
    public var state: GameState { .broken(reason: reason, detail: cause.message, technical: detail) }
}

/// Maps known English C launch errors from `ShellMain.m` to localized `ShellHost` catalog strings.
public func localizeEngineLaunchError(_ raw: String) -> String {
    switch raw {
    case "This game was updated while the app was open. Close and reopen the app to load the new build.":
        return hostText("This game was updated while the app was open. Close and reopen the app to load the new build.")
    case "A game is already running.":
        return hostText("A game is already running.")
    case "The game's start arguments are incomplete.":
        return hostText("The game's start arguments are incomplete.")
    case "This game's framework in Documents/Frameworks is unsigned. Install the game again from NX2Apple.":
        return hostText("This game's framework in Documents/Frameworks is unsigned. Reinstall it with the same signing team from NX2Apple, or import your sideload .p12 certificate in Settings to sign it automatically on this device.")
    case "iOS refused the code signature of this game's framework. Install the game again from NX2Apple.":
        return hostText("iOS refused the code signature of this game's framework. Reinstall it with the same signing team from NX2Apple, or import your sideload .p12 certificate in Settings to sign it automatically on this device.")
    case FrameworkSignature.unsupportedHotFrameworkSigningMessage:
        return hostText("This app signature does not support loading games from Documents/Frameworks. Reinstall the app from NX2Apple on your computer.")
    case FrameworkSignature.certMismatchHotFrameworkMessage:
        return hostText("Could not load the game framework because the signing certificate does not match this app. Reinstall the app from your computer.")
    default:
        if raw.contains("file system sandbox blocked mmap")
            || raw.contains("sandbox blocked mmap")
            || raw.hasPrefix("The game's code could not be loaded:") {
            return hostText("Could not load the game framework because the signing certificate does not match this app. Reinstall the app from your computer.")
        }
        return raw
    }
}

/// Localized copy for the iOS in-game controller disconnect auto-pause overlay.
public struct ControllerDisconnectOverlayStrings: Equatable, Sendable {
    public let title: String
    public let message: String
    public let resumeTitle: String

    public static func localized() -> ControllerDisconnectOverlayStrings {
        ControllerDisconnectOverlayStrings(
            title: hostText("Controller Disconnected"),
            message: hostText("Game paused. Reconnect your controller or tap Resume to continue with touch controls."),
            resumeTitle: hostText("Resume")
        )
    }
}
