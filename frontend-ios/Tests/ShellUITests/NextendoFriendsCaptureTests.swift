#if os(iOS)
import NextendoKit
import SwiftUI
import UIKit
import XCTest
@testable import ShellUI

@MainActor final class NextendoFriendsCaptureTests: XCTestCase {
    func testTheFriendsScreenDrawsOnAPhoneAndATablet() throws {
        let folder = ProcessInfo.processInfo.environment["NX_ONLINE_CAPTURE_DIR"].map(URL.init(fileURLWithPath:))
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        for (device, size) in [("iphone", CGSize(width: 402, height: 874)), ("ipad-sheet", CGSize(width: 704, height: 1000))] {
            let friends = OnlineFriends.sample()
            let host = UIHostingController(rootView: OnlineFriendsView(friends: friends, presence: NextendoPresenceFeed(session: friends.nextendo.session)))
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = host
            window.isHidden = false
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in
                window.layer.render(in: context.cgContext)
            }
            window.isHidden = true
            XCTAssertGreaterThan(Self.colors(in: image), 8, "the friends screen draws on the \(device)")
            let png = try XCTUnwrap(image.pngData())
            if let folder {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: folder.appendingPathComponent("friends-\(device)-\(language).png"))
            }
        }
    }

    func testPlayTogetherDrawsOnAPhone() throws {
        let folder = ProcessInfo.processInfo.environment["NX_ONLINE_CAPTURE_DIR"].map(URL.init(fileURLWithPath:))
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        for (state, hosting) in [("start", nil), ("hosting", true)] as [(String, Bool?)] {
            let view = Form {
                NextendoGameSectionPreview(p2p: .sample(hosting: hosting))
            }
            let host = UIHostingController(rootView: view)
            let window = UIWindow(frame: CGRect(origin: .zero, size: CGSize(width: 402, height: 874)))
            window.rootViewController = host
            window.isHidden = false
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in window.layer.render(in: context.cgContext) }
            window.isHidden = true
            XCTAssertGreaterThan(Self.colors(in: image), 2, "Play together (\(state)) draws")
            let png = try XCTUnwrap(image.pngData())
            if let folder {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: folder.appendingPathComponent("together-iphone-\(state)-\(language).png"))
            }
        }
    }

    func testPlayerSetupDrawsOnAPhone() throws {
        let folder = ProcessInfo.processInfo.environment["NX_ONLINE_CAPTURE_DIR"].map(URL.init(fileURLWithPath:))
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        let devices = P2PFriends.sampleDevices()
        let scenes: [(String, AnyView)] = [
            ("setup", AnyView(Form { PlayerSetupSection(p2p: .sampleSetup()) })),
            ("link-words", AnyView(Form { PlayerSetupSection(p2p: .sampleLinking(words: true)) })),
            ("devices", AnyView(Form {
                RecoveryPhraseSection(p2p: devices, phrase: devices.recoveryPhrase ?? "")
                DevicesSection(p2p: devices)
            })),
        ]
        for (scene, view) in scenes {
            let host = UIHostingController(rootView: view)
            let window = UIWindow(frame: CGRect(origin: .zero, size: CGSize(width: 402, height: 874)))
            window.rootViewController = host
            window.isHidden = false
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            host.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { context in window.layer.render(in: context.cgContext) }
            window.isHidden = true
            XCTAssertGreaterThan(Self.colors(in: image), 2, "player \(scene) draws")
            let png = try XCTUnwrap(image.pngData())
            if let folder {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: folder.appendingPathComponent("player-iphone-\(scene)-\(language).png"))
            }
        }
    }

    private struct NextendoGameSectionPreview: View {
        let p2p: P2PFriends
        var body: some View {
            Section { RoomControls(titleID: "0400C3F00006E000", name: "Mario Kart World", play: {}, p2p: p2p) } header: {
                Text(ShellStrings.text("Play together"))
            } footer: {
                RoomFooter(titleID: "0400C3F00006E000", p2p: p2p)
            }
        }
    }

    private static func colors(in image: UIImage) -> Int {
        guard let cg = image.cgImage, let data = cg.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        var seen = Set<UInt32>()
        for y in stride(from: 0, to: cg.height, by: max(cg.height / 40, 1)) {
            for x in stride(from: 0, to: cg.width, by: max(cg.width / 20, 1)) {
                let pixel = bytes + y * cg.bytesPerRow + x * cg.bitsPerPixel / 8
                seen.insert(UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]))
            }
        }
        return seen.count
    }
}
#endif
