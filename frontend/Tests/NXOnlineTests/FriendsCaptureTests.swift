import XCTest
import SwiftUI
import AppKit
@testable import NXCore
@testable import NXLauncher
@testable import NXModel
@testable import NXOnline
import NextendoKit

/// The friends sheet and the online card on fixture players, drawn the way the state gallery draws its scenes. Every language draws.
/// `NX_ONLINE_CAPTURE_DIR=<dir> swift test --package-path frontend --filter FriendsCaptureTests` writes one PNG per view and language.
@MainActor final class FriendsCaptureTests: XCTestCase {
    static let sheetSize = CGSize(width: 640, height: 720)
    static let cardSize = CGSize(width: 760, height: 420)
    static let panelSize = CGSize(width: 420, height: 400)

    func testTheFriendsViewsDrawInEveryLanguage() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let folder = ProcessInfo.processInfo.environment["NX_ONLINE_CAPTURE_DIR"].map(URL.init(fileURLWithPath:))
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for lang in Lang.all {
            let loc = Localizer(lang)
            let friends = OnlineFriends.sample()
            let sheet = try XCTUnwrap(Self.png(FriendsSheet(friends: friends, presence: NextendoPresenceFeed(session: friends.nextendo.session), close: {}),
                                               loc: loc, size: Self.sheetSize), lang.code)
            XCTAssertGreaterThan(sheet.count, 10_000, "the friends sheet draws in \(lang.code)")
            let card = try XCTUnwrap(Self.png(CardPage { NextendoCard(games: Self.games, session: friends.nextendo.session, friends: friends) }, loc: loc, size: Self.cardSize), lang.code)
            XCTAssertGreaterThan(card.count, 5_000, "the online card draws in \(lang.code)")
            if let folder {
                try sheet.write(to: folder.appendingPathComponent("friends-sheet-\(lang.code).png"))
                try card.write(to: folder.appendingPathComponent("online-card-\(lang.code).png"))
            }
            for (state, hosting) in [("start", nil), ("hosting", true), ("joined", false)] as [(String, Bool?)] {
                let panel = PlayTogetherPanel(titleID: "0400C3F00006E000", name: "Mario Kart World", p2p: .sample(hosting: hosting), play: {})
                let png = try XCTUnwrap(Self.png(CardPage { panel.background(DS.Color.surface).clipShape(RoundedRectangle(cornerRadius: 12)) },
                                                 loc: loc, size: Self.panelSize), lang.code)
                XCTAssertGreaterThan(png.count, 5_000, "Play together (\(state)) draws in \(lang.code)")
                if let folder { try png.write(to: folder.appendingPathComponent("together-\(state)-\(lang.code).png")) }
            }
        }
    }

    // MARK: Fixtures

    static let games = [OnlineGame(titleID: "0400C3F00006E000", name: "Mario Kart World"), OnlineGame(titleID: "0100000000010000", name: "Super Mario Odyssey")]

    /// The card on the settings page's background, as the launcher shows it.
    struct CardPage<Content: View>: View {
        @ViewBuilder let content: Content
        var body: some View {
            VStack(alignment: .leading) { content }.padding(DS.Space.l).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(DS.Color.background).launcherAppearance()
        }
    }

    // MARK: Drawing

    private final class Window: NSWindow {
        init(size: NSSize) {
            super.init(contentRect: NSRect(origin: NSPoint(x: -100_000, y: -100_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            isReleasedWhenClosed = false
            colorSpace = .sRGB
            appearance = NSAppearance(named: .darkAqua)
        }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    static func png<V: View>(_ view: V, loc: Localizer, size: CGSize) -> Data? {
        let root = view.environmentObject(PadFocus()).environmentObject(loc).launcherDropdownHost()
            .environment(\.dsSheetMaxHeight, size.height).frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = Window(size: size)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}
