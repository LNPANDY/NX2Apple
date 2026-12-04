import AppKit
import SwiftUI
import UniformTypeIdentifiers
import NXCore
import NXModel
import NXLauncher

/// Filter tab inside `AmiiboView`.
enum AmiiboFilter: String, CaseIterable, Identifiable {
    case compatible
    case all
    case local

    var id: String { rawValue }
}

/// The Amiibo Library sheet: browses compatible and all Amiibo from AmiiboAPI, deterministically
/// generates 540-byte virtual NTAG215 `.bin` files, imports external `.bin` dumps, and pushes local
/// `.bin` files to paired iOS standalone or shared-shell containers via `devicectl`.
struct AmiiboView: View {
    @ObservedObject var m: BuildStore
    @EnvironmentObject var loc: Localizer
    @ObservedObject var library: GameLibrary
    let gameID: UUID
    var devicectl: DeviceControl? = nil
    var support: URL? = nil
    var catalogCacheDirectory: URL? = nil
    var catalogTransport: AmiiboCatalogTransport = URLSessionAmiiboCatalogTransport()
    var listDevices: (() -> [AppleDevice])? = nil
    var previewCatalog: AmiiboCatalogData? = nil
    var previewLocal: [AmiiboFiles.LocalAmiibo]? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var focus: PadFocus

    @State private var catalog: AmiiboCatalogData?
    @State private var localFiles: [AmiiboFiles.LocalAmiibo] = []
    @State private var filter: AmiiboFilter = .compatible
    @State private var searchText = ""
    @State private var selectedIDs: Set<String> = []
    @State private var loadingCatalog = false
    @State private var catalogError: String?
    @State private var busy = false
    @State private var pushing = false
    @State private var pushProgress: (done: Int, total: Int)?
    @State private var statusMessage: (text: String, ok: Bool)?
    @State private var loadGeneration: UInt64 = 0
    @State private var actionGeneration: UInt64 = 0

    private var game: LibraryGame? { library.games.first { $0.id == gameID } }
    private var titleID: String { game?.titleID.uppercased() ?? "" }

    private var amiiboFiles: AmiiboFiles? {
        guard let game, !game.titleID.isEmpty else { return nil }
        return support.map { AmiiboFiles(titleID: game.titleID, support: $0) } ?? AmiiboFiles(titleID: game.titleID)
    }

    private var compatibleEntries: [AmiiboEntry] {
        guard let catalog, !titleID.isEmpty else { return [] }
        return AmiiboCatalog.compatibleEntries(in: catalog, forTitleID: titleID)
    }

    private var localIDSet: Set<String> {
        Set(localFiles.compactMap(\.idHex))
    }

    private var localNameSet: Set<String> {
        Set(localFiles.map(\.fileName))
    }

    private var entriesByID: [String: AmiiboEntry] {
        guard let catalog else { return [:] }
        var map: [String: AmiiboEntry] = [:]
        map.reserveCapacity(catalog.entries.count)
        for entry in catalog.entries { map[entry.id] = entry }
        return map
    }

