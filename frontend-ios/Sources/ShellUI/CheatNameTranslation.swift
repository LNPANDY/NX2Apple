import Foundation
import NaturalLanguage
import SwiftUI
@preconcurrency import Translation

/// Translate display text only. The model, toggle keys and raw previews always use the source name.
struct CheatName: View {
    let original: String
    let translation: String?

    var body: some View {
        if let translation {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: translation)
                Text(verbatim: original)
                    .shellType(ShellType.note)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(verbatim: original)
        }
    }
}

struct CheatNamePlan: Sendable {
    struct Group: Sendable {
        let source: Locale.Language
        let target: Locale.Language
        let phrases: [String]
    }

    // Keep credits, button chords and paired ON/OFF codes out of the translator.
    private static let suffix = try! NSRegularExpression(
        pattern: #"(?:\s*(?:\[[^\]]*\]|\((?:hold|press)\s+[^)]*\)|\((?:on|off)\))|\s+(?:on|off|by\s+.+))+$"#,
        options: .caseInsensitive
    )
    private static let code = try! NSRegularExpression(pattern: #"(?i)^(?:0x)?[a-f0-9]{8,}(?:\s+[a-f0-9]{8,})*$"#)

    let groups: [Group]
    private let originals: [String: [String]]

    // Prefer the exact regional variant, then match language and script (e.g. fr-CA to fr-FR).
    // A missing Traditional Chinese model must not silently select Simplified Chinese.
    static func match(_ identifier: String, in supported: [Locale.Language]) -> Locale.Language? {
        let requested = Locale.Language(identifier: identifier)
        return supported.first { $0.isEquivalent(to: requested) }
            ?? supported.first { $0.languageCode == requested.languageCode && $0.script == requested.script }
    }

    private static func sourceLanguage(_ phrase: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(phrase)
        let best = recognizer.languageHypotheses(withMaximum: 1).first
        // Short ASCII labels like "Max HP" are ambiguous. Use the community default for uncertain guesses.
        if phrase.utf8.allSatisfy({ $0 < 128 }), (best?.value ?? 0) < 0.9 { return "en" }
        return best?.key.rawValue
    }

    init(names: [String], preferred: String, supported: [Locale.Language]) {
        guard let target = Self.match(preferred, in: supported) else {
            groups = []
            originals = [:]
            return
        }
        var entries: [String: [String]] = [:]
        var byLanguage: [Locale.Language: [String]] = [:]
        for name in Set(names) where !name.isEmpty && name.utf8.count <= 512 {
            let range = NSRange(name.startIndex..., in: name)
            let end = Self.suffix.firstMatch(in: name, range: range)?.range.location ?? range.length
            let phrase = (name as NSString).substring(to: end)
            guard phrase.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 2,
                  Self.code.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)) == nil else { continue }
            if entries[phrase] == nil {
                guard let identifier = Self.sourceLanguage(phrase),
                      let source = Self.match(identifier, in: supported),
                      source.languageCode != target.languageCode else { continue }
                byLanguage[source, default: []].append(phrase)
            }
            entries[phrase, default: []].append(name)
        }
        originals = entries
        groups = byLanguage.map { Group(source: $0.key, target: target, phrases: $0.value.sorted()) }
            .sorted { (-$0.phrases.count, $0.source.minimalIdentifier) < (-$1.phrases.count, $1.source.minimalIdentifier) }
    }

    func displayNames(for responses: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (phrase, value) in responses {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != phrase else { continue }
            for name in originals[phrase] ?? [] {
                result[name] = text + name.dropFirst(phrase.count)
            }
        }
        return result
    }
}

#if DEBUG
extension EnvironmentValues {
    /// ShellDemo supplies deterministic translations because Simulator has no on-device translation service.
    @Entry public var cheatNameFixtures: [String: [String: String]]? = nil
}
#endif

/// Recreate only the translation task when the list or language changes. Toggling a cheat keeps the same task.
struct CheatNameTranslation: View {
    let names: [String]
    @Binding var translations: [String: String]
    @Environment(\.locale) private var locale

    private struct Input: Hashable {
        let names: [String]
        let preferred: String
    }

    var body: some View {
        let preferred = Locale.preferredLanguages.first ?? locale.identifier
        let input = Input(names: names, preferred: preferred)
        Worker(input: input, translations: $translations)
            .id(input)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private struct Worker: View {
        let input: Input
        @Binding var translations: [String: String]
        @State private var plan: CheatNamePlan?
        @State private var remaining: [CheatNamePlan.Group] = []
        @State private var requestedDownload = false
        @State private var readySource: Locale.Language?
        #if DEBUG
        @Environment(\.cheatNameFixtures) private var fixtures
        #endif

        var body: some View {
            Color.clear
                .task {
                    guard !Task.isCancelled else { return }
                    translations = [:]
                    #if DEBUG
                    if let fixtures {
                        let supported = (Array(fixtures.keys) + ["en"]).map(Locale.Language.init(identifier:))
                        let preview = CheatNamePlan(names: input.names, preferred: input.preferred, supported: supported)
                        for group in preview.groups {
                            let responses = fixtures[group.target.languageCode?.identifier ?? ""] ?? [:]
                            translations.merge(preview.displayNames(for: responses)) { _, new in new }
                        }
                        return
                    }
                    #endif
                    #if !targetEnvironment(simulator)
                    let supported = await LanguageAvailability().supportedLanguages
                    let next = await Self.prepare(input, supported: supported)
                    guard !Task.isCancelled else { return }
                    plan = next
                    remaining = next.groups
                    #endif
                }
                .task(id: remaining.first?.source) { await advance() }
                .background {
                    if let group = remaining.first, let plan, readySource == group.source {
                        Color.clear
                            .translationTask(source: group.source, target: group.target) { @Sendable session in
                                do {
                                    for start in stride(from: 0, to: group.phrases.count, by: 32) {
                                        try Task.checkCancellation()
                                        let batch = group.phrases.dropFirst(start).prefix(32)
                                        let requests = batch.map { TranslationSession.Request(sourceText: $0, clientIdentifier: $0) }
                                        let responses = try await session.translations(from: requests)
                                        let mapped = responses.reduce(into: [String: String]()) { values, response in
                                            if let id = response.clientIdentifier { values[id] = response.targetText }
                                        }
                                        let updates = plan.displayNames(for: mapped)
                                        await accept(updates)
                                    }
                                } catch {
                                    // Leave originals in place if a download is declined or translation fails.
                                }
                                await complete()
                            }
                    }
                }
        }

        @concurrent private static func prepare(_ input: Input, supported: [Locale.Language]) async -> CheatNamePlan {
            CheatNamePlan(names: input.names, preferred: input.preferred, supported: supported)
        }

        private func accept(_ updates: [String: String]) {
            guard !Task.isCancelled else { return }
            translations.merge(updates) { _, new in new }
        }

        private func complete() {
            guard !Task.isCancelled, !remaining.isEmpty else { return }
            readySource = nil
            remaining.removeFirst()
        }

        private func advance() async {
            if let group = remaining.first {
                let status = await LanguageAvailability().status(from: group.source, to: group.target)
                guard !Task.isCancelled else { return }
                // At most one language download prompt per list. Installed pairs can run without a prompt.
                if status == .installed || (status == .supported && !requestedDownload) {
                    if status == .supported { requestedDownload = true }
                    readySource = group.source
                    return
                }
                remaining.removeFirst()
            }
        }
    }
}
