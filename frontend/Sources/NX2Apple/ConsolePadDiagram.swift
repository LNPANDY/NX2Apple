import SwiftUI
import NXCore
import NXLauncher
import PadDiagram

struct ConsolePadDiagram: View {
    let controllers: [ConsoleController]
    let lang: Lang
    var marked: Set<String> = []
    var highlighted: String?
    var tap: ((String) -> Void)?
    @State private var choice = DiagramChoice()

    static func mappingHighlight(row: String?, focused: String?) -> String? {
        if let row { return row }
        guard let focused, focused.hasPrefix("console.map.row.") else { return nil }
        return String(focused.dropFirst("console.map.row.".count))
    }

    static func features(_ controllers: [ConsoleController]) -> PadFeatures {
        guard let pad = controllers.first(where: { $0.player == 1 && $0.kind != .keyboard })
            ?? controllers.first(where: { $0.kind != .keyboard }) else { return PadFeatures(.generic) }
        return pad.features ?? PadFeatures(.match(name: pad.name))
    }

    private func t(_ key: String) -> String { L10n.string(key, lang) }

    var body: some View {
        let features = Self.features(controllers)
        let model = choice.model(features)
        let rear = choice.back(features)
        let lit = Set([highlighted].compactMap { $0 })
        VStack(spacing: DS.Console.Space.s) {
            Group {
                if choice.rear && !rear.isEmpty {
                    RearDiagram(model: model, buttons: rear, cream: LauncherPalette.cream, marked: marked, lit: lit, tap: tap)
                } else {
                    ControllerDiagram(snapshot: PadSnapshot(pressed: elements(lit), features: features),
                                      cream: LauncherPalette.cream, model: model, switchNames: true, marked: elements(marked),
                                      tap: { if let button = $0.switchName { tap?(button) } })
                }
            }
            .aspectRatio(320.0 / 220, contentMode: .fit)
            .allowsHitTesting(tap != nil)
            .accessibilityHidden(true) // Every mapping also has a labelled, adjustable row.
            if tap != nil {
                HStack {
                    let step = { choice.step(1) }
                    Button(action: step) {
                        Label(title(model), systemImage: "gamecontroller")
                        Image(systemName: "chevron.right")
                    }
                    .accessibilityLabel(t("console.mapping.diagram"))
                    .accessibilityValue(title(model))
                    .accessibilityAdjustableAction { choice.step($0 == .increment ? 1 : -1) }
                    .padTarget("console.map.diagram", scope: "console.mapping", activate: step, adjust: { choice.step($0) })
                    if !rear.isEmpty {
                        let flip = { choice.rear.toggle() }
                        Button(action: flip) {
                            Image(systemName: "arrow.triangle.2.circlepath").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(t("console.mapping.flip"))
                        .padTarget("console.map.flip", scope: "console.mapping", activate: flip)
                    }
                }
                .buttonStyle(.plain).font(DS.Console.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
            }
        }
        .onChange(of: highlighted) { button in
            if let button { choice.rear = model.backButtons && ConsolePadLayout.rear.contains(button) }
        }
        .onChange(of: model) { _ in choice.rear = false }
    }

    private func title(_ model: PadModel) -> String {
        let name = model == .generic ? t("console.mapping.generic") : model == .grip ? t("console.mapping.grip") : model.rawValue
        return choice.override == nil ? t("controls.mode.auto") + " · " + name : name
    }

    private func elements(_ buttons: Set<String>) -> Set<PadElement> {
        Set(PadElement.allCases.filter { $0.switchName.map(buttons.contains) == true })
    }
}
