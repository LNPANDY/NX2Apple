import Foundation

/// The words of the iOS in-game menu (engine patch 0124, GameMenu.swift) in the launcher's language: its title and Controller layout,
/// in that order. A game's own app has no launcher to pass them at start, so the build bakes them into the
/// app's `dm/env.txt` (the build's `--env-file`), one line, the texts joined by a backslash and n (#1129).
package enum GameMenuText {
    /// The launcher's keys for `DM_GAME_MENU_TEXT` (7 lines), in the engine's order.
    package static let keys = [
        "ingame.moreSettings",
        "ingame.controllerLayout",
        "ingame.tapLayout",
        "ingame.setInEnvFile",
        "ingame.takeScreenshot",
        "ingame.touchControls",
        "ingame.currentSetInEnvFile",
    ]

    /// Keys for the Touch controls submenu (`DM_TOUCH_MENU_TEXT`, 8 lines), in `GameMenu.swift` order.
    package static let touchMenuKeys = [
        "ingame.touchSize",
        "ingame.touchOpacity",
        "ingame.touchSwapFace",
        "ingame.touchLeftStick",
        "ingame.touchDpad",
        "ingame.touchRightStick",
        "ingame.touchL3R3",
        "ingame.touchReset",
    ]

    /// Keys for the in-game screenshot toast lines (`DM_SCREENSHOT_TEXT`, `front_ios.m`), in order.
    package static let screenshotKeys = [
        "ios.host.screenshotSaving",
        "ios.host.screenshotSavedPhotos",
        "ios.host.screenshotSavedFiles",
        "ios.host.screenshotFailed",
    ]

    private static func encodedLines(_ keys: [String], _ t: (String) -> String) -> String {
        keys.map { t($0).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\\", with: "") }.joined(separator: "\\n")
    }

    /// `DM_GAME_MENU_TEXT=…` for an env file: no line breaks inside a text, so the file keeps one variable per line.
    package static func envLine(_ t: (String) -> String) -> String {
        "DM_GAME_MENU_TEXT=" + encodedLines(keys, t)
    }

    /// `DM_TOUCH_MENU_TEXT=…` for an env file: eight Touch controls submenu lines joined by literal `\n`.
    package static func touchMenuEnvLine(_ t: (String) -> String) -> String {
        "DM_TOUCH_MENU_TEXT=" + encodedLines(touchMenuKeys, t)
    }

    /// `DM_SCREENSHOT_TEXT=…` for an env file: four screenshot toast lines joined by literal `\n`.
    package static func screenshotEnvLine(_ t: (String) -> String) -> String {
        "DM_SCREENSHOT_TEXT=" + encodedLines(screenshotKeys, t)
    }

    /// The env file of an iPhone or iPad build: the menu's words, touch submenu words, screenshot toasts, and the CPU decode of BC textures when the player turned it on.
    package static func envFile(bcOnCPU: Bool, _ t: (String) -> String) -> String {
        (bcOnCPU ? "DM_PROF_TEX_BC_CPU=1\n" : "") + envLine(t) + "\n" + touchMenuEnvLine(t) + "\n" + screenshotEnvLine(t) + "\n"
    }
}
