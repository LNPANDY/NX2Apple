import SwiftUI

/// Pure layout calculations for the landscape square-icon grid ("All Software" style).
enum LandscapeGridLayout {
    static func columns(width: CGFloat, accessibilityText: Bool) -> Int {
        let safeWidth = width.isFinite ? max(0, width) : 0
        if accessibilityText {
            return safeWidth >= 800 ? 4 : 3
        }
        if safeWidth < 560 { return 4 }
        if safeWidth < 680 { return 5 }
        if safeWidth < 1080 { return 6 }
        return 7
    }

    static func spacing(width: CGFloat) -> CGFloat {
        (width.isFinite && width >= 960) ? 16 : 12
    }

    static func cornerRadius(width: CGFloat) -> CGFloat {
        (width.isFinite && width >= 960) ? 14 : 12
    }

    static let dockButtonMinHitSize: CGFloat = 44

    static func showsDockSettingsButton(for state: GameState) -> Bool {
        true
    }

    static func horizontalPadding(width: CGFloat) -> CGFloat {
        (width.isFinite && width >= 960) ? 24 : 16
    }

    /// Deterministic 2D stepping over the lazy landscape grid so controller/keyboard navigation
    /// reaches off-screen rows without waiting for `LazyVGrid` to materialize their frames.
    /// Returns `nil` when leaving the top or bottom edge so spatial focus can hand off to bars.
    static func steppedGridIndex(current: Int, count: Int, columns: Int, action: ShellInput.Action) -> Int? {
        guard count > 0, columns > 0, (0..<count).contains(current) else { return nil }
        let row = current / columns
        let col = current % columns
        switch action {
        case .left:
            return col > 0 ? current - 1 : current
        case .right:
            return (col + 1 < columns && current + 1 < count) ? current + 1 : current
        case .up:
            guard row > 0 else { return nil }
            return current - columns
        case .down:
            let nextRowStart = (row + 1) * columns
            guard nextRowStart < count else { return nil }
            return min(count - 1, current + columns)
        default:
            return nil
        }
    }
}

/// Compact dual-icon segmented capsule that switches the landscape library between Cover Flow and Grid.
struct LandscapeModeToggleButton: View {
    let mode: ShellSettingsStore.LandscapeLibraryMode
    var floating: Bool = false
    let action: () -> Void
    @Environment(\.shellIgnoresPress) private var ignoresPress

    var body: some View {
        Button {
            if !ignoresPress() { action() }
        } label: {
            HStack(spacing: 2) {
                segment(symbol: "rectangle.stack", selected: mode == .coverFlow)
                segment(symbol: "square.grid.2x2", selected: mode == .grid)
            }
            .padding(floating ? 3 : 2)
            .background {
                if floating {
                    Capsule().fill(.ultraThinMaterial)
                        .overlay(Capsule().fill(.black.opacity(0.5)))
                }
            }
            .environment(\.colorScheme, .dark)
            .overlay {
                if floating {
                    Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1)
                }
            }
            .frame(minHeight: floating ? 44 : 28)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode == .coverFlow ? ShellStrings.text("Switch to grid view") : ShellStrings.text("Switch to cover flow"))
        .accessibilityIdentifier("library.viewMode")
        .shellTarget("lib.viewMode", radius: 22, action: action)
    }

    private func segment(symbol: String, selected: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: floating ? 14 : 13, weight: .semibold))
            .foregroundStyle(selected ? .black : .white.opacity(0.68))
            .frame(width: floating ? 32 : 28, height: floating ? 30 : 24)
            .background {
                if selected {
                    Capsule().fill(ShellPalette.cream)
                }
            }
    }
}

