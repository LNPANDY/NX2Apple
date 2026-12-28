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

    public var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width / 320, geo.size.height / 220)
            ZStack(alignment: .topLeading) {
                PadShell(model: model, features: PadFeatures(model), cream: cream, scale: s, rear: true)
                ForEach(buttons, id: \.self) { key in
                    let right = ["GR", "R", "P1", "P3"].contains(key)
                    let x: CGFloat = model.split ? 52 : 83
                    let y: CGFloat = buttons.count <= 2 ? 117 : (["P1", "P2"].contains(key) ? 94 : 139)
                    let shape = RoundedRectangle(cornerRadius: 9 * s)
                    Button { tap?(key) } label: {
                        Text(verbatim: key).font(.system(size: 13 * s, weight: .bold))
                            .foregroundStyle(lit.contains(key) ? .black : .white)
                            .frame(width: 45 * s, height: 27 * s)
                            .background(lit.contains(key) ? cream : Color(white: 0.24), in: shape)
                            .overlay(shape.stroke(.white.opacity(0.5), lineWidth: 1.5 * s))
                            .padding(4 * s)
                            .overlay(shape.stroke(marked.contains(key) ? cream : .clear, lineWidth: 2 * s))
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(tap == nil || !model.backButtons)
                    .accessibilityValue(value(key))
                    .accessibilityIdentifier("padMapping.drawing." + key)
                    .position(x: (right ? x : 320 - x) * s, y: y * s)
                }
            }
            .frame(width: 320 * s, height: 220 * s)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
