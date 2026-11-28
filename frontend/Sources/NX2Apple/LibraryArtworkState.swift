import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// Translucent-fade parameters for unbuilt or unavailable artwork:
/// 48% saturation + 50% artwork opacity blending into surface + 52% muted title at rest, restoring 100% full color when active.
enum LibraryArtworkTone {
    static let mutedSaturation: Double = 0.48
    static let mutedArtworkOpacity: Double = 0.50
    static let mutedTitleOpacity: Double = 0.52

    static func saturation(muted: Bool, active: Bool = false) -> Double {
        muted && !active ? mutedSaturation : 1.0
    }

    static func artworkOpacity(muted: Bool, active: Bool = false) -> Double {
        muted && !active ? mutedArtworkOpacity : 1.0
    }

    static func titleOpacity(muted: Bool, active: Bool = false) -> Double {
        muted && !active ? mutedTitleOpacity : 1.0
    }
}

/// Thread-safe per-game snapshot cache preventing synchronous Info.plist and stat probes on every SwiftUI body redraw.
final class LibraryArtworkStateCache {
    private struct Key: Equatable {
        let appPath: String
        let ipaPath: String
        let iosAppPath: String
        let installedDevice: String
        let hasShellFramework: Bool
        let installedViaShellReceipt: Bool
        let shellIPAExists: Bool
        let baseInputs: [String]
        let folderInputs: [String]
        let sourceFolder: String
        let titleID: String
        let building: Bool
        let queued: Bool
        let onConnectedDevice: Bool
        let macBuildUpstreams: [String]
        let preferredMacUpstream: String?
        /// nxkit's launcher.json (its date and size): a rebuild into the same app path changes the No game profile tag.
        let nxkitList: NxkitBuildProfile.Stamp?

        init(_ game: LibraryGame, building: Bool, queued: Bool, onConnectedDevice: Bool) {
            appPath = game.appPath
            ipaPath = game.ipaPath
            iosAppPath = game.iosAppPath
            installedDevice = game.installedDevice
            hasShellFramework = game.hasShellFramework
            installedViaShellReceipt = game.installedViaShellReceipt
            shellIPAExists = game.shellIPAExists
            baseInputs = game.inputs["base"] ?? []
            folderInputs = game.inputs[GameLibrary.folderInput] ?? []
            sourceFolder = game.sourceFolder
            titleID = game.titleID
            self.building = building
            self.queued = queued
            self.onConnectedDevice = onConnectedDevice
            macBuildUpstreams = game.sortedMacBuilds.map(\.upstream.rawValue)
            preferredMacUpstream = game.preferredMacUpstream
            nxkitList = NxkitBuildProfile.stamp(app: game.appPath)
        }
    }

    private let lock = NSLock()
    private var entries: [UUID: (key: Key, state: LibraryArtworkState)] = [:]

    func state(for game: LibraryGame, building: Bool = false, queued: Bool = false, onConnectedDevice: Bool = false) -> LibraryArtworkState {
        let key = Key(game, building: building, queued: queued, onConnectedDevice: onConnectedDevice)
        lock.lock()
        if let cached = entries[game.id], cached.key == key {
            lock.unlock()
            return cached.state
        }
        lock.unlock()
        let computed = LibraryArtworkState(game, building: building, queued: queued, onConnectedDevice: onConnectedDevice)
        lock.lock()
        entries[game.id] = (key, computed)
        lock.unlock()
        return computed
    }

    func states(for games: [LibraryGame], buildingID: UUID?, queuedTitleIDs: Set<String> = [], connectedTitleIDs: Set<String> = []) -> [UUID: LibraryArtworkState] {
        Dictionary(games.map {
            let normalizedID = $0.titleID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let onDevice = connectedTitleIDs.contains(normalizedID)
            let isQueued = queuedTitleIDs.contains(normalizedID)
            return ($0.id, state(for: $0, building: buildingID == $0.id, queued: isQueued, onConnectedDevice: onDevice))
        }, uniquingKeysWith: { _, new in new })
    }

    func invalidate(id: UUID? = nil) {
        lock.lock()
        if let id { entries.removeValue(forKey: id) }
        else { entries.removeAll(keepingCapacity: true) }
        lock.unlock()
    }
}