/// Landscape square-icon wall inspired by the console "All Software" grid, paired with a floating bottom focus dock.
struct LandscapeGridView: View, Equatable {
    @Environment(\.shellNativeBars) private var nativeBars
    @Environment(\.shellFocus) private var focus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    let games: [GameDetail]
    let selected: GameDetail
    let controllers: Int
    let showsHints: Bool
    var obscured = false
    var screenInsets = EdgeInsets()
    let select: (String) -> Void
    let primary: (GameDetail) -> Void
    let openSettings: () -> Void
    let openControllers: () -> Void
    let openShellSettings: () -> Void
    var toggleLayoutMode: (() -> Void)? = nil
    var openHomeScreen: ((String) -> Void)? = nil
    var openCoverPicker: ((String) -> Void)? = nil
    var resetCover: ((String) -> Void)? = nil

    @State private var tapDrivenSelectionID: String?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.games.map(\.game) == rhs.games.map(\.game)
            && lhs.selected.game == rhs.selected.game
            && lhs.controllers == rhs.controllers
            && lhs.showsHints == rhs.showsHints
            && lhs.screenInsets == rhs.screenInsets
            && lhs.obscured == rhs.obscured
    }

    private var position: Int {
        (games.firstIndex { $0.id == selected.id } ?? 0) + 1
    }

    var body: some View {
        GeometryReader { geometry in
            let safeWidth = max(0, geometry.size.width.isFinite ? geometry.size.width : 0)
            let safeHeight = max(0, geometry.size.height.isFinite ? geometry.size.height : 0)
            let short = safeHeight < 520
            let count = LandscapeGridLayout.columns(width: safeWidth, accessibilityText: typeSize.isAccessibilitySize)
            let spacing = LandscapeGridLayout.spacing(width: safeWidth)
            let radius = LandscapeGridLayout.cornerRadius(width: safeWidth)
            let sidePadding = LandscapeGridLayout.horizontalPadding(width: safeWidth)
            let gridColumns = Array(repeating: GridItem(.flexible(), spacing: spacing), count: count)

            ZStack(alignment: .bottom) {
                ShellPalette.background.opacity(0.45)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    if !nativeBars {
                        topBar(short: short)
                            .padding(.horizontal, sidePadding)
                            .padding(.top, CoverFlowView.barTop(short: short))
                            .padding(.bottom, 8)
                    }

                    Rectangle()
                        .fill(.white.opacity(0.10))
                        .frame(height: 1)
                        .accessibilityHidden(true)

                    ScrollViewReader { proxy in
                        ScrollView(.vertical) {
                            LazyVGrid(columns: gridColumns, spacing: spacing) {
                                ForEach(games) { detail in
                                    LandscapeGridTile(
                                        detail: detail,
                                        chosen: detail.id == selected.id,
                                        focused: focus.visible && focus.id == "lib.tile.\(detail.id)",
                                        radius: radius,
                                        select: { id in
                                            tapDrivenSelectionID = id
                                            select(id)
                                        },
                                        primary: primary,
                                        openSettings: openSettings,
                                        openHomeScreen: openHomeScreen,
                                        openCoverPicker: openCoverPicker,
                                        resetCover: resetCover
                                    )
                                    .id(detail.id)
                                }
                            }
                            .padding(.horizontal, sidePadding)
                            .padding(.top, short ? 14 : 18)
                        }
                        .contentMargins(.bottom, short ? 86 : 96, for: .scrollContent)
                        .scrollIndicators(.hidden)
                        .accessibilityIdentifier("library.landscapeGrid")
                        .onAppear {
                            proxy.scrollTo(selected.id, anchor: .center)
                        }
                        .onChange(of: selected.id) { _, id in
                            if tapDrivenSelectionID == id {
                                tapDrivenSelectionID = nil
                                return
                            }
                            tapDrivenSelectionID = nil
                            withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                        .onChange(of: focus.id) { _, id in
                            guard focus.visible, let id, id.hasPrefix("lib.tile.") else { return }
                            let gameID = String(id.dropFirst("lib.tile.".count))
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                                proxy.scrollTo(gameID, anchor: .center)
                            }
                        }
                    }
                }
                .frame(width: safeWidth, height: safeHeight, alignment: .top)

                bottomDockOverlay(width: safeWidth, sidePadding: sidePadding, short: short)
            }
        }
        .sensoryFeedback(.selection, trigger: selected.id)
    }

    private func topBar(short: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            SectionHeading(title: ShellStrings.text("Your games"))
            Text(ShellStrings.text("\(position) of \(games.count)"))
                .shellText(12, .medium, relativeTo: .caption)
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.62))
                .padding(.leading, 4)
            Spacer(minLength: 12)
            if let toggleLayoutMode {
                LandscapeModeToggleButton(mode: .grid, floating: true, action: toggleLayoutMode)
            }
            ControllerChip(count: controllers, action: openControllers)
            ShellSettingsChip(action: openShellSettings)
        }
        .dynamicTypeSize(...(short ? DynamicTypeSize.xxLarge : DynamicTypeSize.accessibility5))
    }

    private func bottomDockOverlay(width: CGFloat, sidePadding: CGFloat, short: Bool) -> some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                stops: [
                    .init(color: ShellPalette.background.opacity(0), location: 0),
                    .init(color: ShellPalette.background.opacity(0.84), location: 0.62),
                    .init(color: ShellPalette.background.opacity(0.95), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: short ? 86 : 96)
            .ignoresSafeArea(edges: [.horizontal, .bottom])
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            bottomDock(width: width)
                .padding(.horizontal, sidePadding)
                .padding(.bottom, short ? 8 : 12)
                .opacity(obscured ? 0 : 1)
                .allowsHitTesting(!obscured)
                .accessibilityHidden(obscured)
        }
    }

    private func bottomDock(width: CGFloat) -> some View {
        let game = selected.game
        let subtitle = dockSubtitle(for: game)
        let showSubtitle = width >= 680 && !subtitle.isEmpty

        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                if game.state == .playable {
                    Circle()
                        .fill(game.state.color)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                } else {
                    StatusLabel(state: game.state)
                        .fixedSize()
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(game.title)
                        .font(ShellFonts.font(15, weight: .bold, relativeTo: .headline))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("hero.title")

                    if showSubtitle {
                        Text(subtitle)
                            .shellType(ShellType.meta)
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .modifier(ShellSelectionTransition(value: game.id, duration: 0.16))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsHints {
                dockHints
            } else {
                dockActions(for: game)
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .frame(minHeight: 52)
        .background {
            Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().fill(.black.opacity(0.45)))
        }
        .environment(\.colorScheme, .dark)
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.focusDock")
    }

    private func dockSubtitle(for game: GameTile) -> String {
        if game.state != .playable, !game.state.explanation.isEmpty {
            return game.state.explanation
        }
        if let recent = game.recentlyPlayed, !recent.isEmpty {
            return recent
        }
        return game.version
    }

    private func dockActions(for game: GameTile) -> some View {
        let joining = game.state.isJoining
        let minHit = LandscapeGridLayout.dockButtonMinHitSize
        return HStack(spacing: 4) {
            Button { primary(selected) } label: {
                Label(game.state.actionTitle, systemImage: game.state.actionSymbol)
                    .font(ShellFonts.font(14, weight: .bold, relativeTo: .subheadline))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 36)
                    .background(ShellPalette.cream, in: Capsule())
                    .opacity(joining ? 0.55 : 1)
                    .frame(minHeight: minHit)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(joining)
            .accessibilityLabel(game.state.actionTitle + ", " + game.title)
            .accessibilityIdentifier("state.action")
            .shellTarget("lib.play", enabled: !joining, radius: ShellFocusTarget.capsule) { primary(selected) }

            if LandscapeGridLayout.showsDockSettingsButton(for: game.state) {
                Button(action: openSettings) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(0.12), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                        .frame(minWidth: minHit, minHeight: minHit)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ShellStrings.text("Game settings") + ", " + game.title)
                .accessibilityIdentifier("settings.open")
                .shellTarget("lib.settings", radius: ShellFocusTarget.capsule, action: openSettings)
            }
        }
    }

    private var dockHints: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                GlyphHint(role: .activate, label: selected.game.state.actionTitle)
                GlyphHint(role: .settings, label: ShellStrings.text("Game settings"))
                GlyphHint(role: .controllers, label: ShellStrings.text("Controllers"))
                GlyphHint(role: .shellSettings, label: ShellStrings.text("Settings"))
            }
            HStack(spacing: 14) {
                GlyphHint(role: .activate, label: selected.game.state.actionTitle)
                GlyphHint(role: .settings, label: ShellStrings.text("Game settings"))
            }
            GlyphHint(role: .activate, label: selected.game.state.actionTitle)
        }
        .padding(.trailing, 10)
        .accessibilityHidden(true)
    }
}

