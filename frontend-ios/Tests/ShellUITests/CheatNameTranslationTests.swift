import Foundation
import Testing
@testable import ShellUI

@Suite struct CheatNameTranslationTests {
    private let languages = ["en", "fr", "ja", "zh-Hans", "zh-Hant", "nl"].map(Locale.Language.init(identifier:))

    @Test func matchesRegionalPreferencesWithoutChangingScripts() {
        for (preferred, expected) in [("fr-CA", "fr"), ("ja-JP", "ja"), ("zh-TW", "zh-Hant"), ("nl-NL", "nl")] {
            let plan = CheatNamePlan(names: ["Infinite Health"], preferred: preferred, supported: languages)
            #expect(plan.groups.first?.target == Locale.Language(identifier: expected))
        }
        #expect(CheatNamePlan.match("zh-TW", in: [.init(identifier: "zh-Hans")]) == nil)
        #expect(CheatNamePlan.match("de-DE", in: languages) == nil)
    }

    @Test func originalAndRestoreCodesShareOneRequest() {
        let names = ["Max HP", "Max HP", "Max HP off", "Max HP (ON)", "Max HP [Author]", "Max HP by Author",
                     "Max HP (Hold ZR+B)", "0xDEADBEEF", "04000000 00AB12CD", "[Author]", "", "123"]
        let plan = CheatNamePlan(names: names, preferred: "fr", supported: languages)
        #expect(plan.groups.map(\.phrases) == [["Max HP"]])
        let display = plan.displayNames(for: ["Max HP": " PV max ", "unknown": "example"])
        #expect(display.count == 6)
        #expect(display["Max HP off"] == "PV max off")
        #expect(display["Max HP (ON)"] == "PV max (ON)")
        #expect(display["Max HP [Author]"] == "PV max [Author]")
        #expect(display["Max HP by Author"] == "PV max by Author")
        #expect(display["Max HP (Hold ZR+B)"] == "PV max (Hold ZR+B)")
    }

    @Test func groupsBySourceAndSkipsThePreferredLanguage() {
        let names = ["Infinite Health", "無限の体力", "无限生命"]
        let plan = CheatNamePlan(names: names, preferred: "en-GB", supported: languages)
        #expect(Set(plan.groups.map(\.source)) == Set(["ja", "zh-Hans"].map(Locale.Language.init(identifier:))))
        #expect(plan.groups.allSatisfy { $0.target.languageCode == .english })
    }

    @Test func missingUnchangedAndEmptyResponsesKeepOriginals() {
        let plan = CheatNamePlan(names: ["Infinite Health", "Max HP", "Moon Jump"], preferred: "ja", supported: languages)
        #expect(plan.displayNames(for: ["Max HP": "   ", "Infinite Health": "Infinite Health"]).isEmpty)
        #expect(plan.displayNames(for: ["Moon Jump": "ムーンジャンプ"]) == ["Moon Jump": "ムーンジャンプ"])
    }
}
