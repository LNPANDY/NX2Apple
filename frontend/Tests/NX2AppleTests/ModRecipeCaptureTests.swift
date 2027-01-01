import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
import NXCore
import NXModel
import NXLauncher

final class ModRecipeCaptureTests: IsolatedDefaultsTestCase {
    @MainActor func testModRecipeViews() throws {
        guard let directory = ProcessInfo.processInfo.environment["NX_LAUNCHER_CAPTURE_DIR"] else {
            throw XCTSkip("Set NX_LAUNCHER_CAPTURE_DIR to capture native views")
        }
        let fm = FileManager.default
        let output = URL(fileURLWithPath: directory)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.accessory)
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Game.app")
        let game = LibraryGame(titleID: "0400486024DEC000", name: "Sample Adventure", appPath: app.path)
        let bin = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["nxnative", "dmhost"] {
            try fm.copyItem(atPath: "/usr/bin/true", toPath: bin.appendingPathComponent(name).path)
        }
        let info = ["DMTitleID": game.titleID, "CFBundleExecutable": "nxnative", "CFBundleDisplayName": game.name,
                    "CFBundleIdentifier": TestPreferences.domain(in: root, "mods")]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let mods = GameMod.folder(for: game, library: root.path)
        try fm.createDirectory(at: mods.appendingPathComponent("HD Textures/romfs"), withIntermediateDirectories: true)
        let recipe = mods.appendingPathComponent("oot-hr")
        try fm.createDirectory(at: recipe, withIntermediateDirectories: true)
        let json = #"{"needs":["Pack/ZsDic.pack.zs","Mals"],"build":["mals_po.py","build","{game}","EUen","hr.json","{out}","--as","USen","--as","EUen"]}"#
        try Data(json.utf8).write(to: recipe.appendingPathComponent("nx2apple-mod.json"))
        try Data().write(to: recipe.appendingPathComponent("mals_po.py"))
        struct Snapshot: Codable { let games: [LibraryGame]; let folder: String }
        let file = root.appendingPathComponent("library.json")
        try JSONEncoder().encode(Snapshot(games: [game], folder: root.path)).write(to: file)
        let library = GameLibrary(file: file, defaults: testDefaults)
        let stores = LauncherStores(defaults: testDefaults)
        let lang = CaptureLanguage.current(.en)
        stores.localizer.lang = lang

        func capture(_ name: String, _ view: some View) throws {
            let host = NSHostingView(rootView: view.environmentObject(stores.localizer).environmentObject(PadFocus())
                .background(LauncherPalette.background).preferredColorScheme(.dark))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = OffscreenWindow(size: host.frame.size)
            window.contentView = host
            window.orderFront(nil)
            defer { window.orderOut(nil); window.contentView = nil; window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.45))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: output.appendingPathComponent("\(name)-\(lang.code).png"))
        }
        try capture("mods", LaunchOptionsView(m: stores.build, library: library, gameID: game.id, initialCategory: .mods)
            .environmentObject(stores.saveSettings).environmentObject(stores.players)
            .environment(\.dsSheetMaxHeight, 920).frame(width: LauncherSheet.width, height: 920))
        try capture("confirm", ModBuildPrompt(recipe: try ModRecipe(folder: recipe), cancel: {}, confirm: {}))
        var console = ConsoleGame(id: "game", title: game.name, version: "1.0", platforms: [.mac], artwork: nil, status: .ready)
        console.mods = GameMod.list(in: mods, titleID: game.titleID).map { ConsoleMod(name: $0.name, usable: $0.usable, on: false, needsBuild: $0.recipeFolder != nil) }
        let driver = MockConsoleDriver(state: ConsoleState(games: [console]), lang: lang, animated: false)
        try capture("console", ConsoleGameOptionsList(driver: driver, game: console, lang: lang, compact: false, editing: .constant(nil))
            .padding(24).frame(width: 900))
    }
}
