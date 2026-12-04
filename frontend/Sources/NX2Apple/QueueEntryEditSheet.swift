import SwiftUI
import AppKit
import NXCore
import NXLauncher
import NXModel

/// Edit a waiting or retryable game's snapshotted build files, destination, target platform, engine, and options
/// without touching a currently running build.
struct QueueEntryEditSheet: View {
    let gameID: UUID
    let titleID: String
    let gameName: String
    @ObservedObject var queue: BuildQueueStore
    @ObservedObject var build: BuildStore
    let close: () -> Void

    @EnvironmentObject var loc: Localizer
    @EnvironmentObject private var focus: PadFocus

    @State private var inputs: [String: [String]]
    @State private var gameFolder: String?
    @State private var outputDirectory: String
    @State private var selectedTarget: String
    @State private var selectedUpstream: EngineUpstreamKind
    @State private var autoFetchCheats: Bool
    @State private var fastRefresh: Bool
    @State private var rebuildsShaders: Bool
    @State private var rowProblems: [String: String] = [:]
    @State private var updateNote: String = ""

    private let iosSeenShaders: Bool
    private let separateRomfs: Bool
    private let lockedTargets: Set<String>

    init(game: QueueGame, queue: BuildQueueStore, build: BuildStore, close: @escaping () -> Void) {
        self.gameID = game.id
        self.titleID = game.titleID
        self.gameName = game.name
        self.queue = queue
        self.build = build
        self.close = close

        let editable = game.entries.filter {
            $0.packagePending == nil && ($0.status == .queued || $0.status == .failed || $0.status == .skipped || $0.status == .stopped)
        }
        let primary = editable.first ?? game.entries[0]
        self.lockedTargets = Set(game.entries.filter { e in !editable.contains(where: { $0.id == e.id }) }.map { BuildTarget.normalized($0.target) })
        self.iosSeenShaders = primary.iosSeenShaders ?? build.iosSeenShadersOnly
        self.separateRomfs = primary.separateRomfs ?? build.kwsSeparateRomfs
        _inputs = State(initialValue: primary.inputs)
        _gameFolder = State(initialValue: primary.gameFolder)
        _outputDirectory = State(initialValue: primary.outputDirectory)

        let editableTargets = Set(editable.map { BuildTarget.normalized($0.target) })
        let initialTarget = editableTargets.count > 1 ? "both" : (editableTargets.first ?? BuildTarget.mac)
        _selectedTarget = State(initialValue: initialTarget)
        _selectedUpstream = State(initialValue: primary.upstream ?? build.buildUpstream)
        _autoFetchCheats = State(initialValue: primary.autoFetchCheats ?? build.autoFetchCheats)
        _fastRefresh = State(initialValue: primary.fastRefresh)
        _rebuildsShaders = State(initialValue: primary.rebuildsShaders)
    }

    private var liveGame: QueueGame? {
        queue.games.first { $0.entries.contains { $0.id == gameID } }
    }

    private var alreadyStarted: Bool {
        guard let live = liveGame else { return true }
        return live.running || (!live.waiting && !live.retryable)
    }

    private var basePath: String { inputs["base"]?.first ?? "" }
    private var updatePath: String { inputs["update"]?.first ?? "" }
    private var dlcPaths: [String] { inputs["dlc"] ?? [] }
    private var keysPath: String { inputs["keys"]?.first ?? "" }
    private var effectiveKeysPath: String { keysPath.isEmpty ? build.keysPath : keysPath }

    private var resolvedTargets: [String] {
        if selectedUpstream.buildsMacOnly && !fastRefresh {
            return [BuildTarget.mac]
        }
        let raw: [String] = selectedTarget == "both" ? [BuildTarget.mac, BuildTarget.ios] : [selectedTarget]
        let filtered = raw.filter { !lockedTargets.contains($0) }
        return filtered.isEmpty ? [BuildTarget.mac] : filtered
    }