/// Only desktop-observable availability. An iOS artifact does not prove installation on a device.
struct LibraryArtworkState: Equatable {
    enum Attention: Equatable { case none, notBuilt, missingData, fixFiles, building, queued }
    let mac: Bool
    let ios: Bool
    let attention: Attention
    let macUpstream: EngineUpstreamKind?
    let tunedEngines: [EngineUpstreamKind]
    let builtMacUpstreams: [EngineUpstreamKind]
    var isMacNativeGames: Bool { mac && macUpstream == .macNativeGames }
    /// nxkit built the Mac app without a game profile (NxkitBuildProfile, v0lumehi/nxkit#54): the card says so in a quiet tag.
    var isNxkitGeneric = false
    /// Non-nil when the built Mac app itself was built with a game-tuned engine.
    var builtTunedEngine: EngineUpstreamKind? {
        guard mac, let macUpstream, macUpstream.group == .gameTuned else { return nil }
        return macUpstream
    }
    /// Active engine badge shown when multiple builds exist or the default build is not `nxnative`.
    var activeBuiltEngine: EngineUpstreamKind? {
        guard mac, let macUpstream, (builtMacUpstreams.count > 1 || macUpstream != .nxnative) else { return nil }
        return macUpstream
    }
    /// True when this game has at least one dedicated game-tuned engine available.
    var hasTunedEngine: Bool { !tunedEngines.isEmpty }
    /// The art is dimmed a little, never grey (#1458): the chip says why.
    var monochrome: Bool { attention != .none }
    var chipKey: String? {
        switch attention {
        case .notBuilt: return "library.chip.notBuilt"
        case .missingData: return "ios.ui.missingDataChip"
        case .fixFiles: return "ios.ui.fixGameFilesChip"
        case .building: return "library.building"
        case .queued: return "library.queued"
        case .none: return mac && ios ? "library.chip.both" : (ios ? "library.chip.iosOnly" : nil)
        }
    }
    var symbol: String? {
        guard attention == .none else { return nil }
        return mac && ios ? "laptopcomputer.and.iphone" : "iphone"
    }
    var color: Color {
        if attention == .none || attention == .building || attention == .queued { return DS.Color.textPrimary }   // a property, running, or queued build: neutral
        return DS.Color.statusWarning   // needs attention
    }
    init(mac: Bool, ios: Bool, attention: Attention, macUpstream: EngineUpstreamKind? = nil, tunedEngines: [EngineUpstreamKind] = [], builtMacUpstreams: [EngineUpstreamKind] = []) {
        self.mac = mac
        self.ios = ios
        self.attention = attention
        self.macUpstream = macUpstream
        self.tunedEngines = tunedEngines
        self.builtMacUpstreams = builtMacUpstreams
    }
    init(_ game: LibraryGame, building: Bool = false, queued: Bool = false, onConnectedDevice: Bool = false, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        var missingMacData = false
        var detectedUpstream: EngineUpstreamKind? = nil
        if game.appPath.isEmpty { mac = false }
        else {
            do {
                let bundle = try MacGameBundle.read(URL(fileURLWithPath: game.appPath))
                mac = bundle.titleID == game.titleID
                if mac { detectedUpstream = bundle.upstream }
            }
            catch MacGameBundle.Invalid.missingData { mac = false; missingMacData = true }
            catch { mac = false }
        }
        macUpstream = detectedUpstream
        builtMacUpstreams = game.sortedMacBuilds.map(\.upstream)
        isNxkitGeneric = detectedUpstream == .nxkit && NxkitBuildProfile.read(app: game.appPath) != nil
        tunedEngines = EngineUpstream.tunedEngines(forTitleID: game.titleID)
        ios = game.hasIOSBuild || onConnectedDevice
        if mac { attention = .none }
        else if building { attention = .building }
        else if queued { attention = .queued }
        else if missingMacData { attention = .missingData }
        else if !game.appPath.isEmpty {
            attention = !exists(game.appPath) || GameLibrary.onUnmountedVolume(game.appPath) ? .missingData : .fixFiles
        } else if ios { attention = .none }
        else if let base = game.inputs["base"]?.first, !base.isEmpty {
            attention = exists(base) ? .notBuilt : .missingData
        } else if let folder = game.inputs[GameLibrary.folderInput]?.first ?? (game.sourceFolder.isEmpty ? nil : game.sourceFolder) {
            attention = exists(folder) ? .notBuilt : .missingData
        } else { attention = .missingData }
    }
}

/// Matches the iOS AlertStateChip geometry, typography and attention color on artwork in either appearance.
struct LibraryArtworkChip: View {
    let state: LibraryArtworkState
    @EnvironmentObject private var loc: Localizer
    var body: some View {
        if let key = state.chipKey {
            ArtworkStatusChip(title: loc.t(key), symbol: state.symbol, color: state.color)
        }
    }
}

/// A native popover provides immediate whole-chip help and an explicit keyboard/controller activation path.
struct LibraryProfileChip: View {
    let title: String
    let explanation: String
    @Binding var showingHelp: Bool
    @State private var pinned = false

    var body: some View {
        Button { pinned.toggle(); showingHelp = pinned } label: {
            HStack(spacing: 6) {
                Text(title)
                Image(systemName: "info.circle").accessibilityHidden(true)
            }
            .font(DS.Font.footnote.weight(.semibold)).foregroundStyle(DS.Color.textPrimary)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black, in: Capsule())
            .overlay(DSPill().strokeBorder(ArtworkStatusChip.neutralColor, lineWidth: ArtworkStatusChip.strokeWidth))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).accessibilityHint(explanation)
        .onHover { inside in if inside { showingHelp = true } else if !pinned { showingHelp = false } }
        .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
            Text(explanation).font(DS.Font.body).padding(16).frame(width: 320, alignment: .leading)
        }
        .padTarget("hero.profile", scope: "main") { pinned = true; showingHelp = true }
    }
}