/// One 1:1 square artwork tile inside `LandscapeGridView`.
private struct LandscapeGridTile: View {
    let detail: GameDetail
    let chosen: Bool
    let focused: Bool
    let radius: CGFloat
    let select: (String) -> Void
    let primary: (GameDetail) -> Void
    let openSettings: () -> Void
    let openHomeScreen: ((String) -> Void)?
    let openCoverPicker: ((String) -> Void)?
    let resetCover: ((String) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let game = detail.game
        return Button {
            if chosen {
                primary(detail)
            } else {
                select(detail.id)
            }
        } label: {
            squareArt(for: game)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: radius))
                .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(.white.opacity(0.10), lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    GeometryReader { geometry in
                        let dotSize = max(7, min(11, geometry.size.width * 0.085))
                        let compact = CoverView.usesCompactStateDot(forWidth: geometry.size.width)
                        Group {
                            if !compact, game.state.artworkWarning != nil {
                                AlertStateChip(state: game.state, dotSize: dotSize)
                            } else {
                                StateDot(state: game.state, size: dotSize)
                            }
                        }
                        .padding(max(6, dotSize * 0.8))
                    }
                }
                .overlay {
                    if chosen && !focused {
                        RoundedRectangle(cornerRadius: radius)
                            .strokeBorder(ShellPalette.cream, lineWidth: 2.5)
                    }
                }
                .shadow(color: (chosen && !focused) ? ShellPalette.cream.opacity(0.28) : .black.opacity(0.35),
                        radius: (chosen && !focused) ? 8 : 5, y: 2)
                .scaleEffect((chosen && !focused && !reduceMotion) ? 1.03 : 1)
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: chosen)
                .contentShape(RoundedRectangle(cornerRadius: radius))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Group {
                Button(ShellStrings.text("Play"), systemImage: "play.fill") { primary(detail) }
                    .disabled(game.state != .playable)
                Button(ShellStrings.text("Game settings"), systemImage: "slider.horizontal.3") {
                    select(detail.id); openSettings()
                }
                if let openHomeScreen {
                    Button(ShellStrings.text("Add to Home Screen…"), systemImage: "plus.square") {
                        openHomeScreen(detail.id)
                    }
                }
                if let openCoverPicker {
                    Button(ShellStrings.text("Change Cover…"), systemImage: "photo.on.rectangle.angled") {
                        openCoverPicker(detail.id)
                    }
                }
                if let resetCover, game.hasCustomCover {
                    Button(ShellStrings.text("Reset Cover"), systemImage: "arrow.uturn.backward") {
                        resetCover(detail.id)
                    }
                }
            }
        }
        .shellTarget("lib.tile.\(detail.id)", radius: radius) { primary(detail) }
        .accessibilityLabel([game.title, game.state.title, game.subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint(chosen ? game.state.actionTitle : ShellStrings.text("Double-tap to select"))
        .accessibilityIdentifier("tile.\(detail.id)")
        .accessibilityAction(named: Text(ShellStrings.text("Game settings"))) {
            select(detail.id)
            openSettings()
        }
    }

    private func squareArt(for game: GameTile) -> some View {
        Color.clear.overlay {
            if let icon = game.icon {
                Image(decorative: icon.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else if let banner = game.banner {
                Image(decorative: banner.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                PlaceholderArt(title: game.title, seed: game.id)
            }
        }
        .saturation(game.state == .playable ? 1 : 0)
        .clipped()
    }
}
