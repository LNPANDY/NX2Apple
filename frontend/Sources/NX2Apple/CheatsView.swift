import AppKit
import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// The Cheats sheet (#97): a game's cheat files, an on / off switch per cheat, an import by drop or pick, and a copy to the
/// iPhone or iPad the game was installed on. The files and what the switches write are CheatFiles.swift (the contract of
/// docs/frontends.md "Cheats"), so this is only the view. It never touches a running game: the host reads the files when it
/// starts (or on its own Reload cheats).
struct CheatsView: View {
    @ObservedObject var m: BuildStore
    @EnvironmentObject var loc: Localizer
    @ObservedObject var library: GameLibrary
    let gameID: UUID
    var devicectl: DeviceControl? = nil   // tests and the visual QA hand in a stand-in
    var support: URL? = nil               // the Application Support folder, tests use a temporary one
    var cheatFetchTransport: CheatFetchTransport = URLSessionCheatFetchTransport()
    var cheatSlipsTokenStore: CheatSlipsTokenStore = KeychainCheatSlipsTokenStore.shared
    var dropped = false                   // the drop highlight drawn from the start (visual QA)
    var initialOtherFilesExpanded = false
    var onStartedFastBake: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var focus: PadFocus

    @State var files: [CheatFiles.Found] = []
    @State private var cheats: [CheatFiles.Cheat] = []
    @State var on: Set<String> = []
    @State private var master = true
    @State private var safeMode = false
    @State private var tripped: CheatFiles.TrippedReceipt?
    @State var fetchReceipt: CheatFetchReceipt?
    @State var busy = false
    @State var fetchingOnline = false
    @State var cachedOnlineCandidate: CheatOnlinePreview?
    @State var activePreview: CheatOnlinePreview?
    @State var showingCheatSlipsSheet = false
    @State var hasCheatSlipsToken = false
    @State var autoFetchAfterTokenSave = false
    @State var pendingAutoFetchOnSheetDismiss = false
    @State var fetchFailurePrompt: CheatFetchFailurePrompt?
    @State var otherFilesExpanded = false
    @State var onlineLookupOverride: CheatOnlineLookupStatus?
    @State var result: (text: String, ok: Bool)?
    @State var fixupsMetadata = CheatMainFixupsMetadata()
    @State var trampolinesMetadata: CheatTrampolineMetadata?
    @State private var seedBuildID: String?
    @State private var bundle = ""
    @State private var hasUsableSeed = false
    @State private var supportsFastBakeTools = false
    @State private var loadGeneration: UInt64 = 0
    @State private var tokenLoadGeneration: UInt64 = 0
    @State var actionGeneration: UInt64 = 0

    private struct RefreshPayload: Sendable {
        var files: [CheatFiles.Found]
        var master: Bool
        var safeMode: Bool
        var tripped: CheatFiles.TrippedReceipt?
        var fetchReceipt: CheatFetchReceipt?
        var hasCheatSlipsToken: Bool
        var fixups: CheatMainFixupsMetadata
        var trampolines: CheatTrampolineMetadata?
        var seedBuildID: String?
        var cheats: [CheatFiles.Cheat]
        var on: Set<String>
        var bundle: String
        var hasUsableSeed: Bool
        var supportsFastBakeTools: Bool
    }

    var game: LibraryGame? { library.games.first { $0.id == gameID } }
    private var deviceName: String { game.map { m.devices.deviceName($0.installedDevice) } ?? "iPhone" }

    var cheatFiles: CheatFiles? {
        guard let game else { return nil }
        return support.map { CheatFiles(titleID: game.titleID, support: $0) } ?? CheatFiles(titleID: game.titleID)
    }