    private var filteredCatalogEntries: [AmiiboEntry] {
        let base = filter == .compatible ? compatibleEntries : (catalog?.entries ?? [])
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return base }
        return base.filter { entry in
            entry.name.lowercased().contains(query)
                || entry.amiiboSeries.lowercased().contains(query)
                || entry.gameSeries.lowercased().contains(query)
                || entry.type.lowercased().contains(query)
                || entry.id.contains(query)
                || entry.usageSummary(forTitleID: titleID).lowercased().contains(query)
        }
    }

    private var filteredLocalFiles: [AmiiboFiles.LocalAmiibo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return localFiles }
        let lookup = entriesByID
        return localFiles.filter { item in
            if item.fileName.lowercased().contains(query) { return true }
            if let idHex = item.idHex {
                if idHex.contains(query) { return true }
                if let entry = lookup[idHex],
                   entry.name.lowercased().contains(query) || entry.amiiboSeries.lowercased().contains(query) {
                    return true
                }
            }
            return false
        }
    }

    private var selectedEntries: [AmiiboEntry] {
        guard let catalog else { return [] }
        return catalog.entries.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, DSSheetInsets.horizontal)
                .padding(.top, DSSheetInsets.vertical)
                .padding(.bottom, DS.Space.s)

            controlsBar
                .padding(.horizontal, DSSheetInsets.horizontal)
                .padding(.bottom, DS.Space.s)

            listContainer
                .padding(.horizontal, DSSheetInsets.horizontal)

            footerSection
                .padding(.horizontal, DSSheetInsets.horizontal)
                .padding(.top, DS.Space.s)
                .padding(.bottom, DSSheetInsets.vertical)
        }
        .padScope("amiibo", focus)
        .frame(width: 660, height: 760)
        .dsSheetSurface()
        .onAppear {
            if let previewCatalog {
                catalog = previewCatalog
                localFiles = previewLocal ?? []
                return
            }
            refreshLocalFiles()
            loadCatalog(forceRefresh: false)
        }
        .onDisappear {
            loadGeneration &+= 1
            actionGeneration &+= 1
        }
    }

    // MARK: - Header & Filter Controls

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            DSSheetHeader(
                title: loc.t("amiibo.title"),
                message: game.map { "\($0.displayName(loc.lang)) · \(loc.t("amiibo.subtitle"))" } ?? loc.t("amiibo.subtitle")
            )
            HStack(spacing: DS.Space.xs) {
                DSTag(String(format: loc.t("amiibo.compatibleCount"), compatibleEntries.count), emphasized: true)
                DSTag(String(format: loc.t("amiibo.localCount"), localFiles.count))
                Spacer(minLength: DS.Space.xs)
                Button(loc.t("amiibo.refresh")) { loadCatalog(forceRefresh: true) }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .disabled(loadingCatalog || busy || pushing)
                    .fixedSize(horizontal: true, vertical: false)
                    .padTarget("amiibo.refresh", scope: "amiibo", enabled: !loadingCatalog && !busy && !pushing) {
                        if !loadingCatalog && !busy && !pushing { loadCatalog(forceRefresh: true) }
                    }
            }
        }
    }

    private var controlsBar: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            LauncherSegmented(
                options: [
                    (value: AmiiboFilter.compatible.rawValue, label: loc.t("amiibo.filterCompatible")),
                    (value: AmiiboFilter.all.rawValue, label: loc.t("amiibo.filterAll")),
                    (value: AmiiboFilter.local.rawValue, label: loc.t("amiibo.filterLocal")),
                ],
                selection: filter.rawValue,
                size: 13,
                semibold: true
            ) { chosen in
                if let next = AmiiboFilter(rawValue: chosen) { filter = next }
            }

            HStack(spacing: DS.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.symbolDefault)
                    .accessibilityHidden(true)
                TextField(loc.t("amiibo.searchPlaceholder"), text: $searchText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.textPrimary)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Color.symbolDefault)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, DS.Space.s)
            .padding(.vertical, DS.Space.xs)
            .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.card).strokeBorder(DS.Color.separator))
        }
    }

    // MARK: - Main Content List

    private var listContainer: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            if let catalogError {
                DSInlineWarning(String(format: loc.t("amiibo.loadFailed"), catalogError))
            }
            Group {
                if loadingCatalog && catalog == nil && filter != .local {
                    loadingPlaceholder
                } else if filter == .local {
                    localListView
                } else {
                    catalogListView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Color.surfaceRaised, in: RoundedRectangle(cornerRadius: DS.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.card).strokeBorder(DS.Color.separator))
        }
    }

    private var loadingPlaceholder: some View {
        VStack(spacing: DS.Space.xs) {
            ProgressView().controlSize(.small)
            Text(loc.t("amiibo.loading"))
                .font(DS.Font.body)
                .foregroundStyle(DS.Color.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var catalogListView: some View {
        let rows = filteredCatalogEntries
        if rows.isEmpty {
            VStack(spacing: DS.Space.xs) {
                Text(loc.t("amiibo.emptyCompatible"))
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DS.Space.l)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Rectangle().fill(DS.Color.separator).frame(height: 1)
                                .padding(.horizontal, DS.Space.m)
                        }
                        catalogRow(entry)
                    }
                }
            }
        }
    }

    private func catalogRow(_ entry: AmiiboEntry) -> some View {
        let isSelected = selectedIDs.contains(entry.id)
        let isReady = localIDSet.contains(entry.id) || localNameSet.contains(entry.suggestedFileName)
        let usage = entry.usageSummary(forTitleID: titleID)
        let meta = [entry.amiiboSeries, entry.gameSeries, entry.type].filter { !$0.isEmpty }.joined(separator: " · ")

        return Button {
            toggleSelection(entry.id)
        } label: {
            HStack(alignment: .top, spacing: DS.Space.s) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(DS.Font.headline)
                    .foregroundStyle(isSelected ? DS.Color.accent : DS.Color.symbolDefault)
                    .frame(width: DS.Control.leadingSlot, alignment: .center)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    HStack(spacing: DS.Space.xs) {
                        Text(entry.name)
                            .font(DS.Font.bodyStrong)
                            .foregroundStyle(DS.Color.textPrimary)
                            .lineLimit(1)
                        if isReady {
                            DSTag(loc.t("amiibo.readyBadge"), emphasized: true)
                        }
                        Spacer(minLength: 0)
                        Text(entry.id)
                            .font(DS.Font.mono)
                            .foregroundStyle(DS.Color.textTertiary)
                    }
                    if !meta.isEmpty {
                        Text(meta)
                            .font(DS.Font.footnote)
                            .foregroundStyle(DS.Color.textSecondary)
                            .lineLimit(1)
                    }
                    if !usage.isEmpty {
                        Text("\(loc.t("amiibo.usage")): \(usage)")
                            .font(DS.Font.callout)
                            .foregroundStyle(DS.Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, DS.Space.m)
            .padding(.vertical, DS.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var localListView: some View {
        let rows = filteredLocalFiles
        if rows.isEmpty {
            VStack(spacing: DS.Space.xs) {
                Text(loc.t("amiibo.emptyLocal"))
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DS.Space.l)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let lookup = entriesByID
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Rectangle().fill(DS.Color.separator).frame(height: 1)
                                .padding(.horizontal, DS.Space.m)
                        }
                        localRow(item, entry: item.idHex.flatMap { lookup[$0] })
                    }
                }
            }
        }
    }

    private func localRow(_ item: AmiiboFiles.LocalAmiibo, entry: AmiiboEntry?) -> some View {
        HStack(spacing: DS.Space.s) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                HStack(spacing: DS.Space.xs) {
                    Text(entry?.name ?? item.fileName)
                        .font(DS.Font.bodyStrong)
                        .foregroundStyle(DS.Color.textPrimary)
                        .lineLimit(1)
                    DSTag(loc.t("amiibo.readyBadge"), emphasized: true)
                }
                Text(item.fileName)
                    .font(DS.Font.mono)
                    .foregroundStyle(DS.Color.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: DS.Space.xs)
            Button(loc.t("amiibo.remove")) { removeLocal(item) }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .disabled(busy || pushing)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, DS.Space.m)
        .padding(.vertical, DS.Space.s)
    }

    // MARK: - Footer Actions & Status

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            if pushing {
                HStack(spacing: DS.Space.xs) {
                    ProgressView().controlSize(.small)
                    Text(pushProgress.map { "\(loc.t("amiibo.pushing")) (\($0.done)/\($0.total))" } ?? loc.t("amiibo.pushing"))
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.textSecondary)
                }
            } else if let statusMessage {
                HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                    Image(systemName: statusMessage.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(statusMessage.ok ? DS.Color.statusSuccess : DS.Color.statusWarning)
                        .accessibilityHidden(true)
                    Text(statusMessage.text)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Color.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            DSFlowRow(spacing: DS.Space.xs) {
                Button(loc.t("amiibo.selectAllCompatible")) { generateAllCompatible() }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .disabled(busy || pushing || compatibleEntries.isEmpty)
                    .fixedSize(horizontal: true, vertical: false)
                    .padTarget("amiibo.selectAll", scope: "amiibo", enabled: !busy && !pushing && !compatibleEntries.isEmpty) {
                        if !busy && !pushing && !compatibleEntries.isEmpty { generateAllCompatible() }
                    }

                Button(selectedIDs.isEmpty ? loc.t("amiibo.generateSelected") : "\(loc.t("amiibo.generateSelected")) (\(selectedIDs.count))") {
                    generateSelected()
                }
                .buttonStyle(LauncherSecondaryButtonStyle())
                .disabled(busy || pushing || selectedEntries.isEmpty)
                .fixedSize(horizontal: true, vertical: false)
                .padTarget("amiibo.generate", scope: "amiibo", enabled: !busy && !pushing && !selectedEntries.isEmpty) {
                    if !busy && !pushing && !selectedEntries.isEmpty { generateSelected() }
                }

                Button(loc.t("amiibo.importBin")) { pickAndImportBins() }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .disabled(busy || pushing || amiiboFiles == nil)
                    .fixedSize(horizontal: true, vertical: false)
                    .padTarget("amiibo.import", scope: "amiibo", enabled: !busy && !pushing && amiiboFiles != nil) {
                        if !busy && !pushing && amiiboFiles != nil { pickAndImportBins() }
                    }

                Button(loc.t("amiibo.openFolder")) { openLocalFolder() }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .disabled(amiiboFiles == nil)
                    .fixedSize(horizontal: true, vertical: false)
                    .padTarget("amiibo.folder", scope: "amiibo", enabled: amiiboFiles != nil) {
                        if amiiboFiles != nil { openLocalFolder() }
                    }

                Button(loc.t("amiibo.pushToPhone")) { pushToPhone() }
                    .buttonStyle(LauncherSecondaryButtonStyle())
                    .disabled(busy || pushing || localFiles.isEmpty)
                    .fixedSize(horizontal: true, vertical: false)
                    .padTarget("amiibo.push", scope: "amiibo", enabled: !busy && !pushing && !localFiles.isEmpty) {
                        if !busy && !pushing && !localFiles.isEmpty { pushToPhone() }
                    }
            }

            DSSheetButtonRow {
                DSSheetPrimaryButton(loc.t("amiibo.done")) { dismiss() }
                    .disabled(pushing)
                    .padTarget("amiibo.done", scope: "amiibo", focusColor: DS.Color.accentOn, enabled: !pushing) {
                        if !pushing { dismiss() }
                    }
            }
        }
    }

    // MARK: - Actions (Off-Main-Thread I/O with Generation Revalidation)

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func refreshLocalFiles() {
        guard let files = amiiboFiles, let targetGameID = game?.id else { return }
        let gen = loadGeneration
        Task.detached(priority: .userInitiated) {
            let found = files.listLocal()
            await MainActor.run {
                guard self.loadGeneration == gen, self.game?.id == targetGameID else { return }
                self.localFiles = found
            }
        }
    }

    private func loadCatalog(forceRefresh: Bool) {
        guard let targetGameID = game?.id else { return }
        loadGeneration &+= 1
        let gen = loadGeneration
        let cacheDir = catalogCacheDirectory ?? AmiiboCatalog.defaultCacheDirectory()
        let transport = catalogTransport
        let files = amiiboFiles
        loadingCatalog = true
        if forceRefresh { catalogError = nil }

        Task.detached(priority: .userInitiated) {
            let local = files?.listLocal() ?? []
            do {
                let loaded = try await AmiiboCatalog.load(
                    cacheDirectory: cacheDir,
                    forceRefresh: forceRefresh,
                    transport: transport
                )
                await MainActor.run {
                    guard self.loadGeneration == gen, self.game?.id == targetGameID else { return }
                    self.loadingCatalog = false
                    self.catalog = loaded.catalog
                    self.localFiles = local
                    self.catalogError = loaded.refreshError
                }
            } catch {
                await MainActor.run {
                    guard self.loadGeneration == gen, self.game?.id == targetGameID else { return }
                    self.loadingCatalog = false
                    self.localFiles = local
                    self.catalogError = error.localizedDescription
                }
            }
        }
    }

    private func generateAllCompatible() {
        let targets = compatibleEntries
        guard !targets.isEmpty else { return }
        selectedIDs.formUnion(targets.map(\.id))
        generate(entries: targets)
    }

    private func generateSelected() {
        let targets = selectedEntries
        guard !targets.isEmpty else { return }
        generate(entries: targets)
    }

    private func generate(entries: [AmiiboEntry]) {
        guard !busy, !pushing, let files = amiiboFiles, let targetGameID = game?.id else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        busy = true
        statusMessage = nil

        Task.detached(priority: .userInitiated) {
            do {
                let written = try files.writeGenerated(entries: entries)
                let latest = files.listLocal()
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.busy = false
                    self.localFiles = latest
                    self.statusMessage = (String(format: self.loc.t("amiibo.generatedDone"), written.count), true)
                }
            } catch {
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.busy = false
                    self.statusMessage = (error.localizedDescription, false)
                }
            }
        }
    }

    private func pickAndImportBins() {
        guard !busy, !pushing, let files = amiiboFiles, let targetGameID = game?.id else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "bin") ?? .data]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let urls = panel.urls
        actionGeneration &+= 1
        let gen = actionGeneration
        busy = true
        statusMessage = nil

        Task.detached(priority: .userInitiated) {
            do {
                let outcome = try files.importBinFiles(from: urls)
                let latest = files.listLocal()
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.busy = false
                    self.localFiles = latest
                    self.statusMessage = (String(format: self.loc.t("amiibo.importedDone"), outcome.imported.count), true)
                }
            } catch {
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.busy = false
                    self.statusMessage = (error.localizedDescription, false)
                }
            }
        }
    }

    private func removeLocal(_ item: AmiiboFiles.LocalAmiibo) {
        guard !busy, !pushing, let files = amiiboFiles, let targetGameID = game?.id else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        busy = true

        Task.detached(priority: .userInitiated) {
            do {
                try files.removeLocal(fileName: item.fileName)
                let latest = files.listLocal()
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.busy = false
                    self.localFiles = latest
                }
            } catch {
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.busy = false
                    self.statusMessage = (error.localizedDescription, false)
                }
            }
        }
    }

    private func openLocalFolder() {
        guard let files = amiiboFiles else { return }
        try? FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(files.folder)
    }

    private func pushToPhone() {
        guard !busy, !pushing, let files = amiiboFiles, let game else { return }
        actionGeneration &+= 1
        let gen = actionGeneration
        let targetGameID = game.id
        let recordedDevice = game.installedDevice
        let preferredDevice = m.devices.installDevice
        let customExportBundleID = m.devices.exportBundleID
        let shellRoot = m.shellRoot
        let xcrun = m.devices.xcrun
        let control = devicectl ?? DeviceControl.xcrun(xcrun)
        let fetchDevices: @Sendable () -> [AppleDevice] = { [listDevices] in
            if let listDevices { return listDevices() }
            return DeviceTools.devices(xcrun: xcrun, timeout: 15)
        }

        pushing = true
        pushProgress = nil
        statusMessage = nil

        Task.detached(priority: .userInitiated) {
            let discovered = fetchDevices()
            let chosenDevice: String? = {
                let preferred = [recordedDevice, preferredDevice].filter { !$0.isEmpty }
                if let match = preferred.first(where: { id in discovered.contains { $0.id == id && $0.reachable } }) {
                    return match
                }
                return discovered.first(where: \.reachable)?.id
            }()

            guard let deviceID = chosenDevice else {
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.pushing = false
                    self.pushProgress = nil
                    self.statusMessage = (self.loc.t("amiibo.pushNoDevice"), false)
                }
                return
            }

            do {
                let shellLib = ShellLibrary.load(root: shellRoot)
                let extraShellBundleIDs = [customExportBundleID, shellLib.exportBundleID ?? "", shellLib.bundleID]
                let outcome = try AmiiboDeviceSync.pushToDevice(
                    files: files,
                    device: deviceID,
                    devicectl: control,
                    extraShellBundleIDs: extraShellBundleIDs
                ) { done, total in
                    DispatchQueue.main.async {
                        guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                        self.pushProgress = (done, total)
                    }
                }
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.pushing = false
                    self.pushProgress = nil
                    self.statusMessage = (String(format: self.loc.t("amiibo.pushedDone"), outcome.pushedFiles), true)
                    self.focus.focused = "amiibo.done"
                }
            } catch {
                await MainActor.run {
                    guard self.actionGeneration == gen, self.game?.id == targetGameID else { return }
                    self.pushing = false
                    self.pushProgress = nil
                    self.statusMessage = (String(format: self.loc.t("amiibo.pushFailed"), error.localizedDescription), false)
                }
            }
        }
    }
}

extension View {
    /// Presents the Amiibo sheet for `id` and syncs the gamepad focus scope.
    func amiiboSheet(
        for id: Binding<UUID?>,
        m: BuildStore,
        library: GameLibrary,
        pad: PadFocus,
        restoreScope: @escaping () -> String
    ) -> some View {
        sheet(isPresented: Binding(get: { id.wrappedValue != nil }, set: { if !$0 { id.wrappedValue = nil } })) {
            if let game = id.wrappedValue {
                AmiiboView(m: m, library: library, gameID: game)
                    .environmentObject(pad)
            }
        }
        .onChange(of: id.wrappedValue) { open in pad.scope = open != nil ? "amiibo" : restoreScope() }
    }
}
