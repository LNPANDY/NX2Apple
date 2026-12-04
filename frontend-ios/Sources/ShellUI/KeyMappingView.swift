import SwiftUI

/// Active keyboard-mapping screen state: `ControllersView.mappingID` for the shell's global map or a game's ID,
/// plus the currently picked function row (nil when showing the 27-function list).
struct KeyMappingState: Equatable {
    let gameID: String
    var row: String?
}

private struct ShellOpenKeyMappingKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: ((String) -> Void)? = nil
}

extension EnvironmentValues {
    /// Opens the physical keyboard mapping screen for the shell (`ControllersView.mappingID`) or a game.
    var shellOpenKeyMapping: ((String) -> Void)? {
        get { self[ShellOpenKeyMappingKey.self] }
        set { self[ShellOpenKeyMappingKey.self] = newValue }
    }
}

/// Rows and summary helpers for global and per-game physical keyboard mappings (`DM_KEYMAP`).
public enum KeyMappingRows {
    public static let sectionID = "key"
    public static let resetID = "key.reset"
    public static let follow = "follow"

    public static func global(_ map: KeyMap) -> [SettingRow] {
        KeyMap.functions.map { fn in
            let current = map.binding(for: fn)
            return SettingRow(
                id: fn,
                label: KeyMap.functionLabel(fn),
                kind: .choice([]),
                value: current,
                fromShell: current == KeyMap.defaultValue(for: fn)
            )
        }
    }

    public static func game(_ detail: GameDetail) -> [SettingRow] {
        detail.sections.first { $0.id == sectionID }?.rows ?? []
    }

    public static func function(of row: SettingRow) -> String {
        row.id.hasPrefix("key.") ? String(row.id.dropFirst(4)) : row.id
    }

    public static func effectiveValue(of row: SettingRow, inherited: KeyMap?) -> String {
        if row.value == follow {
            return (inherited ?? KeyMap()).binding(for: function(of: row))
        }
        return row.value
    }

    public static func summary(_ rows: [SettingRow]) -> String {
        rows.allSatisfy(\.fromShell) ? ShellStrings.text("Default") : ShellStrings.text("Custom")
    }
}

/// Compact row opening the physical keyboard mapping screen from Controllers or a game's settings.
struct KeyMappingEntryRow: View {
    let gameID: String
    let rows: [SettingRow]
    var targetID: String
    @Environment(\.shellOpenKeyMapping) private var openKeyMapping

    var body: some View {
        let isGame = gameID != ControllersView.mappingID
        Button { openKeyMapping?(gameID) } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ShellStrings.text("Keyboard mapping")).foregroundStyle(.primary)
                    Text(ShellStrings.text(isGame ? "Change keyboard keys for this game only." : "What each keyboard key sends in games."))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(KeyMappingRows.summary(rows)).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .shellTarget(targetID, radius: 11) { openKeyMapping?(gameID) }
        .accessibilityIdentifier("keyMapping.open")
    }
}

/// Full-screen physical keyboard mapping editor supporting touch, keyboard, and controller focus across all 27 functions.
struct KeyMappingCard: View {
    let title: String
    let rows: [SettingRow]
    /// Shell's global keyboard map, inherited by per-game rows marked `follow`. Nil on the global screen.
    var inherited: KeyMap?
    let openRow: String?
    let open: (String) -> Void
    let pick: (String, String) -> Void
    let backToList: () -> Void
    let reset: () -> Void
    let close: () -> Void
    var onChoiceTargets: (([FocusTarget]) -> Void)? = nil
    var onChoiceInput: ((ShellInput.Action) -> Void)? = nil