    private var includesMac: Bool { resolvedTargets.contains(BuildTarget.mac) }
    private var includesIOS: Bool { resolvedTargets.contains(BuildTarget.ios) }

    private var availableUpstreams: [EngineUpstreamKind] {
        if fastRefresh { return [.nxnative] }
        var list: [EngineUpstreamKind] = [.nxnative]
        if build.noLagKartInstalled && includesMac && !includesIOS && EngineUpstreamKind.noLagKart.supportsTitleID(titleID) {
            list.append(.noLagKart)
        }
        if build.kidWithSwordInstalled && EngineUpstreamKind.kidWithSword.supportsTitleID(titleID) {
            list.append(.kidWithSword)
        }
        if MacNativeGamesBuilder.featureEnabled && build.macNativeGamesInstalled && includesMac && !includesIOS
            && MacNativeGamesBuilder.supportsInput(titleID: titleID, gameFolder: gameFolder, basePath: basePath.isEmpty ? nil : basePath, tree: build.macNativeGamesPath) {
            list.append(.macNativeGames)
        }
        if build.nxkitSelectable && includesMac && !includesIOS {
            list.append(.nxkit)
        }
        if build.s2armInstalled {
            list.append(.s2arm)
        }
        if !list.contains(selectedUpstream) {
            list.append(selectedUpstream)
        }
        return list
    }

    private var canPickBothTargets: Bool {
        !selectedUpstream.buildsMacOnly && !queue.macOnly() && lockedTargets.isEmpty
    }

    private var canSave: Bool {
        guard !alreadyStarted else { return false }
        if fastRefresh { return true }
        return gameFolder != nil || !basePath.isEmpty
    }

    private var destinationURL: URL {
        let dir = outputDirectory.isEmpty
            ? (gameFolder.map { ($0 as NSString).deletingLastPathComponent } ?? (basePath.isEmpty ? NSHomeDirectory() : (basePath as NSString).deletingLastPathComponent))
            : outputDirectory
        return URL(fileURLWithPath: dir, isDirectory: true)
    }

    var body: some View {
        DSScrollingSheet(
            width: 660,
            height: min(680, (NSScreen.main?.visibleFrame.height ?? 800) - 80),
            title: loc.t("queue.editTitle"),
            message: gameName,
            scrollTarget: focus.focused
        ) {
            VStack(alignment: .leading, spacing: DS.Space.l) {
                if alreadyStarted {
                    HStack(spacing: DS.Space.s) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(LauncherPalette.building)
                        Text(loc.t("queue.editStartedNote"))
                            .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 4)
                }

                filesSection
                destinationSection
                targetAndEngineSection
            }
            .buttonStyle(DSRowButtonStyle())
            .disabled(alreadyStarted)
        } leading: {
            EmptyView()
        } buttons: {
            Button(loc.t("saves.cancel"), action: close)
                .buttonStyle(DSSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
                .padTarget("queueedit.cancel", scope: "queueedit", activate: close)
            DSSheetPrimaryButton(loc.t("controls.save"), takesReturn: false, action: save)
                .disabled(!canSave)
                .padTarget("queueedit.save", scope: "queueedit", focusColor: LauncherPalette.onCream, enabled: canSave, activate: save)
        }
        .onAppear {
            focus.scope = "queueedit"
            if focus.visible { focus.focused = "queueedit.save" }
        }
        .onDisappear {
            if focus.scope == "queueedit" { focus.scope = "main" }
        }
    }

