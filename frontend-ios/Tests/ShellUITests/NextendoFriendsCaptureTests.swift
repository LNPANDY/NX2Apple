#if os(iOS)
import NextendoKit
import SwiftUI
import UIKit
import XCTest
@testable import ShellUI

/// The friends screen on fixture players at an iPhone's size and at a form sheet's on an iPad, drawn on the Simulator in its language.
/// `TEST_RUNNER_NX_ONLINE_CAPTURE_DIR=<dir> xcodebuild test -scheme ShellUI-Package …` writes the PNGs (fork-checks.yml does).
@MainActor final class NextendoFriendsCaptureTests: XCTestCase {
    func testTheFriendsScreenDrawsOnAPhoneAndATablet() throws {
        let folder = ProcessInfo.processInfo.environment["NX_ONLINE_CAPTURE_DIR"].map(URL.init(fileURLWithPath:))
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        for (device, size) in [("iphone", CGSize(width: 402, height: 874)), ("ipad-sheet", CGSize(width: 704, height: 1000))] {
            let friends = OnlineFriends.sample()
            let host = UIHostingController(rootView: NextendoFriendsView(friends: friends, presence: NextendoPresenceFeed(session: friends.nextendo.session)))
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = host
            window.isHidden = false
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            host.view.layoutIfNeeded()
            // A test bundle has no window scene, so the window is never on screen and drawHierarchy draws white.
            // Rendering the layer tree draws what the views laid out.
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

    /// How many distinct colours a coarse grid of the image holds: a blank capture has one.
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
