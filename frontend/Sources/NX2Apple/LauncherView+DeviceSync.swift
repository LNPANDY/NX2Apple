import AppKit
import SwiftUI
import NXCore
import NXLauncher
import NXModel

/// Keeps `GameLibrary`'s ephemeral on-device framework state synchronized with `DeviceStore` without touching `library.json`.
private struct DeviceFrameworkSyncWiring: ViewModifier {
    @ObservedObject var devices: DeviceStore
    let library: GameLibrary
    @ObservedObject var build: BuildStore
    let performStartupChecks: Bool
    let checkTools: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var lastReachableKey = ""

    private var reachableKey: String {
        let reachable = devices.devices.filter(\.reachable).map(\.id).sorted().joined(separator: ",")
        return "\(devices.installDevice)|\(reachable)"
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: reachableKey) { newKey in
                guard performStartupChecks, newKey != lastReachableKey else { return }
                lastReachableKey = newKey
                let bundleHint = ShellLibrary.load(root: build.shellCachePath).bundleID
                _ = devices.refreshDeviceFrameworks(preferredBundleID: bundleHint)
            }
            .onReceive(devices.$deviceFrameworks) { frameworks in
                library.updateConnectedDeviceFrameworks(frameworks, deviceID: devices.deviceFrameworksDeviceID)
                if performStartupChecks {
                    checkTools()
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active, performStartupChecks {
                    let bundleHint = ShellLibrary.load(root: build.shellCachePath).bundleID
                    _ = devices.refreshDeviceFrameworks(preferredBundleID: bundleHint)
                }
            }
    }
}

extension View {
    func deviceFrameworkSyncWiring(
        devices: DeviceStore,
        library: GameLibrary,
        build: BuildStore,
        performStartupChecks: Bool,
        checkTools: @escaping () -> Void
    ) -> some View {
        modifier(DeviceFrameworkSyncWiring(
            devices: devices,
            library: library,
            build: build,
            performStartupChecks: performStartupChecks,
            checkTools: checkTools
        ))
    }

    /// Connects the game library, save paths, and cloud settings to `SwitchSyncStore` for safe auto-relay after Switch game exits,
    /// paired-device manifest cloud sync, and standard floating sync-success toasts.
    func switchSyncAutoRelayWiring(
        store: SwitchSyncStore,
        library: GameLibrary,
        saveSettings: SaveSettingsStore,
        players: PlayerProfileStore,
        suppressToast: Bool = false
    ) -> some View {
        modifier(SwitchSyncAutoRelayWiring(
            store: store,
            library: library,
            saveSettings: saveSettings,
            players: players,
            suppressToast: suppressToast
        ))
    }

    /// Reuses `ConsoleToastView` at the top for 3 seconds to show Switch sync success notices without cluttering sheet rows.
    func switchSyncToastOverlay(
        store: SwitchSyncStore?,
        suppressed: Bool = false
    ) -> some View {
        modifier(SwitchSyncToastOverlayModifier(store: store, suppressed: suppressed))
    }
}

/// App-level top HUD controller hosting a non-activating, transparent, click-through `NSPanel` centered above the target window and its sheets.
@MainActor final class SwitchSyncToastHUDController {
    private(set) var panel: NSPanel?
    private weak var anchorWindow: NSWindow?
    private var dismissTask: Task<Void, Never>?
    private var pendingShowItem: DispatchWorkItem?
    private var moveObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var closeObserver: NSObjectProtocol?
    private var activeToastID: UUID?

    static func maxToastWidth(for anchorWidth: CGFloat?) -> CGFloat {
        let base = anchorWidth ?? 640
        return min(520, max(240, floor(base - 80)))
    }

    static func computeContentSize(fitting: NSSize, anchorWidth: CGFloat?) -> NSSize {
        let maxPanelWidth = maxToastWidth(for: anchorWidth) + 40
        let width = ceil(min(maxPanelWidth, max(220, fitting.width)))
        let height = ceil(max(64, fitting.height))
        return NSSize(width: width, height: height)
    }

    var isShowing: Bool {
        panel?.isVisible == true && activeToastID != nil
    }

