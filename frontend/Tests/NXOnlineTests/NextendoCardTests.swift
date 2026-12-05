import XCTest
@testable import NXCore
@testable import NXModel
@testable import NXOnline
import NextendoKit

@MainActor final class NextendoCardTests: XCTestCase {
    /// Every notice is a sentence of the language files in every language, with its value in it.
    func testEveryNoticeHasItsText() {
        let notices: [NextendoNotice] = [.noClientID, .signedOut, .cancelled, .listener, .expired, .scope, .network, .http("500 boom"),
                                         .refused("access_denied"), .notAllowed(.unverified), .notAllowed(.discordUnlinked),
                                         .notAllowed(.suspended), .notAllowed(.disabled), .notAllowed(.elsewhere), .notAllowed(.unknown), .serverFile]
        for lang in Lang.all {
            let loc = Localizer(lang)
            for notice in notices {
                let text = loc.nextendo(notice, server: "Home server")
                XCTAssertFalse(text.hasPrefix("nextendo."), "\(lang.code) \(notice)")
                XCTAssertFalse(text.contains("%@"), "\(lang.code) \(notice)")
            }
            let http = loc.nextendo(.http("500 boom"), server: "Home server")
            XCTAssertTrue(http.contains("500 boom") && http.contains("Home server"), lang.code)
        }
    }
}
