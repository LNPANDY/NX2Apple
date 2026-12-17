import SwiftUI
import NXCore
import NXLauncher

/// What the Manage menu of a game's hero does. One closure per item, so the menu (ManageItem.list) and its tests never
/// reach into the launcher's state.
struct ManageActions {
    var rebuild: () -> Void = {}
    var openOnDevice: () -> Void = {}
    var launchWithEngine: (EngineUpstreamKind) -> Void = { _ in }
    var setDefaultEngine: (EngineUpstreamKind) -> Void = { _ in }
    var options: () -> Void = {}
    var saves: () -> Void = {}
    var cheats: () -> Void = {}
    var amiibo: () -> Void = {}
    var changeArtwork: () -> Void = {}
    var rename: () -> Void = {}
    var reveal: () -> Void = {}
    var showLog: () -> Void = {}
    var removeBuildFiles: () -> Void = {}
    var remove: () -> Void = {}
    var delete: () -> Void = {}
}

/// One row of the Manage menu.
struct ManageItem: Identifiable {
    let id: String
    let symbol: String
    let title: String
    var enabled = true
    var destructive = false
    var separatorBefore = false
    var hint: String?   // the tooltip, set on a row that is off to say why
    let run: () -> Void

    /// The menu's rows, in order, built in one place: a new item is one line here. The rules are the ones the system menu had:
    /// Checking the seed can scan gigabytes of shaders. Only do it when recorded inputs cannot decide the row.
    static func list(game: LibraryGame, labels t: (String) -> String, running: Bool, olderTools: Bool, activeBuildID: UUID?,
                     hasBuildFolder: Bool, buildFilesTitle: String? = nil, hasLog: Bool = false, deviceName: String, launching: Bool = false,
                     activeUpstream: EngineUpstreamKind? = nil, builtUpstreams: [EngineUpstreamKind] = [],
                     canRebuildFromSeed: @autoclosure () -> Bool = false,
                     actions a: ManageActions) -> [ManageItem] {
        let hasInputs = !game.inputs["base", default: []].isEmpty || game.inputs[GameLibrary.folderInput] != nil
        var items = [ManageItem(id: "rebuild", symbol: "arrow.clockwise", title: t(olderTools ? "library.rebuild" : "library.buildAgain"),
                                enabled: !running && (hasInputs || canRebuildFromSeed()), run: a.rebuild)]
        if builtUpstreams.count > 1 {
            let current = activeUpstream ?? builtUpstreams.first
            for upstream in builtUpstreams where upstream != current {
                items.append(.init(id: "launch." + upstream.rawValue, symbol: "play.circle",
                                   title: String(format: t("library.launchWithEngine"), upstream.displayName),
                                   enabled: !launching, run: { a.launchWithEngine(upstream) }))
            }
            for upstream in builtUpstreams where upstream != current {
                items.append(.init(id: "default." + upstream.rawValue, symbol: "checkmark.circle",
                                   title: String(format: t("library.setDefaultEngine"), upstream.displayName),
                                   run: { a.setDefaultEngine(upstream) }))
            }
        }
        if game.isReady {
            if game.onDevice {
                items.append(.init(id: "device", symbol: "iphone", title: String(format: t("dev.open"), deviceName),
                                   enabled: !launching, run: a.openOnDevice))
            }
        }
        // Launch options for every game: a game with an iPhone build or none gets the part of the sheet that applies, or the way to build it
        items.append(.init(id: "options", symbol: "slider.horizontal.3", title: t("launch.title"), run: a.options))
        items.append(.init(id: "saves", symbol: "tray.and.arrow.down", title: t("saves.menu"), run: a.saves))
        items.append(.init(id: "cheats", symbol: "wand.and.stars", title: t("cheats.menu"), run: a.cheats))
        items.append(.init(id: "amiibo", symbol: "wave.3.right.circle", title: t("amiibo.menuButton"), run: a.amiibo))
        items.append(.init(id: "artwork", symbol: "photo", title: t("library.changeArtwork"), run: a.changeArtwork))
        items.append(.init(id: "rename", symbol: "pencil", title: t("library.rename"), run: a.rename))
        if game.revealTarget != nil { items.append(.init(id: "reveal", symbol: "folder", title: t("install.reveal"), run: a.reveal)) }
        if game.isReady {
            items.append(.init(id: "log", symbol: "doc.text.magnifyingglass", title: t("library.showLog"), enabled: hasLog,
                               hint: hasLog ? nil : t("library.showLog.none"), run: a.showLog))
        }
        // Remove build files (#232): the whole build folder's removable files, with their size. Never while this game builds. The per-part
        // Free space sheet is Details… on the game's row of Settings > Tools > Build files.
        if hasBuildFolder, let title = buildFilesTitle {
            let building = running && game.id == activeBuildID
            items.append(.init(id: "buildFiles", symbol: "externaldrive.badge.minus", title: title, enabled: !building,
                               hint: building ? t("buildfiles.building") : nil, run: a.removeBuildFiles))
        }
        items.append(.init(id: "remove", symbol: "rectangle.stack.badge.minus", title: t("library.remove"), enabled: game.id != activeBuildID,
                           destructive: true, separatorBefore: true, run: a.remove))
        // Delete moves the game's files to the Trash (GameDeletion). Off while any build runs: it may write into the build folder
        // or the shared app's folder.
        items.append(.init(id: "delete", symbol: "trash", title: t("delete.menu"), enabled: !running, destructive: true,
                           hint: running ? t("delete.busy") : nil, run: a.delete))
        return items
    }

    /// The pad-focus id of the row.
    var padID: String { "manage." + id }
}

