import SwiftUI
import PadDiagram

extension ControllerInfo {
    var diagramFeatures: PadFeatures { features ?? PadFeatures(.match(name: name)) }
}

extension PadSnapshot {
    /// GameController reports Nintendo face buttons by printed label. The drawing uses positions.
    /// Keep the original snapshot for menu input and the hold-B gesture.
    var byPosition: Self {
        guard features.labelledFaces else { return self }
        var copy = self
        let swap: [PadElement: PadElement] = [.a: .b, .b: .a, .x: .y, .y: .x]
        copy.pressed = Set(pressed.map { swap[$0] ?? $0 })
        return copy
    }

    func closeLabel(on model: PadModel) -> String {
        let position: PadElement = features.labelledFaces ? .a : .b
        return position.label(on: model)
    }
}

struct DiagramControls: View {
    @Binding var choice: DiagramChoice
    let features: PadFeatures
    let mapping: Bool

    private var title: String {
        let model = choice.model(features)
        let name = model == .generic ? ShellStrings.text("Generic") : model == .grip ? ShellStrings.text("Phone grip") : model.rawValue
        return choice.override == nil ? ShellStrings.text("Auto") + " · " + name : name
    }

    var body: some View {
        HStack {
            Button { choice.step(1) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "gamecontroller")
                    Text(title).lineLimit(1).minimumScaleFactor(0.75)
                    Image(systemName: "chevron.right")
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(ShellStrings.text("Controller diagram"))
            .accessibilityValue(title)
            .accessibilityIdentifier("padMapping.model")
            .accessibilityAdjustableAction { choice.step($0 == .increment ? 1 : -1) }
            .shellTarget("map.diagram", enabled: mapping) { choice.step(1) }
            if !choice.back(features, mapping: mapping).isEmpty {
                Button { choice.rear.toggle() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath").frame(width: 44, height: 44)
                }
                .accessibilityLabel(ShellStrings.text("Turn controller over"))
                .accessibilityIdentifier("padMapping.flip")
                .shellTarget("map.flip", enabled: mapping) { choice.rear.toggle() }
            }
        }
        .onChange(of: features.model) { _, _ in choice.rear = false }
        .frame(maxWidth: .infinity)
        .buttonStyle(.plain).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
    }
}