    func attach(to window: NSWindow?) {
        guard window !== anchorWindow else { return }
        detachObservers()
        anchorWindow = window
        guard let window else { return }
        let center = NotificationCenter.default
        moveObserver = center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.repositionPanel() }
        }
        resizeObserver = center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.repositionPanel() }
        }
        closeObserver = center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.hide() }
        }
        repositionPanel()
    }

    func scheduleShow(_ item: SwitchSuccessToast, duration: TimeInterval = ConsoleNoticeQueue.duration) {
        pendingShowItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingShowItem = nil
                self.show(item, duration: duration)
            }
        }
        pendingShowItem = work
        DispatchQueue.main.async(execute: work)
    }

    func show(_ item: SwitchSuccessToast, in preferredWindow: NSWindow? = nil, duration: TimeInterval = ConsoleNoticeQueue.duration) {
        pendingShowItem?.cancel()
        pendingShowItem = nil
        if let preferredWindow {
            attach(to: preferredWindow)
        } else if anchorWindow == nil {
            attach(to: NSApp.mainWindow ?? NSApp.keyWindow)
        }

        dismissTask?.cancel()
        activeToastID = item.id

        let anchorWidth = anchorWindow?.frame.width ?? NSScreen.main?.visibleFrame.width
        let maxToastWidth = Self.maxToastWidth(for: anchorWidth)
        let toast = ConsoleToast(id: item.id, symbol: item.symbol, message: item.text)
        let toastView = ConsoleToastView(toast: toast, maxWidth: maxToastWidth)
            .fixedSize(horizontal: false, vertical: true)
        // B12: Measure real multiline CJK height using an independent NSHostingController.sizeThatFits(in:) at the constrained width,
        // avoiding fittingSize ignoring width constraints or sizingOptions = [] clipping content.
        let measureController = NSHostingController(rootView: toastView)
        let fitted = measureController.sizeThatFits(in: NSSize(width: maxToastWidth + 40, height: 600))
        let contentSize = Self.computeContentSize(fitting: fitted, anchorWidth: anchorWidth)

        let hosting = NSHostingView(rootView: toastView)
        // Prevent NSHostingView from pushing intrinsic constraints into a borderless 2-view NSPanel to avoid macOS DisplayCycle loops.
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(origin: .zero, size: contentSize)
        hosting.layoutSubtreeIfNeeded()

        let hud: NSPanel
        if let existing = panel {
            hud = existing
            hud.contentView = hosting
            hud.setContentSize(contentSize)
        } else {
            let created = NSPanel(
                contentRect: NSRect(origin: .zero, size: contentSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isReleasedWhenClosed = false
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.ignoresMouseEvents = true
            created.hidesOnDeactivate = false
            created.becomesKeyOnlyIfNeeded = true
            created.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
            created.contentView = hosting
            panel = created
            hud = created
        }

        if let anchor = anchorWindow {
            let targetFrame = anchor.frame
            let origin = NSPoint(x: round(targetFrame.midX - contentSize.width / 2), y: round(targetFrame.maxY - contentSize.height - 16))
            hud.setFrame(NSRect(origin: origin, size: contentSize), display: true)
            if hud.parent !== anchor {
                hud.parent?.removeChildWindow(hud)
                anchor.addChildWindow(hud, ordered: .above)
            }
            // addChildWindow resets child window level to match the parent; raise it above floating so it renders over .sheet modals.
            hud.level = NSWindow.Level(rawValue: max(anchor.level.rawValue, NSWindow.Level.floating.rawValue) + 1)
            hud.orderFront(nil)
        } else {
            hud.level = .floating
            if let screen = NSScreen.main {
                let frame = screen.visibleFrame
                let origin = NSPoint(x: round(frame.midX - contentSize.width / 2), y: round(frame.maxY - contentSize.height - 28))
                hud.setFrame(NSRect(origin: origin, size: contentSize), display: true)
            }
            hud.orderFrontRegardless()
        }

        let shownID = item.id
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, duration) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.activeToastID == shownID {
                self?.hide()
            }
        }
    }

    func repositionPanel() {
        guard let hud = panel, let anchor = anchorWindow else { return }
        let targetFrame = anchor.frame
        let size = hud.frame.size
        let nextOrigin = NSPoint(x: round(targetFrame.midX - size.width / 2), y: round(targetFrame.maxY - size.height - 16))
        if hud.frame.origin != nextOrigin {
            hud.setFrameOrigin(nextOrigin)
        }
    }

    func hide() {
        pendingShowItem?.cancel()
        pendingShowItem = nil
        dismissTask?.cancel()
        dismissTask = nil
        activeToastID = nil
        if let hud = panel {
            hud.parent?.removeChildWindow(hud)
            hud.orderOut(nil)
            hud.contentView = nil
            panel = nil
        }
    }

    private func detachObservers() {
        let center = NotificationCenter.default
        if let moveObserver { center.removeObserver(moveObserver); self.moveObserver = nil }
        if let resizeObserver { center.removeObserver(resizeObserver); self.resizeObserver = nil }
        if let closeObserver { center.removeObserver(closeObserver); self.closeObserver = nil }
    }

    deinit {
        pendingShowItem?.cancel()
        dismissTask?.cancel()
        let center = NotificationCenter.default
        if let moveObserver { center.removeObserver(moveObserver) }
        if let resizeObserver { center.removeObserver(resizeObserver) }
        if let closeObserver { center.removeObserver(closeObserver) }
    }
}

