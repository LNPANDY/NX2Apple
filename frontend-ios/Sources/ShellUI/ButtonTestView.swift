import PadDiagram
import SwiftUI

/// The button test: the active controller drawn whole, each button lighting up while it is held, the sticks moving and the
/// triggers filling as they are pulled. Every button belongs to the test while it is open, so a controller closes it by
/// holding B. Touch closes it with ×, a keyboard with Escape.
struct ButtonTestView: View {
    @Environment(\.shellNativeBars) private var nativeBars
    let snapshot: PadSnapshot?
    let close: () -> Void
    /// How long B is held to close.
    static let holdToClose: Double = 1.5
    @State private var choice = DiagramChoice()
    @State private var holding = false
    @State private var holdTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shellIgnoresPress) private var ignoresPress

    var body: some View {
        Group {
            if nativeBars { nativePage } else { legacyPage }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(nativeBars ? [] : .isModal)
        .accessibilityIdentifier("buttonTest")
        .onChange(of: snapshot?.pressed.contains(.b) ?? false) { _, held in held ? startHold() : stopHold() }
        .onDisappear { holdTask?.cancel() }
    }

    private var controllerName: String {
        snapshot.map { $0.name.isEmpty ? ShellStrings.text("Controller") : $0.name }
            ?? ShellStrings.text("Press any button on a controller")
    }

    private var nativePage: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    Text(controllerName)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20).padding(.top, 16)
                    testContent
                }
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(ShellPalette.background)
    }

    private var legacyPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    if !nativeBars {
                        Text(ShellStrings.text("Button test")).shellType(ShellType.flowTitle(20))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader).accessibilityIdentifier("buttonTest.title")
                    }
                    Text(controllerName)
                        .shellType(ShellType.note).foregroundStyle(.white.opacity(0.62))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !nativeBars {
                    Button { if !ignoresPress() { close() } } label: {
                        Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).frame(width: 44, height: 44)
                            .background(.white.opacity(0.08), in: Circle()).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(ShellStrings.text("Close"))
                    .accessibilityIdentifier("buttonTest.close")
                    .shellTarget("test.close", radius: 22, action: close)
                }
            }
            .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 8)
            Rectangle().fill(ShellPalette.hairline).frame(height: 1)
            ViewThatFits(in: .vertical) {
                testContent.fixedSize(horizontal: false, vertical: true)
                ScrollView { testContent }.scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: nativeBars ? .infinity : 620, maxHeight: nativeBars ? .infinity : nil)
        .background {
            if !nativeBars {
                RoundedRectangle(cornerRadius: 26).fill(Color(red: 0.075, green: 0.075, blue: 0.082))
            }
        }
        .overlay {
            if !nativeBars { RoundedRectangle(cornerRadius: 26).strokeBorder(.white.opacity(0.10)) }
        }
        .shadow(color: .black.opacity(nativeBars ? 0 : 0.5), radius: nativeBars ? 0 : 40)
    }

    private var testContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            let state = snapshot ?? PadSnapshot()
            let model = choice.model(state.features)
            let rear = choice.back(state.features, mapping: false)
            Group {
                if choice.rear && !rear.isEmpty {
                    RearDiagram(model: model, buttons: rear, cream: ShellPalette.cream, lit: state.features.pressed)
                } else {
                    ControllerDiagram(snapshot: state.byPosition, cream: ShellPalette.cream, model: model)
                }
            }
                .aspectRatio(ControllerDiagram.design.width / ControllerDiagram.design.height, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 10)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(ShellStrings.text("Controller"))
                .accessibilityValue(pressedText)
                .accessibilityIdentifier("buttonTest.diagram")
            DiagramControls(choice: $choice, features: state.features, mapping: false)
            Text(pressedText).shellText(14.5, .semibold).foregroundStyle(ShellPalette.cream)
                .lineLimit(2).frame(maxWidth: .infinity, minHeight: 40).multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .accessibilityIdentifier("buttonTest.pressed")
            HStack(spacing: 10) {
                ZStack {
                    Circle().stroke(.white.opacity(0.15), lineWidth: 3)
                    Circle().trim(from: 0, to: holding ? 1 : 0).stroke(ShellPalette.cream, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(verbatim: closeLabel).font(ShellFonts.fixed(10, weight: .bold))
                }.frame(width: 22, height: 22).accessibilityHidden(true)
                Text(ShellStrings.text("Hold \(closeLabel) to close")).shellText(13, .medium, relativeTo: .footnote).foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity).padding(.bottom, 18).padding(.top, 4)
        }
    }

    private var closeLabel: String {
        let model = choice.model(snapshot?.features ?? PadFeatures(.generic))
        return snapshot?.closeLabel(on: model) ?? (model.playStation ? "○" : "B")
    }

    private func name(_ element: PadElement) -> String {
        let model = choice.model(snapshot?.features ?? PadFeatures(.generic))
        switch element {
        case .view: return model.nintendo ? "−" : "View"
        case .menu: return model.nintendo ? "+" : "Menu"
        case .home: return model == .xbox ? "Xbox" : "⌂"
        case .up, .down, .left, .right: return PadMap.label(element.switchName ?? "")
        default: return element.label(on: model)
        }
    }

    private var pressedText: String {
        let positions = snapshot?.byPosition.pressed ?? []
        var pressed = PadElement.allCases.filter(positions.contains).map(name)
        if let extras = snapshot?.features {
            pressed += extras.pressed.sorted()
            if extras.clicked { pressed.append(ShellStrings.text("Touchpad")) }
        }
        return pressed.isEmpty ? ShellStrings.text("No button held") : pressed.joined(separator: " + ")
    }

    private func startHold() {
        withAnimation(.linear(duration: Self.holdToClose)) { holding = true }
        holdTask?.cancel()
        holdTask = Task {
            try? await Task.sleep(for: .seconds(Self.holdToClose))
            if !Task.isCancelled { close() }
        }
    }
    private func stopHold() {
        holdTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { holding = false }
    }
}
