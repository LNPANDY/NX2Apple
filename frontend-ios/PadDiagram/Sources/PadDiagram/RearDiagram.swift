import SwiftUI

/// Looking at the back, the player's right hand is on the left. Only GL and GR are game mapping sources.
public struct RearDiagram: View {
    let model: PadModel
    let buttons: [String]
    let cream: Color
    let marked: Set<String>
    let lit: Set<String>
    let tap: ((String) -> Void)?
    let value: (String) -> String

    public init(model: PadModel, buttons: [String], cream: Color, marked: Set<String> = [],
                lit: Set<String> = [], tap: ((String) -> Void)? = nil, value: @escaping (String) -> String = { _ in "" }) {
        self.model = model
        self.buttons = buttons
        self.cream = cream
        self.marked = marked
        self.lit = lit
        self.tap = tap
        self.value = value
    }

    /// Each pair is ordered as seen from behind. A pad can expose both numbered and indexed buttons.
    nonisolated static func frame(_ key: String, buttons: [String], model: PadModel) -> CGRect {
        let rows = [["GR", "GL"], ["P1", "P3"], ["P2", "P4"], ["BackR", "BackL"], ["BackR2", "BackL2"]]
            .filter { pair in pair.contains(where: buttons.contains) }
        guard let row = rows.firstIndex(where: { $0.contains(key) }) else { return .zero }
        let dense = rows.count > 2
        let inset: CGFloat = model.split ? 52 : 83
        let x = rows[row].first == key ? inset : 320 - inset
        let offset = CGFloat(row) - CGFloat(rows.count - 1) / 2
        let center: CGFloat = rows.count == 1 ? 117 : 100
        let y = center + (dense ? 24 : 42) * offset
        let width: CGFloat = key.hasPrefix("Back") ? 56 : 45
        let height: CGFloat = dense ? 20 : 27
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }

    public var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width / 320, geo.size.height / 220)
            ZStack(alignment: .topLeading) {
                PadShell(model: model, features: PadFeatures(model), cream: cream, scale: s, rear: true)
                ForEach(buttons, id: \.self) { key in
                    let frame = Self.frame(key, buttons: buttons, model: model)
                    let shape = RoundedRectangle(cornerRadius: 9 * s)
                    let label = Text(verbatim: key).font(.system(size: 13 * s, weight: .bold))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(lit.contains(key) ? .black : .white)
                        .frame(width: frame.width * s, height: frame.height * s)
                        .background(lit.contains(key) ? cream : Color(white: 0.24), in: shape)
                        .overlay(shape.stroke(.white.opacity(0.5), lineWidth: 1.5 * s))
                    Group {
                        if let tap, model.backButtons, key == "GL" || key == "GR" {
                            Button { tap(key) } label: {
                                label.padding(4 * s)
                                    .overlay(shape.stroke(marked.contains(key) ? cream : .clear, lineWidth: 2 * s))
                                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(value(key))
                        } else {
                            label
                        }
                    }
                    .accessibilityIdentifier("padMapping.drawing." + key)
                    .position(x: frame.midX * s, y: frame.midY * s)
                }
            }
            .frame(width: 320 * s, height: 220 * s)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