private struct WindowAnchorReader: NSViewRepresentable {
    final class AnchorView: NSView {
        var onWindow: (@MainActor (NSWindow?) -> Void)?
        private weak var lastReportedWindow: NSWindow?
        private var hasReported = false

        fileprivate func reportWindowIfNeeded() {
            let win = self.window
            if hasReported, win === lastReportedWindow {
                return
            }
            hasReported = true
            lastReportedWindow = win
            let cb = self.onWindow
            // Hold only a weak reference to NSWindow to avoid objc_release crashes when closing windows.
            DispatchQueue.main.async { [weak win] in
                cb?(win)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportWindowIfNeeded()
        }
    }

    let onWindow: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView(frame: .zero)
        view.onWindow = onWindow
        view.reportWindowIfNeeded()
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.onWindow = onWindow
        nsView.reportWindowIfNeeded()
    }
}

private struct SwitchSyncToastOverlayModifier: ViewModifier {
    let store: SwitchSyncStore?
    let suppressed: Bool

    @State private var hudController = SwitchSyncToastHUDController()
    @State private var lastHandledID: UUID?

    init(store: SwitchSyncStore?, suppressed: Bool) {
        self.store = store
        self.suppressed = suppressed
        _lastHandledID = State(initialValue: store?.lastSuccessToast?.id)
    }

    func body(content: Content) -> some View {
        if let store {
            content
                .background(
                    WindowAnchorReader { win in
                        hudController.attach(to: win)
                    }
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                )
                .onReceive(store.$lastSuccessToast.dropFirst().compactMap { $0 }) { item in
                    guard item.id != lastHandledID else { return }
                    lastHandledID = item.id
                    guard !suppressed else { return }
                    // Defer panel creation/attachment to the next main-loop turn to avoid re-entering AppKit DisplayCycle during SwiftUI sheet dismiss.
                    hudController.scheduleShow(item)
                }
                .onChange(of: suppressed) { nowSuppressed in
                    if nowSuppressed {
                        hudController.hide()
                    }
                }
                .onDisappear {
                    hudController.hide()
                }
        } else {
            content
        }
    }
}

private struct SwitchSyncAutoRelayWiring: ViewModifier {
    let store: SwitchSyncStore
    @ObservedObject var library: GameLibrary
    @ObservedObject var saveSettings: SaveSettingsStore
    @ObservedObject var players: PlayerProfileStore
    let suppressToast: Bool

    func body(content: Content) -> some View {
        content
            .switchSyncToastOverlay(store: store, suppressed: suppressToast)
            .onAppear {
                wireProvider()
                store.reconfigureCloudWatchers()
                store.notifyProvidersReady()
                _ = store.syncPairedDevicesWithCloudIfConfigured()
            }
            .onChange(of: saveSettings.revision) { _ in
                store.bumpConfigGeneration()
                store.reconfigureCloudWatchers()
                _ = store.syncPairedDevicesWithCloudIfConfigured()
                _ = store.notifyCloudOrLocalSaveChanged()
            }
            .onChange(of: players.active.id) { _ in
                store.bumpConfigGeneration()
                store.reconfigureCloudWatchers()
            }
            .onChange(of: library.games.map(\.titleID)) { _ in
                store.reconfigureCloudWatchers()
                _ = store.syncPairedDevicesWithCloudIfConfigured()
            }
    }

    @MainActor
    private static func makeContext(
        configGen: UInt64,
        for rawTitleID: String,
        game: LibraryGame?,
        saveSettings: SaveSettingsStore,
        players: PlayerProfileStore
    ) -> SwitchAutoSyncContext {
        let upper = rawTitleID.uppercased()
        let appPath = game?.appPath ?? ""
        let engine = SaveEngines.forApp(appPath, titleID: upper)
        let override = saveSettings.game(upper)
        let effSave = SaveLocations.effectiveSave(
            titleID: upper,
            appPath: appPath,
            global: saveSettings.global,
            game: override,
            engine: engine
        )
        let localSave = players.active.saveFolder(base: effSave.path, engine: engine)
        let includeDevice = players.active.isDefault
        let slot = players.active.slot ?? 1

        let cloudFolder = switchCloudFolder(for: upper, appPath: appPath, saveSettings: saveSettings)

        return SwitchAutoSyncContext(
            titleID: upper,
            localSave: localSave,
            cloudFolder: cloudFolder,
            slot: slot,
            includeDevice: includeDevice,
            configGeneration: configGen,
            isMacGameRunning: { SaveTransfer.runningOnMac(titleID: upper) },
            hasPendingMacCloudConflict: {
                guard let cloudFolder else { return false }
                let cloudState = SwitchSyncBridge.inspectCloudState(
                    cloudFolder: cloudFolder,
                    titleID: upper,
                    slot: slot,
                    downloadTimeout: 0.0
                )
                let localHash = CloudSaveCheck.localSave(save: localSave, includeDevice: includeDevice)?.hash
                let baseHash = CloudSaveCheck.base(save: localSave)
                let hasPendingPull = CloudSaveCheck.hasPendingPullJournal(save: localSave)
                // R2-06: Share the same decision helper as the "This Mac" baseline row (raw hash; pause auto-write on conflict/corrupt/pending pull).
                return SwitchSyncBridge.evaluateMacCloudRelation(
                    localHash: localHash,
                    baseHash: baseHash,
                    cloudState: cloudState,
                    hasPendingPullJournal: hasPendingPull
                ).pausesSwitchAutoWrite
            }
        )
    }