    @State private var confirmingReset = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shellFocus) private var focus

    private var shown: SettingRow? { openRow.flatMap { id in rows.first { $0.id == id } } }
    private var isGame: Bool { inherited != nil }
    private var changedAny: Bool { !rows.allSatisfy(\.fromShell) }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    EmptyView()
                } footer: {
                    Text(ShellStrings.text(isGame
                        ? "For this game only. A key left alone follows all games. Shift and arrow keys drive the right stick while arrows stay on the D-pad."
                        : "For physical keyboards in games. Shift and arrow keys drive the right stick while arrows stay on the D-pad."))
                }

                ForEach(KeyMap.groups, id: \.title) { group in
                    Section {
                        ForEach(group.functions, id: \.self) { fn in
                            if let row = rows.first(where: { KeyMappingRows.function(of: $0) == fn }) {
                                functionRow(row)
                            }
                        }
                    } header: {
                        Text(group.title)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(ShellPalette.background)
            .accessibilityIdentifier("keyMapping.page")
            .onChange(of: focus.id) { _, id in
                guard focus.visible, shown == nil, let id, id.hasPrefix("kmap.row.") else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
        .toolbar {
            if changedAny {
                ToolbarItem(placement: .primaryAction) {
                    Button { confirmingReset = true } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(ShellStrings.text("Reset"), systemImage: "arrow.counterclockwise")
                                .labelStyle(.titleAndIcon).fixedSize()
                            Label(ShellStrings.text("Reset"), systemImage: "arrow.counterclockwise")
                                .labelStyle(.iconOnly)
                        }
                    }
                    .accessibilityLabel(ShellStrings.text("Reset"))
                    .accessibilityIdentifier("keyMapping.reset")
                    .shellTarget("kmap.reset") { confirmingReset = true }
                }
            }
        }
        .confirmationDialog(ShellStrings.text("Are you sure?"), isPresented: $confirmingReset, titleVisibility: .visible) {
            Button(ShellStrings.text("Reset"), role: .destructive, action: reset)
                .accessibilityIdentifier("keyMapping.reset.confirm")
            Button(ShellStrings.text("Cancel"), role: .cancel) {}
        } message: {
            Text(ShellStrings.text(isGame
                ? "Every keyboard binding follows all games again."
                : "Every keyboard binding returns to its default key."))
        }
        .sheet(isPresented: Binding(get: { shown != nil }, set: { if !$0 { backToList() } })) {
            if let shown {
                keyPickerSheet(for: shown)
            }
        }
    }

    private func functionRow(_ row: SettingRow) -> some View {
        let fn = KeyMappingRows.function(of: row)
        let current = KeyMappingRows.effectiveValue(of: row, inherited: inherited)
        let changed = !row.fromShell
        return Button { open(row.id) } label: {
            HStack(spacing: 12) {
                Text(KeyMap.functionLabel(fn))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if changed {
                    Circle().fill(ShellPalette.cream).frame(width: 7, height: 7).accessibilityHidden(true)
                }
                Text(KeyMap.keyLabel(current))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(changed ? .black : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(changed ? ShellPalette.cream : Color.white.opacity(0.08), in: Capsule())
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(KeyMap.functionLabel(fn))
        .accessibilityValue(KeyMap.keyLabel(current) + (changed ? ", " + ShellStrings.text("Changed") : ""))
        .accessibilityIdentifier("keyMapping.row.\(row.id)")
        .shellTarget("kmap.row.\(row.id)", radius: 12) { open(row.id) }
        .id("kmap.row.\(row.id)")
    }

    private func keyPickerSheet(for row: SettingRow) -> some View {
        let fn = KeyMappingRows.function(of: row)
        let defaultVal = KeyMap.defaultValue(for: fn)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
        return NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let inherited {
                            let inheritedVal = inherited.binding(for: fn)
                            wideKeyOption(
                                row: row,
                                id: KeyMappingRows.follow,
                                title: ShellStrings.text("Follow all games"),
                                badge: KeyMap.keyLabel(inheritedVal)
                            )
                        }
                        if !isGame && !row.fromShell {
                            wideKeyOption(
                                row: row,
                                id: defaultVal,
                                title: ShellStrings.text("Restore default key"),
                                badge: KeyMap.keyLabel(defaultVal)
                            )
                        }
                        wideKeyOption(
                            row: row,
                            id: "none",
                            title: ShellStrings.text("Unbound"),
                            badge: ShellStrings.text("None")
                        )

                        ForEach(KeyMap.pickableKeyGroups, id: \.title) { group in
                            VStack(alignment: .leading, spacing: 10) {
                                Text(group.title)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .textCase(.uppercase)
                                LazyVGrid(columns: columns, spacing: 8) {
                                    ForEach(group.codes, id: \.self) { code in
                                        let codeStr = String(code)
                                        let chosen = row.value == codeStr
                                        let isDefault = codeStr == defaultVal
                                        Button { pick(row.id, codeStr) } label: {
                                            Text(KeyMap.keyCodeName(code))
                                                .font(.subheadline.weight(.semibold))
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.75)
                                                .frame(maxWidth: .infinity, minHeight: 46)
                                                .padding(.horizontal, 6)
                                                .foregroundStyle(chosen ? .black : .white.opacity(0.9))
                                                .background(chosen ? ShellPalette.cream : .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(chosen ? 0 : 0.09)))
                                                .overlay(alignment: .topTrailing) {
                                                    if isDefault {
                                                        Circle()
                                                            .fill(chosen ? .black.opacity(0.5) : .white.opacity(0.35))
                                                            .frame(width: 5, height: 5)
                                                            .padding(6)
                                                    }
                                                }
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(KeyMap.keyCodeName(code))
                                        .accessibilityAddTraits(chosen ? .isSelected : [])
                                        .accessibilityIdentifier("keyMapping.option.\(codeStr)")
                                        .shellTarget("kmap.opt.\(codeStr)", radius: 12) { pick(row.id, codeStr) }
                                        .id("kmap.opt.\(codeStr)")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                }
                .background(ShellPalette.background)
                .onChange(of: focus.id) { _, id in
                    guard focus.visible, let id, id.hasPrefix("kmap.opt.") else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            .navigationTitle(KeyMap.functionLabel(fn))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: backToList) {
                        Label(ShellStrings.text("Keyboard mapping"), systemImage: "chevron.left")
                    }
                    .accessibilityIdentifier("keyMapping.back")
                    .shellTarget("kmap.back", action: backToList)
                }
            }
            .onPreferenceChange(FocusTargets.self) { onChoiceTargets?($0) }
        }
        .modifier(ShellKeyboardNavigation(active: true) { onChoiceInput?($0) })
        .tint(ShellPalette.cream)
        .preferredColorScheme(.dark)
        .presentationSizing(.form)
        .presentationDragIndicator(.visible)
    }

    private func wideKeyOption(row: SettingRow, id: String, title: String, badge: String) -> some View {
        let chosen = row.value == id
        return Button { pick(row.id, id) } label: {
            HStack(spacing: 12) {
                Text(title).font(.body.weight(chosen ? .semibold : .medium))
                Spacer(minLength: 8)
                Text(badge)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(chosen ? .black.opacity(0.75) : .secondary)
                if chosen {
                    Image(systemName: "checkmark").font(.footnote.weight(.bold)).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .foregroundStyle(chosen ? .black : .white.opacity(0.9))
            .background(chosen ? ShellPalette.cream : .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(chosen ? 0 : 0.09)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("keyMapping.option.\(id)")
        .shellTarget("kmap.opt.\(id)", radius: 12) { pick(row.id, id) }
        .id("kmap.opt.\(id)")
    }
}
