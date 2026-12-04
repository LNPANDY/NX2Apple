import Foundation

/// The words of the iOS in-game menu (engine patch 0124, GameMenu.swift) in the launcher's language: its title and Controller layout,
/// in that order. A game's own app has no launcher to pass them at start, so the build bakes them into the
/// app's `dm/env.txt` (the build's `--env-file`), one line, the texts joined by a backslash and n (#1129).
package enum GameMenuText {
    /// The launcher's keys, in the engine's order.
    package static let keys = [
        "ingame.moreSettings",
        "ingame.controllerLayout",
        "ingame.tapLayout",
        "ingame.setInEnvFile",
        "ingame.takeScreenshot",
        "ingame.currentSetInEnvFile",
    ]

    /// Keys for the in-game screenshot toast lines (`DM_SCREENSHOT_TEXT`, `front_ios.m`), in order.
    package static let screenshotKeys = [
        "ios.host.screenshotSaving",
        "ios.host.screenshotSavedPhotos",
        "ios.host.screenshotSavedFiles",
        "ios.host.screenshotFailed",
    ]

    /// `DM_GAME_MENU_TEXT=…` for an env file: no line breaks inside a text, so the file keeps one variable per line.
    package static func envLine(_ t: (String) -> String) -> String {
        "DM_GAME_MENU_TEXT=" + keys.map { t($0).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\\", with: "") }.joined(separator: "\\n")
    }

    /// `DM_SCREENSHOT_TEXT=…` for an env file: four screenshot toast lines joined by literal `\n`.
    package static func screenshotEnvLine(_ t: (String) -> String) -> String {
        "DM_SCREENSHOT_TEXT=" + screenshotKeys.map { t($0).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\\", with: "") }.joined(separator: "\\n")
    }

    /// The env file of an iPhone or iPad build: the menu's words, screenshot toasts, and the CPU decode of BC textures when the player turned it on.
    package static func envFile(bcOnCPU: Bool, _ t: (String) -> String) -> String {
        (bcOnCPU ? "DM_PROF_TEX_BC_CPU=1\n" : "") + envLine(t) + "\n" + screenshotEnvLine(t) + "\n"
    }
}