/// What a controller's button does around the Manage menu; the rest of the launcher's routing stays in LauncherView.padAction.
enum ManagePad {
    enum Route: Equatable {
        case open       // Y: open the selected game's menu
        case close      // B: close it
        case swallow    // X, Y, L and R while it is open: nothing happens behind it
        case pass       // the D-pad and A (PadFocus moves or activates in the menu's scope), or any button with the menu closed
    }

    static func route(_ action: LauncherGamepad.Action, menuOpen: Bool, sheetOpen: Bool, hasGame: Bool) -> Route {
        if menuOpen {
            switch action {
            case .b: return .close
            case .x, .y, .l, .r, .plus, .select: return .swallow
            case .up, .down, .left, .right, .a: return .pass
            }
        }
        return action == .y && !sheetOpen && hasGame ? .open : .pass
    }

    /// The row a controller lands on when the menu opens: the first one that can be used.
    static func firstFocus(_ items: [ManageItem]) -> String? { items.first { $0.enabled }?.padID }
}

/// The hero's Manage button reports its frame here so the menu opens against it, outside the hero's clipping.
struct ManageAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>?
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

extension View {
    /// Draws the Manage menu over the window when `items` is non-nil, above the button that reported ManageAnchorKey (below it
    /// when there is no room above), with a click anywhere else closing it.
    func manageMenuOverlay(items: [ManageItem]?, label: String, pad: PadFocus, close: @escaping () -> Void) -> some View {
        overlayPreferenceValue(ManageAnchorKey.self) { anchor in
            GeometryReader { g in
                if let items, let anchor {
                    let button = g[anchor]
                    let height = ManageMenuPanel.height(items)
                    let above = button.minY - 8 - height >= ManageMenuPanel.topInset   // not over the top bar
                    ZStack(alignment: .topLeading) {
                        Color.black.opacity(0.001).contentShape(Rectangle()).onTapGesture(perform: close)
                            .accessibilityHidden(true)
                        ManageMenuPanel(items: items, label: label, close: close).environmentObject(pad)
                            .offset(x: min(max(button.minX, 8), max(8, g.size.width - ManageMenuPanel.width - 8)),
                                    y: above ? button.minY - 8 - height : min(button.maxY + 8, max(8, g.size.height - height - 8)))
                    }
                }
            }
        }
    }
}

/// The Manage button's look: the icon and the word, as the system menu's label had them.
struct ManageButtonLabel: View {
    let title: String
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "ellipsis.circle").font(.system(size: 27, weight: .ultraLight))
            Text(title).font(DS.Font.body)
        }
        .foregroundStyle(LauncherPalette.textStrong).contentShape(Rectangle())
    }
}

/// The dropdown: the app's dark surface with its border and radius, a symbol and a label per row, Remove and Delete in red
/// under a divider. Arrow keys move, Return activates, Esc closes (a local key monitor while it is open: the hero's Play button
/// owns Return otherwise); a controller moves by PadFocus in the "manage" scope.
struct ManageMenuPanel: View {
    static let width: CGFloat = 250
    static let rowHeight: CGFloat = 36
    static let topInset: CGFloat = 74   // the top bar (65 pt) and a gap
    static func height(_ items: [ManageItem]) -> CGFloat {
        CGFloat(items.count) * rowHeight + CGFloat(items.filter(\.separatorBefore).count) * 9 + 12
    }

    let items: [ManageItem]
    let label: String
    let close: () -> Void
    @State private var highlighted: Int?
    @State private var monitor: Any?
    @EnvironmentObject private var pad: PadFocus

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if item.separatorBefore { Divider().opacity(0.4).padding(.vertical, 4).padding(.horizontal, 6) }
                row(item, index: index)
            }
        }
        .padding(6)
        .frame(width: Self.width)
        .background(LauncherPalette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(LauncherPalette.ink(0.10)))
        .shadow(color: LauncherPalette.dropdownShadow, radius: 18, y: 6)
        .padScope("manage", pad)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onAppear(perform: startKeys)
        .onDisappear(perform: stopKeys)
    }

    @ViewBuilder private func row(_ item: ManageItem, index: Int) -> some View {
        let tint = item.destructive ? LauncherPalette.danger : LauncherPalette.text
        let button = Button { activate(item) } label: {
            HStack(spacing: 11) {
                Image(systemName: item.symbol).font(.system(size: 13, weight: .medium)).frame(width: 18)
                Text(item.title).font(DS.Font.body).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(tint).opacity(item.enabled ? 1 : 0.4)
            .padding(.horizontal, 10).frame(height: Self.rowHeight)
            .background(highlighted == index && item.enabled ? LauncherPalette.ink(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!item.enabled)
        .help(item.hint ?? "")
        .onHover { inside in if inside && item.enabled { highlighted = index } else if !inside && highlighted == index { highlighted = nil } }
        .accessibilityLabel(item.title)
        if item.enabled { button.padTarget(item.padID, scope: "manage", radius: 8) { activate(item) } }
        else { button }
    }

    private func activate(_ item: ManageItem) {
        guard item.enabled else { return }
        close()
        item.run()
    }

    private func step(_ delta: Int) {
        let usable = items.indices.filter { items[$0].enabled }
        guard !usable.isEmpty else { return }
        if let current = highlighted, let at = usable.firstIndex(of: current) {
            highlighted = usable[(at + delta + usable.count) % usable.count]
        } else {
            highlighted = delta > 0 ? usable.first : usable.last
        }
    }

    private func startKeys() {
        stopKeys()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.command) { close(); return event }
            switch event.keyCode {
            case 123, 124: break
            case 125: step(1)
            case 126: step(-1)
            case 36, 76, 49: if let i = highlighted, items.indices.contains(i) { activate(items[i]) }
            case 53: close()
            case 48: close(); return event
            default: return event
            }
            return nil
        }
    }

    private func stopKeys() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