    @ViewBuilder private var filesSection: some View {
        CardGroup(loc.t("files.title")) {
            if fastRefresh {
                fileRow(
                    loc.t(rebuildsShaders ? "queue.seedRebuildSummary" : "queue.fastRefreshSummary"),
                    subtitle: gameFolder ?? (basePath.isEmpty ? loc.t("files.folderNote") : URL(fileURLWithPath: basePath).lastPathComponent),
                    help: gameFolder ?? basePath,
                    chosen: true
                ) {
                    padButton(loc.t("queue.editChooseFiles"), id: "queueedit.chooseFiles") {
                        fastRefresh = false
                        rebuildsShaders = false
                    }
                }
            } else {
                VStack(spacing: 0) {
                    fileRow(
                        loc.t("files.folder"),
                        subtitle: gameFolder.map { URL(fileURLWithPath: $0).lastPathComponent }
                            ?? (basePath.isEmpty ? loc.t("files.folderNote") : URL(fileURLWithPath: (basePath as NSString).deletingLastPathComponent).lastPathComponent),
                        help: gameFolder ?? (basePath.isEmpty ? "" : (basePath as NSString).deletingLastPathComponent),
                        chosen: gameFolder != nil || !basePath.isEmpty
                    ) {
                        HStack(spacing: DS.Space.xs) {
                            if gameFolder != nil {
                                clearButton("queueedit.clear.folder") { gameFolder = nil; rowProblems.removeAll() }
                            }
                            padButton(loc.t(gameFolder == nil && basePath.isEmpty ? "data.choose" : "data.change"), id: "queueedit.folder", action: pickFolder)
                        }
                    }

                    FileRowDivider()

                    fileRow(
                        loc.t("data.base"),
                        subtitle: gameFolder != nil
                            ? loc.t("queue.inputFolder")
                            : (basePath.isEmpty ? loc.t("data.notSelected") : URL(fileURLWithPath: basePath).lastPathComponent),
                        help: gameFolder ?? basePath,
                        chosen: gameFolder != nil || !basePath.isEmpty,
                        problem: rowProblems["base"] != nil,
                        message: rowProblems["base"].map { DSRowMessage.error($0) }
                    ) {
                        padButton(loc.t(basePath.isEmpty && gameFolder == nil ? "data.choose" : "data.change"), id: "queueedit.file.base") { pickFiles(kind: .base) }
                    }

                    if gameFolder == nil {
                        FileRowDivider()
                        fileRow(
                            loc.t("data.update"),
                            subtitle: updatePath.isEmpty ? loc.t("files.optional") : URL(fileURLWithPath: updatePath).lastPathComponent,
                            help: updatePath,
                            chosen: !updatePath.isEmpty,
                            problem: rowProblems["update"] != nil,
                            message: rowProblems["update"].map { DSRowMessage.error($0) }
                                ?? (updateNote.isEmpty ? nil : DSRowMessage.info(updateNote))
                        ) {
                            HStack(spacing: DS.Space.xs) {
                                if !updatePath.isEmpty { clearButton("queueedit.clear.update") { clearSlot("update") } }
                                padButton(loc.t(updatePath.isEmpty ? "data.choose" : "data.change"), id: "queueedit.file.update") { pickFiles(kind: .update) }
                            }
                        }

                        FileRowDivider()
                        fileRow(
                            loc.t("data.dlc"),
                            subtitle: dlcPaths.isEmpty
                                ? loc.t("files.optional")
                                : (dlcPaths.count == 1
                                    ? URL(fileURLWithPath: dlcPaths[0]).lastPathComponent
                                    : "\(dlcPaths.count) × \(loc.t("data.dlc"))"),
                            help: dlcPaths.joined(separator: "\n"),
                            chosen: !dlcPaths.isEmpty,
                            problem: rowProblems["dlc"] != nil,
                            message: rowProblems["dlc"].map { DSRowMessage.error($0) }
                        ) {
                            HStack(spacing: DS.Space.xs) {
                                if !dlcPaths.isEmpty { clearButton("queueedit.clear.dlc") { clearSlot("dlc") } }
                                padButton(loc.t(dlcPaths.isEmpty ? "data.choose" : "data.change"), id: "queueedit.file.dlc") { pickFiles(kind: .dlc) }
                            }
                        }
                    }

                    FileRowDivider()
                    fileRow(
                        loc.t("files.keys"),
                        subtitle: effectiveKeysPath.isEmpty
                            ? loc.t("data.notSelected")
                            : URL(fileURLWithPath: effectiveKeysPath).lastPathComponent,
                        help: effectiveKeysPath,
                        chosen: !effectiveKeysPath.isEmpty
                    ) {
                        HStack(spacing: DS.Space.xs) {
                            if !keysPath.isEmpty { clearButton("queueedit.clear.keys") { clearSlot("keys") } }
                            padButton(loc.t(effectiveKeysPath.isEmpty ? "data.choose" : "data.change"), id: "queueedit.file.keys") { pickFiles(kind: .keys) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var destinationSection: some View {
        CardGroup(loc.t("build.destination")) {
            fileRow(
                loc.t("build.saveTo"),
                subtitle: outputDirectory.isEmpty ? loc.t("build.saveDefault") : destinationURL.path,
                help: destinationURL.path,
                chosen: nil
            ) {
                HStack(spacing: DS.Space.xs) {
                    if !outputDirectory.isEmpty {
                        Button { NSWorkspace.shared.open(destinationURL) } label: { Image(systemName: "folder") }
                            .buttonStyle(DSIconButtonStyle(size: 28))
                            .accessibilityLabel(loc.t("shell.showInFinder"))
                            .padTarget("queueedit.output.reveal", scope: "queueedit") { NSWorkspace.shared.open(destinationURL) }
                    }
                    padButton(loc.t("data.change"), id: "queueedit.output") {
                        if let picked = build.chooseFolder() { outputDirectory = picked }
                    }
                }
            }
        }
    }

    @ViewBuilder private var targetAndEngineSection: some View {
        CardGroup(loc.t("section.target")) {
            VStack(spacing: 0) {
                HStack(spacing: DS.Space.s) {
                    Text(loc.t("queue.buildFor")).font(DS.Font.body)
                    Spacer(minLength: DS.Space.s)
                    if canPickBothTargets {
                        LauncherSegmented(
                            options: [
                                (BuildTarget.mac, loc.t("library.section.mac")),
                                (BuildTarget.ios, loc.t("build.ios")),
                                ("both", loc.t("onboarding.platform.both")),
                            ],
                            selection: selectedTarget,
                            choose: { selectedTarget = $0 }
                        )
                    } else {
                        Text(loc.t(includesIOS && !includesMac ? "build.ios" : "library.section.mac"))
                            .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 13)

                if availableUpstreams.count > 1 {
                    CardDivider()
                    HStack(spacing: DS.Space.s) {
                        Text(loc.t("queue.editEngine")).font(DS.Font.body)
                        Spacer(minLength: DS.Space.s)
                        Picker("", selection: $selectedUpstream) {
                            ForEach(availableUpstreams, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 220)
                    }
                    .padding(.horizontal, 18).padding(.vertical, 13)
                }

                if selectedUpstream == .nxnative || selectedUpstream.isNxnativeVariant {
                    CardDivider()
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(loc.t("opt.autoFetchCheats")).font(DS.Font.body)
                            Text(loc.t("opt.autoFetchCheats.note"))
                                .font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        Toggle(loc.t("opt.autoFetchCheats"), isOn: $autoFetchCheats)
                            .toggleStyle(LauncherSwitchStyle()).labelsHidden()
                            .padTarget("queueedit.cheats", scope: "queueedit",
                                       activate: { autoFetchCheats.toggle() },
                                       adjust: { _ in autoFetchCheats.toggle() })
                    }
                    .padding(.horizontal, 18).padding(.vertical, 13)
                }
            }
        }
    }

    private func pickFolder() {
        guard let folder = build.chooseFolder() else { return }
        rowProblems.removeAll()
        updateNote = ""
        if GameFolder.isCandidate(folder) {
            gameFolder = folder
            inputs["base"] = nil
            inputs["update"] = nil
            inputs["dlc"] = nil
            return
        }
        gameFolder = nil
        let found = GameInputs.classify(GameInputs.inputFiles(in: folder))
        inputs["base"] = found.base.map { [$0] }
        inputs["update"] = found.update.map { [$0] }
        inputs["dlc"] = found.dlc.isEmpty ? nil : found.dlc
        if let foundKeys = found.keys {
            inputs["keys"] = [foundKeys]
        }
        updateNote = build.updateNote(found)
        if !found.anyGame {
            rowProblems["base"] = loc.t("data.noNsp")
        } else if found.base == nil {
            rowProblems["base"] = loc.t("data.noBase")
        }
    }

    private func pickFiles(kind: InputKind) {
        var message: String?
        var prompt: String?
        switch kind {
        case .dlc:
            message = loc.t("data.dlcPanelMessage")
            prompt = loc.t("data.dlcPanelPrompt")
        case .update:
            message = loc.t("data.updatePanelMessage")
        default:
            break
        }
        let picked = build.choosePaths(FilePick(
            allowsMultiple: kind == .dlc,
            fileTypes: GameInputs.allowedFileTypes(for: kind),
            message: message,
            prompt: prompt
        ))
        guard !picked.isEmpty else { return }
        if kind == .base, picked.count == 1, GameFolder.isCandidate(picked[0]) {
            gameFolder = picked[0]
            inputs["base"] = nil
            inputs["update"] = nil
            inputs["dlc"] = nil
            rowProblems.removeAll()
            return
        }
        if kind != .keys {
            gameFolder = nil
        }
        let id = kind == .base ? "base" : kind == .update ? "update" : kind == .dlc ? "dlc" : "keys"
        let baseName = kind == .base ? nil : (basePath.isEmpty ? nil : (basePath as NSString).lastPathComponent)
        var fitting: [String] = []
        var problem: String?
        for path in picked {
            let name = (path as NSString).lastPathComponent
            if let why = GameInputs.rowMismatch(kind, name: name, base: baseName) {
                if problem == nil { problem = build.rowProblemText(why, name: name) }
            } else {
                fitting.append(path)
            }
        }
        if !fitting.isEmpty {
            if kind == .dlc {
                inputs[id] = Array(Set((inputs[id] ?? []) + fitting)).sorted()
            } else {
                inputs[id] = Array(fitting.prefix(1))
            }
            if kind == .update { updateNote = "" }
        }
        rowProblems[id] = problem
    }

    private func clearSlot(_ id: String) {
        inputs[id] = nil
        rowProblems[id] = nil
        if id == "update" { updateNote = "" }
    }

    private func save() {
        let edit = QueueGameEdit(
            inputs: inputs,
            gameFolder: gameFolder,
            outputDirectory: outputDirectory,
            targets: resolvedTargets,
            upstream: selectedUpstream,
            autoFetchCheats: autoFetchCheats,
            iosSeenShaders: includesIOS ? iosSeenShaders : nil,
            separateRomfs: (includesIOS && selectedUpstream == .kidWithSword) ? separateRomfs : nil,
            fastRefresh: fastRefresh
        )
        _ = queue.updateGame(gameID, with: edit)
        close()
    }

    private func padButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).padTarget(id, scope: "queueedit", activate: action)
    }

    private func clearButton(_ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "xmark") }
            .buttonStyle(DSIconButtonStyle(size: 28))
            .accessibilityLabel(loc.t("data.clear"))
            .padTarget(id, scope: "queueedit", activate: action)
    }

    private func fileRow<Trailing: View>(
        _ title: String,
        subtitle: String,
        help: String,
        chosen: Bool?,
        problem: Bool = false,
        message: DSRowMessage? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        FileRow(
            title: title,
            subtitle: subtitle,
            help: help,
            chosen: chosen,
            problem: problem,
            thumbnail: nil,
            message: message,
            info: nil,
            trailing: trailing()
        )
    }
}
