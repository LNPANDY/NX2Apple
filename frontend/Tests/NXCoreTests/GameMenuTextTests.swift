import XCTest
@testable import NXCore

/// The in-game menu's words for a game's own app (#1129): one env line, the two texts in the engine's order, joined by a backslash and n.
final class GameMenuTextTests: XCTestCase {
    func testOneLineInTheEnginesOrder() {
        let words = [
            "ingame.moreSettings": "Mehr Einstellungen",
            "ingame.controllerLayout": "Controller-Layout",
            "ingame.tapLayout": "Tippen",
            "ingame.setInEnvFile": "In env.txt festgelegt",
            "ingame.takeScreenshot": "Bildschirmfoto aufnehmen",
            "ingame.touchControls": "Touch-Steuerung",
            "ingame.currentSetInEnvFile": "%@, in env.txt festgelegt",
        ]
        let line = GameMenuText.envLine { words[$0] ?? $0 }
        XCTAssertEqual(
            line,
            "DM_GAME_MENU_TEXT=Mehr Einstellungen\\nController-Layout\\nTippen\\nIn env.txt festgelegt\\nBildschirmfoto aufnehmen\\nTouch-Steuerung\\n%@, in env.txt festgelegt"
        )
        XCTAssertFalse(line.contains("\n"), "one variable per line of the env file")
    }

    func testTouchMenuEnvLineInEngineOrder() {
        let words = [
            "ingame.touchSize": "Größe",
            "ingame.touchOpacity": "Deckkraft",
            "ingame.touchSwapFace": "A/B und X/Y tauschen",
            "ingame.touchLeftStick": "Linker Stick",
            "ingame.touchDpad": "Steuerkreuz",
            "ingame.touchRightStick": "Rechter Stick",
            "ingame.touchL3R3": "L3 / R3",
            "ingame.touchReset": "Zurücksetzen",
        ]
        let line = GameMenuText.touchMenuEnvLine { words[$0] ?? $0 }
        XCTAssertEqual(
            line,
            "DM_TOUCH_MENU_TEXT=Größe\\nDeckkraft\\nA/B und X/Y tauschen\\nLinker Stick\\nSteuerkreuz\\nRechter Stick\\nL3 / R3\\nZurücksetzen"
        )
        XCTAssertFalse(line.contains("\n"))
    }

    func testAFileKeepsOneVariablePerLine() {
        let file = GameMenuText.envFile(bcOnCPU: false) { $0 == "ingame.controllerLayout" ? "Menu\nLine" : "x\\y" }
        XCTAssertEqual(file.split(separator: "\n").count, 3)
        XCTAssertEqual(
            file,
            "DM_GAME_MENU_TEXT=xy\\nMenu Line\\nxy\\nxy\\nxy\\nxy\\nxy\nDM_TOUCH_MENU_TEXT=xy\\nxy\\nxy\\nxy\\nxy\\nxy\\nxy\\nxy\nDM_SCREENSHOT_TEXT=xy\\nxy\\nxy\\nxy\n"
        )
        XCTAssertTrue(GameMenuText.envFile(bcOnCPU: true) { $0 }.hasPrefix("DM_PROF_TEX_BC_CPU=1\n"))
    }
}