    @MainActor
    private func wireProvider() {
        store.cloudFolderProvider = { [weak library, weak saveSettings] in
            guard let saveSettings else { return [] }
            return switchDeviceCloudFolders(saveSettings: saveSettings, games: library?.games ?? [])
        }
        store.autoSyncContextProvider = { [weak library, weak saveSettings, weak players, weak store] rawTitleID in
            let upper = rawTitleID.uppercased()
            guard !upper.isEmpty, let saveSettings, let players, let store else { return nil }
            let game = library?.games.first(where: { $0.titleID.uppercased() == upper })
            return Self.makeContext(configGen: store.configGeneration, for: upper, game: game, saveSettings: saveSettings, players: players)
        }
        store.cloudEnabledContextsProvider = { [weak library, weak saveSettings, weak players, weak store] in
            guard let library, let saveSettings, let players, let store else { return [] }
            var seen: Set<String> = []
            var results: [SwitchAutoSyncContext] = []
            for game in library.games {
                let upper = game.titleID.uppercased()
                guard !upper.isEmpty, seen.insert(upper).inserted else { continue }
                let ctx = Self.makeContext(configGen: store.configGeneration, for: upper, game: game, saveSettings: saveSettings, players: players)
                if ctx.cloudFolder != nil {
                    results.append(ctx)
                }
            }
            return results
        }
    }
}

@MainActor
func switchCloudFolder(for titleID: String, appPath: String, saveSettings: SaveSettingsStore) -> URL? {
    let own = GameCloudSaves(titleID: titleID, appPath: appPath).setting
    let cloud = SaveLocations.effectiveCloud(global: saveSettings.global, game: saveSettings.game(titleID), own: own)
    return CloudSaveSync.folder(for: cloud.folder).map { URL(fileURLWithPath: $0, isDirectory: true) }
}

@MainActor
func switchDeviceCloudFolders(saveSettings: SaveSettingsStore, games: [LibraryGame]) -> [URL] {
    if saveSettings.global.cloudOn, let folder = CloudSaveSync.folder(for: saveSettings.global.cloudFolder) {
        return [URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL]
    }

    var seen: Set<URL> = []
    return games.compactMap { game in
        let titleID = game.titleID.uppercased()
        guard !titleID.isEmpty,
              let folder = switchCloudFolder(for: titleID, appPath: game.appPath, saveSettings: saveSettings)?.standardizedFileURL,
              seen.insert(folder).inserted else { return nil }
        return folder
    }
}

extension LauncherView {
    /// PLAN-06: Safe "Fix in Settings" jump: dismiss menu and sheet first, then route to Settings > Library and highlight the target device without writing MTP.
    func beginSwitchRepairNavigation(_ request: SwitchRepairRequest) {
        dropdowns.close()
        pendingSwitchRepair = request
        savesFor = nil
        optionsFor = nil
    }

    func consumePendingSwitchRepairIfNeeded() {
        guard let request = pendingSwitchRepair else { return }
        pendingSwitchRepair = nil
        highlightedSwitchRepair = request
        settingsCategory = .library
        page = .settings
    }

    /// Quiet metadata chip on the Hero indicating the game's `DmGame<TID>.framework` is installed on the connected iOS device.
    @ViewBuilder func deviceFrameworkBadge(_ game: LibraryGame) -> some View {
        if let entry = devices.deviceFramework(for: game.titleID) {
            let deviceTitle = devices.deviceName(entry.deviceUDID)
            ArtworkStatusChip(title: loc.t("dev.onDeviceFrameworkBadge"), symbol: "iphone", color: LauncherPalette.notice)
                .help(String(format: loc.t("dev.onDeviceFrameworkHelp"), deviceTitle))
                .accessibilityIdentifier("hero.deviceFramework")
        }
    }
}
