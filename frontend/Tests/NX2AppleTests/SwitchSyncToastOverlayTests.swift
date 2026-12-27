import AppKit
import SwiftUI
import XCTest
@testable import NX2Apple
import NXCore
import NXLauncher
@testable import NXModel

@MainActor final class SwitchSyncToastOverlayTests: IsolatedDefaultsTestCase {
    func testAppLevelHUDPanelIsFloatingNonActivatingClickThroughAndCentered() throws {
        let anchor = OffscreenWindow(size: NSSize(width: 800, height: 600), styleMask: [.titled])
        anchor.setFrameOrigin(NSPoint(x: 100, y: 100))
        anchor.orderFront(nil)
        defer { anchor.orderOut(nil); anchor.close() }

        let hud = SwitchSyncToastHUDController()
        defer { hud.hide() }

        hud.show(SwitchSuccessToast(titleID: "0100000000000001", text: "Synced successfully"), in: anchor, duration: 10.0)
        let panel = try XCTUnwrap(hud.panel)
        XCTAssertTrue(hud.isShowing)
        XCTAssertTrue(panel.ignoresMouseEvents, "HUD panel must not block clicks")
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel), "HUD panel must not steal focus")
        XCTAssertFalse(panel.isOpaque, "HUD panel must be transparent")
        XCTAssertGreaterThan(panel.level.rawValue, anchor.level.rawValue, "HUD panel must float above anchor window and sheets")
        XCTAssertEqual(panel.frame.midX, anchor.frame.midX, accuracy: 2.0, "HUD panel must be horizontally centered over anchor")
        XCTAssertLessThan(panel.frame.maxY, anchor.frame.maxY, "HUD panel must sit inside top edge of anchor window")
        XCTAssertFalse(panel.isReleasedWhenClosed, "HUD panel must not double-release on hide/close")
        XCTAssertEqual(panel.frame.width, ceil(panel.frame.width), "HUD panel width must be integer-aligned")
        XCTAssertEqual(panel.frame.height, ceil(panel.frame.height), "HUD panel height must be integer-aligned")
        let hosting = try XCTUnwrap(panel.contentView as? NSHostingView<ModifiedContent<ConsoleToastView, _FixedSizeLayout>>)
        XCTAssertEqual(hosting.sizingOptions, [], "HUD NSHostingView must not feed intrinsic sizing back into NSPanel DisplayCycle")
        XCTAssertTrue(hosting.translatesAutoresizingMaskIntoConstraints)

        hud.hide()
        XCTAssertNil(hud.panel)
        XCTAssertFalse(hud.isShowing)
    }

    func testPairingSuccessToastAndSheetDismissSurviveDisplayCycleWithoutDanglingAnchor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let loc = Localizer(.zh)
        let store = SwitchSyncStore(localizer: loc, rootDirectory: root)
        let pad = PadFocus()

        let anchor = OffscreenWindow(size: NSSize(width: 960, height: 640), styleMask: [.titled, .closable, .resizable])
        anchor.isReleasedWhenClosed = false
        anchor.setFrameOrigin(NSPoint(x: 120, y: 120))

        struct Host: View {
            @ObservedObject var store: SwitchSyncStore
            @State var showSheet = true
            var body: some View {
                SwitchDevicesSettingsCard(store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .switchSyncToastOverlay(store: store)
                    .sheet(isPresented: $showSheet) {
                        Text("Pair Sheet").frame(width: 560, height: 540)
                    }
            }
        }

        anchor.contentView = NSHostingView(
            rootView: Host(store: store)
                .environmentObject(loc)
                .environmentObject(pad)
                .launcherDropdownHost()
        )
        anchor.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))

        // Simulate pairing success updating registry + toast overlay during active DisplayCycle
        let ok = store.addOrUpdateDevice(
            deviceID: "0123456789abcdef",
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: String(repeating: "a", count: 64),
            host: "127.0.0.1"
        )
        XCTAssertTrue(ok)
        store.recordSuccessToast(
            text: String(format: loc.t("switchSync.pairSucceeded"), "Switch Lite"),
            symbol: "checkmark.circle.fill"
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))

        let childHUD = try XCTUnwrap(anchor.childWindows?.compactMap { $0 as? NSPanel }.first(where: { $0.isVisible }))
        XCTAssertFalse(childHUD.isReleasedWhenClosed)
        XCTAssertEqual(childHUD.frame.width, ceil(childHUD.frame.width))
        XCTAssertEqual(childHUD.frame.height, ceil(childHUD.frame.height))
        if let hosting = childHUD.contentView as? NSView & AnyObject {
            XCTAssertTrue(hosting.translatesAutoresizingMaskIntoConstraints)
        }

        // Teardown must not crash with dangling strong NSWindow reference in @State / async callback
        anchor.orderOut(nil)
        anchor.contentView = nil
        anchor.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    }

    func testOpeningOverlaySkipsHistoricalSuccessAndShowsTheNextSuccess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = SwitchSyncStore(localizer: Localizer(.en), rootDirectory: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let window = OffscreenWindow(size: NSSize(width: 480, height: 160), styleMask: [.borderless])
        store.recordSyncSuccessMessage(titleID: "0100000000000001", text: "Previous game synced")
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: 480, height: 160).switchSyncToastOverlay(store: store))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }

        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        // No new child panel should have been created for the historical toast
        XCTAssertTrue(window.childWindows?.isEmpty ?? true, "Opening overlay must skip historical toast")

        store.recordSyncSuccessMessage(titleID: "0100000000000002", text: "Current game synced")
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(window.childWindows?.isEmpty ?? true, "New toast after attaching must display app-level child HUD")
    }

    func testDeviceSyncFallsBackToEnabledGameCloudFoldersDeduplicated() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ownApp = root.appendingPathComponent("Fixture.app", isDirectory: true)
        let env = ownApp.appendingPathComponent("Contents/Resources/dm/env.txt")
        try FileManager.default.createDirectory(at: env.deletingLastPathComponent(), withIntermediateDirectories: true)
        let appCloud = root.appendingPathComponent("app-cloud", isDirectory: true)
        try Data("DM_SAVE_SYNC=\(appCloud.path)\n".utf8).write(to: env)
        let saves = SaveSettingsStore(defaults: testDefaults)
        let overrideCloud = root.appendingPathComponent("override-cloud", isDirectory: true)
        let games = [LibraryGame(titleID: "F000000000000001", name: "Per-game override"),
                     LibraryGame(titleID: "F000000000000002", name: "Duplicate override"),
                     LibraryGame(titleID: "F000000000000003", name: "Disabled", appPath: ownApp.path),
                     LibraryGame(titleID: "F000000000000004", name: "Own choice", appPath: ownApp.path)]
        saves.setGame(games[0].titleID, .init(cloud: .folder(overrideCloud.path)))
        saves.setGame(games[1].titleID, .init(cloud: .folder(overrideCloud.path + "/")))
        saves.setGame(games[2].titleID, .init(cloud: .off))
        XCTAssertEqual(switchDeviceCloudFolders(saveSettings: saves, games: games).map(\.path), [overrideCloud.path, appCloud.path])

        let global = root.appendingPathComponent("global", isDirectory: true)
        saves.setGlobal(.init(cloudFolder: global.path, cloudOn: true))
        XCTAssertEqual(switchDeviceCloudFolders(saveSettings: saves, games: games).map(\.path), [global.path])
    }
}