    var buildID: String? {
        fixupsMetadata.buildID
            ?? trampolinesMetadata?.buildID
            ?? seedBuildID
            ?? CheatFiles.normalizedBuildID(game?.lastBuildID)
    }
    var current: CheatFiles.Found? { buildID.flatMap { id in files.first { $0.buildID == id } } }
    private var canCopy: Bool { !busy && (game?.onDevice ?? false) && !bundle.isEmpty && !files.isEmpty }
    var canFetchOnline: Bool {
        guard !busy, !fetchingOnline, let game else { return false }
        return CheatFetcher.normalizedHex16(game.titleID) != nil
            && buildID.flatMap({ CheatFetcher.normalizedHex16($0, allow32: true) }) != nil
    }
    private var capabilitySummary: CheatsCapabilitySummary { CheatsCapabilitySummary(cheats: cheats) }
    private var showsIOSGuidance: Bool {
        guard let game else { return false }
        return game.cheatsNeedIOSNote || game.hasIOSBuild(shellRoot: m.shellRoot)
    }
    private var hasBakeableCodeCheats: Bool {
        capabilitySummary.codeNeedsBake > 0 || capabilitySummary.codeBaked > 0
    }
    private var canFastBake: Bool {
        guard !busy, !m.running, showsIOSGuidance, current != nil, hasBakeableCodeCheats else { return false }
        return hasUsableSeed && supportsFastBakeTools
    }
    private var fastBakeDisabledReason: String? {
        guard showsIOSGuidance, current != nil, hasBakeableCodeCheats else { return nil }
        if m.running { return loc.t("cheats.fastBakeBusy") }
        if !supportsFastBakeTools {
            return loc.t("cheats.fastBakeToolsOld")
        }
        if !hasUsableSeed { return loc.t("cheats.fastBakeNoSeed") }
        return nil
    }
    private var fastBakeDeliveryHint: String? {
        guard showsIOSGuidance, current != nil, hasBakeableCodeCheats else { return nil }
        if m.devices.exportIPA {
            if m.devices.exportOneGame { return loc.t("cheats.fastBakeWinHint.oneGame") }
            if m.devices.exportFramework { return loc.t("cheats.fastBakeWinHint.framework") }
            return loc.t("cheats.fastBakeWinHint.shared")
        }
        if m.devices.installDevice.isEmpty || m.devices.signingTeam.isEmpty {
            return loc.t("shell.needsDevice")
        }
        return nil
    }
    var shown: [CheatFiles.Cheat] {
        cheats.filter { !$0.pairOff && !($0.kind == .label && ($0.name.isEmpty || $0.isSectionMarker)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DSSheetHeader(title: loc.t("cheats.title"), message: game?.displayName(loc.lang) ?? "")
                .padding(.horizontal, DSSheetInsets.horizontal).padding(.top, DSSheetInsets.vertical).padding(.bottom, DS.Space.s)
            GeometryReader { geo in
                ScrollView(.vertical) {
                    CheatsContentLayout(minHeight: geo.size.height, spacing: DS.Space.s) {
                        if let tripped { fuseTrippedBanner(tripped) }
                        buildCard
                        CheatsFetchCard(
                            receipt: fetchReceipt,
                            hasBuildID: buildID != nil,
                            buildID: buildID,
                            fetching: fetchingOnline,
                            hasCheatSlipsToken: hasCheatSlipsToken,
                            onlineLookupOverride: onlineLookupOverride,
                            hasOnlineCandidate: cachedOnlineCandidate != nil && cachedOnlineCandidate?.buildID == buildID,
                            onViewOnlineCandidate: { activePreview = cachedOnlineCandidate },
                            onOpenCheatSlips: { openSafeCheatSlipsURL($0) },
                            onConfigureCheatSlips: { openCheatSlipsConfig(autoFetchOnSave: true) }
                        )
                        if current != nil, capabilitySummary.totalActive > 0 {
                            CheatsOverviewCard(
                                summary: capabilitySummary,
                                showsIOSGuidance: showsIOSGuidance,
                                canFastBake: canFastBake,
                                fastBakeDisabledReason: fastBakeDisabledReason,
                                fastBakeDeliveryHint: fastBakeDeliveryHint,
                                onFastBake: startFastBakeCheats
                            )
                        } else if showsIOSGuidance {
                            iosNoteCard
                        }
                        if files.isEmpty { emptyCard } else { listCard }
                        actions
                        if busy {
                            HStack(spacing: 10) {
                                ProgressView().controlSize(.small)
                                Text(loc.t("cheats.copying")).font(DS.Font.body).foregroundStyle(DS.Color.textSecondary)
                            }
                        } else if let result {
                            HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                                Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(result.ok ? DS.Color.statusSuccess : DS.Color.statusWarning).accessibilityHidden(true)
                                Text(result.text).font(DS.Font.body).foregroundStyle(DS.Color.textPrimary).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.horizontal, DSSheetInsets.horizontal)
                }
            }
            HStack(spacing: DS.Space.s) {
                Text(loc.t("cheats.note") + ((game?.onDevice ?? false) ? " " + String(format: loc.t("cheats.noteDevice"), deviceName) : "")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DS.Space.xs)
                DSSheetPrimaryButton(loc.t("launch.done")) { dismiss() }.disabled(busy)
                .padTarget("cheats.done", scope: "cheats", focusColor: DS.Color.accentOn, enabled: !busy) { if !busy { dismiss() } }
            }
            .padding(.horizontal, DSSheetInsets.horizontal).padding(.top, DS.Space.s).padding(.bottom, DSSheetInsets.vertical)
        }
        .padScope("cheats", focus)
        .frame(width: 640, height: 800)
        .dsSheetSurface()
        .modifier(GameFilesDrop(enabled: !busy && !fetchingOnline, label: loc.t("cheats.dropHint"), targeted: dropped) { importPaths($0) })
        .onAppear {
            otherFilesExpanded = initialOtherFilesExpanded
            refresh()
        }
        .onDisappear {
            loadGeneration &+= 1
            tokenLoadGeneration &+= 1
            actionGeneration &+= 1
            autoFetchAfterTokenSave = false
            pendingAutoFetchOnSheetDismiss = false
        }
        .sheet(item: $activePreview) { preview in
            CheatsFetchPreviewSheet(
                preview: preview,
                onKeepLocal: {
                    activePreview = nil
                    result = (loc.t("cheats.fetch.statusPreserved"), true)
                },
                onMergeAdded: { applyOnlinePreview(preview, mergeOnly: true) },
                onReplaceWithOnline: { applyOnlinePreview(preview, mergeOnly: false) }
            )
            .environmentObject(loc)
            .environmentObject(focus)
        }
        .onChange(of: activePreview != nil) { open in
            focus.scope = open ? "cheatsPreview" : (showingCheatSlipsSheet ? "cheatsSlips" : "cheats")
        }
        .sheet(isPresented: $showingCheatSlipsSheet) {
            CheatSlipsTokenSheet(
                tokenStore: cheatSlipsTokenStore,
                transport: cheatFetchTransport,
                dismissOnSave: autoFetchAfterTokenSave,
                onChanged: {
                    refreshTokenState()
                },
                onTokenSaved: {
                    hasCheatSlipsToken = true
                    if autoFetchAfterTokenSave {
                        autoFetchAfterTokenSave = false
                        pendingAutoFetchOnSheetDismiss = true
                    }
                }
            )
            .environmentObject(loc)
            .environmentObject(focus)
        }
        .onChange(of: showingCheatSlipsSheet) { open in
            focus.scope = open ? "cheatsSlips" : (activePreview != nil ? "cheatsPreview" : "cheats")
            if !open {
                autoFetchAfterTokenSave = false
                if pendingAutoFetchOnSheetDismiss {
                    pendingAutoFetchOnSheetDismiss = false
                    if canFetchOnline {
                        fetchOnlineCheats()
                    }
                }
            }
        }
        .alert(
            loc.t("cheats.fetch.failedAlertTitle"),
            isPresented: Binding(get: { fetchFailurePrompt != nil }, set: { if !$0 { fetchFailurePrompt = nil } }),
            presenting: fetchFailurePrompt
        ) { prompt in
            Button(loc.t("cheats.fetch.configureNow")) { acceptFailurePromptConfigure() }
            if case .cheatSlipsFound(_, let webURL) = prompt, let webURL {
                Button(loc.t("cheats.fetch.openCheatSlips")) { acceptFailurePromptOpen(webURL) }
            }
            Button(loc.t("cheats.fetch.later"), role: .cancel) { fetchFailurePrompt = nil }
        } message: { prompt in
            Text(failurePromptMessage(prompt))
        }
    }

    // ---- the cards ----

    func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        DSSection("", content)
    }

    /// Prominent banner shown after the 30-second anti-crash fuse automatically disabled suspect cheats.
    private func fuseTrippedBanner(_ receipt: CheatFiles.TrippedReceipt) -> some View {
        let detail = receipt.disabledMaster
            ? loc.t("cheats.fuseTrippedMaster")
            : String(format: loc.t("cheats.fuseTrippedItems"), receipt.disabled.joined(separator: ", "))
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(DS.Color.statusWarning)
                .frame(width: 26)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(loc.t("cheats.fuseTrippedTitle"))
                    .font(DS.Font.body.weight(.semibold))
                    .foregroundStyle(DS.Color.textPrimary)
                Text(detail)
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(loc.t("cheats.fuseDismiss")) { dismissTripped() }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .fixedSize(horizontal: true, vertical: false)
                .padTarget("cheats.fuseDismiss", scope: "cheats") { dismissTripped() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(DS.Color.statusWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(DS.Color.statusWarning.opacity(0.42), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    /// The build the game is, and the master switch.
    private var buildCard: some View {
        card {
            HStack(spacing: 14) {
                Image(systemName: "number").font(.system(size: 16, weight: .light)).foregroundStyle(DS.Color.symbolDefault).frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(loc.t("cheats.buildLabel")).font(DS.Font.body)
                    Text(buildID ?? loc.t("cheats.buildUnknown")).font(buildID == nil ? DS.Font.callout : DS.Font.mono)
                        .foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
            }
            .padding(.horizontal, 18).padding(.vertical, 9)
            DS.Color.separator.frame(height: 1).padding(.leading, DS.Space.m)
            HStack(spacing: 14) {
                Image(systemName: "power").font(.system(size: 16, weight: .light)).foregroundStyle(DS.Color.symbolDefault).frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(loc.t("cheats.master")).font(DS.Font.body)
                    if safeMode { DSInlineWarning(loc.t("cheats.safeMode")) }
                }
                Spacer(minLength: 12)
                Toggle("", isOn: Binding(get: { master }, set: { setMaster($0) })).toggleStyle(CheatSwitchStyle()).labelsHidden()
                    .accessibilityLabel(loc.t("cheats.master"))
                    .padTarget("cheats.master", scope: "cheats") { setMaster(!master) }
            }
            .padding(.horizontal, 18).padding(.vertical, 9)
        }
    }

    /// Code cheats do not run on iPhone or iPad, data cheats do: said once, calmly, with the switches left usable for a Mac build.
    private var iosNoteCard: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "info.circle").font(.system(size: 16, weight: .light)).foregroundStyle(LauncherPalette.secondaryText).frame(width: 26)
            Text(loc.t("cheats.iosNote")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.vertical, 11)
        .background(LauncherPalette.ink(0.04), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    private var emptyCard: some View {
        card {
            VStack(spacing: 10) {
                Image(systemName: "square.and.arrow.down").font(.system(size: 26, weight: .light)).foregroundStyle(LauncherPalette.secondaryText)
                Text(loc.t("cheats.empty")).font(DS.Font.body).foregroundStyle(DS.Color.textSecondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 150).padding(18)
        }
    }

    /// Fetch online, CheatSlips configuration, import, the folder, and the copy to the device.
    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                fetchButton
                cheatSlipsButton
                importButton
                folderButton
                Spacer(minLength: 8)
                copyDeviceButton
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    fetchButton
                    cheatSlipsButton
                    importButton
                    Spacer(minLength: 0)
                }
                HStack(spacing: 10) {
                    folderButton
                    Spacer(minLength: 0)
                    copyDeviceButton
                }
            }
        }
        .buttonStyle(LauncherSecondaryButtonStyle())
    }

    private var fetchButton: some View {
        Button(loc.t("cheats.fetchOnline")) { fetchOnlineCheats() }.disabled(!canFetchOnline)
            .fixedSize(horizontal: true, vertical: false)
            .padTarget("cheats.fetch", scope: "cheats", enabled: canFetchOnline) { if canFetchOnline { fetchOnlineCheats() } }
    }

    private var cheatSlipsButton: some View {
        Button(loc.t("cheats.fetch.configureCheatSlips")) { openCheatSlipsConfig(autoFetchOnSave: false) }.disabled(busy || fetchingOnline)
            .fixedSize(horizontal: true, vertical: false)
            .padTarget("cheats.cheatslips", scope: "cheats", enabled: !busy && !fetchingOnline) {
                if !busy && !fetchingOnline { openCheatSlipsConfig(autoFetchOnSave: false) }
            }
    }

    private var importButton: some View {
        Button(loc.t("cheats.import")) { pick() }.disabled(busy || fetchingOnline)
            .fixedSize(horizontal: true, vertical: false)
            .padTarget("cheats.import", scope: "cheats", enabled: !busy && !fetchingOnline) { if !busy && !fetchingOnline { pick() } }
    }

    private var folderButton: some View {
        Button(loc.t("cheats.showFolder")) { showFolder() }
            .fixedSize(horizontal: true, vertical: false)
            .padTarget("cheats.folder", scope: "cheats") { showFolder() }
    }

    @ViewBuilder private var copyDeviceButton: some View {
        if game?.onDevice ?? false {
            Button(String(format: loc.t("cheats.toDevice"), deviceName)) { copyToDevice() }.disabled(!canCopy || fetchingOnline)
                .fixedSize(horizontal: true, vertical: false)
                .padTarget("cheats.toDevice", scope: "cheats", enabled: canCopy && !fetchingOnline) { if canCopy && !fetchingOnline { copyToDevice() } }
        }
    }

    // ---- what the controls do ----

    func refresh() {
        guard let cheatFiles, let game else { return }
        loadGeneration &+= 1
        let gen = loadGeneration
        let targetID = game.id
        let titleID = game.titleID
        let appPath = game.appPath
        let iosAppPath = game.iosAppPath
        let ipaPath = game.ipaPath
        let shellRoot = m.shellRoot
        let seedRoot = m.seedCacheRoot
        let repoPath = m.repo.path
        let persistedBuildID = game.lastBuildID
        let isRunning = CheatsView.running(game: game)
        let tokenStore = cheatSlipsTokenStore

        Task.detached(priority: .userInitiated) {
            if !isRunning {
                cheatFiles.recoverIfArmed()
            }
            let found = cheatFiles.found()
            let masterOn = cheatFiles.masterOn
            let isSafeMode = cheatFiles.safeMode
            let trippedReceipt = cheatFiles.readTripped()
            let savedFetchReceipt = cheatFiles.readFetchReceipt()
            let tokenConfigured = tokenStore.hasToken
            let fixups = CheatFiles.mainFixupsMetadata(
                appPath: appPath,
                iosAppPath: iosAppPath,
                ipaPath: ipaPath,
                titleID: titleID,
                shellRoot: shellRoot
            )
            let trampolines = CheatFiles.trampolinesMetadata(
                appPath: appPath,
                iosAppPath: iosAppPath,
                ipaPath: ipaPath,
                titleID: titleID,
                shellRoot: shellRoot
            )
            let seedID = CheatFiles.seedBuildID(titleID: titleID, seedRoot: seedRoot)
            let activeBuildID = fixups.buildID
                ?? trampolines?.buildID
                ?? seedID
                ?? CheatFiles.normalizedBuildID(persistedBuildID)
            let matched = activeBuildID.flatMap { id in found.first { $0.buildID == id } }
            let parsedCheats: [CheatFiles.Cheat]
            let enabledKeys: Set<String>
            if let file = matched {
                parsedCheats = cheatFiles.cheats(of: file, rxEnd: fixups.mainRxEnd, trampolines: trampolines) ?? []
                enabledKeys = cheatFiles.enabled(file.buildID)
            } else {
                parsedCheats = []
                enabledKeys = []
            }
            let bundleID = iosAppPath.isEmpty
                ? ""
                : (NSDictionary(contentsOfFile: iosAppPath + "/Info.plist")?["CFBundleIdentifier"] as? String ?? "")
            let seedUsable = BuildSeedCache.inspect(titleID: titleID, seedRoot: seedRoot, repoPath: repoPath).isUsable
            let toolsSupported = RepoLayout.supportsBuildSeed(repoPath) && RepoLayout.supportsCheatDir(repoPath)
            let payload = RefreshPayload(
                files: found,
                master: masterOn,
                safeMode: isSafeMode,
                tripped: trippedReceipt,
                fetchReceipt: savedFetchReceipt,
                hasCheatSlipsToken: tokenConfigured,
                fixups: fixups,
                trampolines: trampolines,
                seedBuildID: seedID,
                cheats: parsedCheats,
                on: enabledKeys,
                bundle: bundleID,
                hasUsableSeed: seedUsable,
                supportsFastBakeTools: toolsSupported
            )
            await MainActor.run {
                guard loadGeneration == gen, self.game?.id == targetID else { return }
                files = payload.files
                master = payload.master
                safeMode = payload.safeMode
                tripped = payload.tripped
                fetchReceipt = payload.fetchReceipt
                hasCheatSlipsToken = payload.hasCheatSlipsToken
                fixupsMetadata = payload.fixups
                trampolinesMetadata = payload.trampolines
                seedBuildID = payload.seedBuildID
                cheats = payload.cheats
                on = payload.on
                bundle = payload.bundle
                hasUsableSeed = payload.hasUsableSeed
                supportsFastBakeTools = payload.supportsFastBakeTools
                if let liveBuildID = payload.fixups.buildID ?? payload.trampolines?.buildID ?? payload.seedBuildID {
                    library.recordBuildID(liveBuildID, for: targetID)
                }
            }
        }
    }

    func refreshTokenState() {
        guard let game else { return }
        tokenLoadGeneration &+= 1
        let gen = tokenLoadGeneration
        let targetID = game.id
        let tokenStore = cheatSlipsTokenStore
        Task.detached(priority: .userInitiated) {
            let configured = tokenStore.hasToken
            await MainActor.run {
                guard tokenLoadGeneration == gen, self.game?.id == targetID else { return }
                hasCheatSlipsToken = configured
            }
        }
    }

    struct FastBakeLaunchParams: Equatable {
        let titleID: String
        let targetName: String
        let outDir: String?
        let gameName: String
        let existingMacAppPath: String?
        let cheatsDir: String
        let autoFetchCheats: Bool
        let knownArchivePath: String?
    }

    static func fastBakeLaunchParams(for game: LibraryGame, libraryFolder: String, cheatsDir: String) -> FastBakeLaunchParams {
        let resolvedOutDir = ToolsAge.resolvedOutputDirectory(for: game, libraryFolder: libraryFolder)
        return FastBakeLaunchParams(
            titleID: game.titleID,
            targetName: BuildTarget.ios,
            outDir: resolvedOutDir.isEmpty ? nil : resolvedOutDir,
            gameName: game.name,
            existingMacAppPath: game.nxnativeMacBuildForRefresh?.appPath,
            cheatsDir: cheatsDir,
            autoFetchCheats: false,
            knownArchivePath: game.archivePath.isEmpty ? nil : game.archivePath
        )
    }

    private func startFastBakeCheats() {
        guard canFastBake, let game, let cheatFiles else { return }
        let params = Self.fastBakeLaunchParams(
            for: game,
            libraryFolder: library.folder,
            cheatsDir: cheatFiles.folder.path
        )
        m.startFastRefresh(
            titleID: params.titleID,
            targetName: params.targetName,
            outDir: params.outDir,
            gameName: params.gameName,
            existingMacAppPath: params.existingMacAppPath,
            cheatsDir: params.cheatsDir,
            autoFetchCheats: params.autoFetchCheats,
            knownArchivePath: params.knownArchivePath
        )
        onStartedFastBake?()
        dismiss()
    }

    private func dismissTripped() {
        cheatFiles?.clearTripped()
        tripped = nil
    }

    func set(_ cheat: CheatFiles.Cheat, _ value: Bool) {
        guard let cheatFiles, let file = current else { return }
        var next = on
        if value { next.insert(cheat.key) } else { next.remove(cheat.key) }
        do {
            try cheatFiles.writeEnabled(file.buildID, cheats: cheats, on: next)
            on = next
            result = game.flatMap { CheatsView.running(game: $0) ? (String(format: loc.t("cheats.running"), $0.displayName(loc.lang)), false) : nil }
        } catch { result = (String(format: loc.t("cheats.writeFailed"), error.localizedDescription), false) }
    }

    private func setMaster(_ value: Bool) {
        guard let cheatFiles else { return }
        do {
            try cheatFiles.setMaster(value)
            master = value
        } catch {
            result = (String(format: loc.t("cheats.writeFailed"), error.localizedDescription), false)
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.message = loc.t("cheats.pickMessage")
        if panel.runModal() == .OK { importPaths(panel.urls.map(\.path)) }
    }

    private func importPaths(_ paths: [String]) {
        guard !busy, !fetchingOnline, let cheatFiles, let game else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        let targetID = game.id
        let urls = paths.map { URL(fileURLWithPath: $0) }
        busy = true
        result = nil
        Task.detached(priority: .userInitiated) {
            let outcomeResult: Result<CheatFiles.ImportResult, Error>
            do {
                outcomeResult = .success(try cheatFiles.importFiles(from: urls))
            } catch {
                outcomeResult = .failure(error)
            }
            await MainActor.run {
                guard actionGeneration == gen, self.game?.id == targetID else { return }
                busy = false
                switch outcomeResult {
                case .success(let outcome):
                    cachedOnlineCandidate = nil
                    onlineLookupOverride = nil
                    refresh()
                    result = Self.importMessage(outcome, loc: loc)
                case .failure(let error):
                    result = (String(format: loc.t("cheats.writeFailed"), error.localizedDescription), false)
                }
            }
        }
    }

    /// What an import says: how many files came in, and the ones without a build ID or exceeding 4 MB.
    static func importMessage(_ r: CheatFiles.ImportResult, loc: Localizer) -> (String, Bool) {
        var parts: [String] = []
        if !r.imported.isEmpty { parts.append(String(format: loc.t("cheats.imported"), r.imported.count)) }
        if !r.skipped.isEmpty { parts.append(String(format: loc.t("cheats.notNamed"), r.skipped.prefix(3).joined(separator: ", "))) }
        if !r.tooLarge.isEmpty { parts.append(String(format: loc.t("cheats.tooLarge"), r.tooLarge.prefix(3).joined(separator: ", "))) }
        if parts.isEmpty { return (loc.t("cheats.nothingFound"), false) }
        return (parts.joined(separator: " "), !r.imported.isEmpty)
    }

    private func showFolder() {
        guard let cheatFiles else { return }
        try? FileManager.default.createDirectory(at: cheatFiles.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(cheatFiles.folder)
    }

    private func copyToDevice() {
        guard let cheatFiles, let game else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        let targetID = game.id
        let targetDeviceName = deviceName
        let transfer = CheatTransfer(files: cheatFiles, device: game.installedDevice, bundle: bundle, devicectl: devicectl ?? .xcrun(m.devices.xcrun))
        busy = true
        result = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: (String, Bool)
            do {
                try transfer.toDevice()
                outcome = (String(format: loc.t("cheats.copied"), targetDeviceName), true)
            }
            catch CheatTransfer.Failure.noFiles { outcome = (loc.t("cheats.empty"), false) }
            catch CheatTransfer.Failure.device(let line) { outcome = (String(format: loc.t("cheats.copyFailed"), line), false) }
            catch { outcome = (String(format: loc.t("cheats.copyFailed"), error.localizedDescription), false) }
            DispatchQueue.main.async {
                guard actionGeneration == gen, self.game?.id == targetID else { return }
                busy = false
                result = outcome
                focus.focused = "cheats.done"
            }
        }
    }

    static func running(game: LibraryGame) -> Bool { SaveTransfer.runningOnMac(titleID: game.titleID) }
}

extension View {
    /// The Cheats sheet of the game `id` names, with the controller's scope following it (the launcher's other sheets do the same inline).
    func cheatsSheet(
        for id: Binding<UUID?>,
        m: BuildStore,
        library: GameLibrary,
        pad: PadFocus,
        restoreScope: @escaping () -> String,
        onStartedFastBake: (() -> Void)? = nil
    ) -> some View {
        sheet(isPresented: Binding(get: { id.wrappedValue != nil }, set: { if !$0 { id.wrappedValue = nil } })) {
            if let game = id.wrappedValue {
                CheatsView(m: m, library: library, gameID: game, onStartedFastBake: onStartedFastBake)
                    .environmentObject(pad)
            }
        }
        .onChange(of: id.wrappedValue) { open in pad.scope = open != nil ? "cheats" : restoreScope() }
    }
}

/// An on / off switch that reads the same in a window that is not key (the system's drops its colour there): cream when on, a dim track when off.
struct CheatSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule().fill(configuration.isOn ? LauncherPalette.switchOnTrack : LauncherPalette.ink(0.16))
                .frame(width: 40, height: 23)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(configuration.isOn ? Color.black.opacity(0.85) : LauncherPalette.switchOffKnob).frame(width: 17, height: 17).padding(3)
                }
                .animation(.easeOut(duration: 0.12), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? "1" : "0")
    }
}
