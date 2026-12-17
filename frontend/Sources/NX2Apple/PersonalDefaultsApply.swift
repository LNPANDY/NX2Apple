import Foundation
import NXCore

/// Personal defaults (PersonalDefaults, #680) reaching a game. They are written once, into a game the library added after they could
/// exist (`defaultsApplied` false), for each of the three settings the game has no choice of its own for. A saved choice, an explicit
/// language and a game the library already had are never touched. The game language then goes through the same path as any choice,
/// so a start from Finder speaks it too, and the Mac's language (SavedChoices.preselectLanguage) only fills what is still empty.
extension SavedChoices {
    /// Writes the personal values for the settings of `settings` that have no stored value. Returns the variables it wrote.
    @discardableResult func applyPersonal(_ personal: PersonalDefaults, to settings: [LaunchSetting], preferred: [String] = []) -> [String] {
        var wrote: [String] = []
        for s in settings where s.storeBacked && raw(s.env) == nil {
            let personalEnv = s.env == "NXKIT_LANGUAGE" ? "DM_LANG" : s.env
            guard PersonalDefaults.envs.contains(personalEnv),
                  let want = personal.value(for: personalEnv) else { continue }
            if personalEnv == "DM_LANG" {
                // The language the game has that fits the choice (en-US asked of a game with en-GB only gets en-GB). Always written:
                // a value equal to the packed default is still the player's choice, which the Mac's language must not replace.
                guard s.kind == "choice", let options = s.options,
                      let code = SavedChoices.gameLanguage(preferred: [want], offered: options.compactMap(\.first).filter { !$0.isEmpty }) else { continue }
                CFPreferencesSetAppValue(Self.key(s.env) as CFString, code as CFString, domain as CFString)
                CFPreferencesAppSynchronize(domain as CFString)
                wrote.append(s.env)
            } else if s.accepts(want) {
                set(s, want)
                CFPreferencesAppSynchronize(domain as CFString)
                wrote.append(s.env)
            }
        }
        return wrote
    }

    /// Writes the personal language (`DM_LANG`) to `AppleLanguages` for a MacNativeGames app that has no per-app language yet.
    /// MacNativeGames apps have no `launcher.json` and read their language from `CFLocaleCopyPreferredLanguages()` (`app_launcher.h`),
    /// so writing `AppleLanguages` once makes starts from Finder, Dock, or NX2Apple follow the player's default language without
    /// overwriting an explicit per-app choice made in System Settings.
    @discardableResult func applyPersonalAppleLanguage(_ personal: PersonalDefaults) -> Bool {
        guard let want = personal.value(for: "DM_LANG"), !want.isEmpty else { return false }
        // Read only this app's own domain (CFPreferencesCopyAppValue falls back to global AppleLanguages).
        if CFPreferencesCopyValue("AppleLanguages" as CFString, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) != nil {
            return false
        }
        CFPreferencesSetValue("AppleLanguages" as CFString, [want] as CFArray, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return true
    }
}

extension GameLibrary {
    /// Gives every game that has not had them yet the personal defaults, then marks it. A game whose app has no settings list yet waits
    /// unless it is a MacNativeGames bundle, which takes its language from per-app `AppleLanguages`.
    /// The Display mode is the launcher's own setting (not a saved choice): it goes into the game's launch options.
    func applyPersonalDefaults(_ personal: PersonalDefaults = .load()) {
        for var game in games where !game.defaultsApplied && !game.appPath.isEmpty {
            if let settings = LaunchSetting.read(app: game.appPath) {
                if !personal.isEmpty {
                    SavedChoices(app: game.appPath, titleID: game.titleID).applyPersonal(personal, to: settings)
                    // Display mode is dm's (LaunchSetting.forMac): an nxkit app has its own full screen row and no DM_FULLSCREEN
                    if let display = personal.value(for: "DM_FULLSCREEN"), display != "0", game.launchOptions["DM_FULLSCREEN"] == nil,
                       !NxkitLaunch.isNxkit(app: game.appPath) {
                        game.launchOptions["DM_FULLSCREEN"] = display
                    }
                }
            } else if isMacNativeGamesBundle(appPath: game.appPath, titleID: game.titleID) {
                if !personal.isEmpty {
                    SavedChoices(app: game.appPath, titleID: game.titleID).applyPersonalAppleLanguage(personal)
                }
            } else {
                continue
            }
            game.defaultsApplied = true
            upsert(game)   // saves the library
        }
    }

    private func isMacNativeGamesBundle(appPath: String, titleID: String) -> Bool {
        guard FileManager.default.fileExists(atPath: appPath + "/Contents/Info.plist") else { return false }
        let engine = SaveEngines.forApp(appPath, titleID: titleID)
        return engine is MacNativeGamesSaveEngine || engine is MngSharedDmSaveEngine
    }
}
