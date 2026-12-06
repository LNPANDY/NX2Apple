import Foundation
import BurrowKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public struct OnlineDevice: Equatable, Sendable, Identifiable {
    public var device: String
    public var label: String
    public var added: UInt64
    public var this: Bool
    public var keeper: Bool

    public init(device: String, label: String, added: UInt64, this: Bool, keeper: Bool) {
        self.device = device
        self.label = label
        self.added = added
        self.this = this
        self.keeper = keeper
    }

    public var id: String { device }
}

@MainActor
public final class P2PFriends: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case closed, opening, needsSetup, ready, removed
        case failed(String)
    }

    public struct Linking: Equatable, Sendable {
        public var code = ""
        public var link = ""
        public var words: [String] = []
    }

    public static let shared = P2PFriends()

    @Published public private(set) var phase: Phase = .closed
    @Published public private(set) var me: OnlinePlayer?
    @Published public private(set) var invite = ""
    @Published public private(set) var list = FriendList()
    @Published public private(set) var blocked: [OnlinePlayer] = []
    @Published public private(set) var devices: [OnlineDevice] = []
    @Published public private(set) var keeper = false
    @Published public private(set) var recoveryPhrase: String?
    @Published public private(set) var linking: Linking?
    @Published public private(set) var busy = false
    @Published public var notice: NextendoNotice?
    @Published public internal(set) var room: OnlineRoom?

    var burrow: Burrow?
    var bridge: VlanBridge?
    var roomKeeper: Task<Void, Never>?
    var lastShared: OnlinePresence?
    private var setup: BurrowSetup?
    private var opening: Task<Void, Never>?
    private var linkAnswer: CheckedContinuation<Bool, Never>?
    private lazy var linkUi = LinkUi(owner: self)
    private lazy var events = Events(owner: self)
    private let folder: URL
    let defaults: UserDefaults
    private let live: Bool

    public init(folder: URL = NextendoStores.appFolder(), defaults: UserDefaults = .standard) {
        self.folder = folder
        self.defaults = defaults
        live = true
    }

    init(showing me: OnlinePlayer?, list: FriendList = FriendList(), phase: Phase = .ready, devices: [OnlineDevice] = [], recoveryPhrase: String? = nil) {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("p2p-sample")
        defaults = UserDefaults(suiteName: "p2p-sample") ?? .standard
        live = false
        self.me = me
        self.list = list
        self.phase = phase
        self.devices = devices
        self.keeper = true
        self.recoveryPhrase = recoveryPhrase
    }

    public var ready: Bool { phase == .ready }
    public var name: String { me?.name ?? "" }
    public var avatar: OnlineAvatar? { me?.avatar }

    public func open() async {
        guard live else { return }
        if let opening { return await opening.value }
        guard phase == .closed || phase.failed else { return }
        let task = Task { await start() }
        opening = task
        await task.value
        opening = nil
    }

    private func start() async {
        phase = .opening
        do {
            let config = BurrowConfig(scheme: "nx2a-online", network: BurrowNetwork(relays: P2PRelays.load(in: folder)),
                                      data: folder.appendingPathComponent("burrow-data", isDirectory: true).path)
            switch try await openBurrow(storage: try storage(), events: events, config: config) {
            case .ready(let burrow): adopt(burrow)
            case .needsSetup(let setup):
                self.setup = setup
                phase = .needsSetup
            }
        } catch {
            phase = .failed(String(describing: error))
        }
    }

    private func storage() throws -> BurrowStorage {
        let place = folder.appendingPathComponent("burrow", isDirectory: true)
        let service = "\(Bundle.main.bundleIdentifier ?? "nx2a-online").burrow"
        #if os(macOS)
        return try AppleStorage(service: service, folder: place, secrets: .files)
        #else
        return try AppleStorage(service: service, folder: place)
        #endif
    }

    public func create(name: String? = nil) async {
        guard let setup else { return }
        await work {
            let done = try await setup.create(label: Self.deviceLabel)
            self.recoveryPhrase = done.recoveryPhrase
            self.adopt(done.burrow)
            let chosen = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = chosen.isEmpty ? AvatarAnimals.madeUpName() : chosen
            let animal = AvatarAnimals.animal(inName: name) ?? AvatarAnimals.animal(forKey: self.me?.key.p2p ?? name)
            _ = try await done.burrow.setProfile(name: name, avatar: .animal(name: animal))
            self.refresh()
        }
    }

    public func recover(phrase: String) async {
        guard let setup else { return }
        await work {
            let done = try await setup.recover(phrase: phrase, label: Self.deviceLabel)
            self.recoveryPhrase = done.recoveryPhrase
            self.adopt(done.burrow)
            if (try? done.burrow.me())?.profile == nil {
                let name = AvatarAnimals.madeUpName()
                _ = try await done.burrow.setProfile(name: name, avatar: .animal(name: AvatarAnimals.animal(inName: name) ?? "Otter"))
                self.refresh()
            }
        }
    }

    public func linkThisDevice() async {
        guard let setup else { return }
        linking = Linking()
        await work {
            let burrow = try await setup.linkThisDevice(ui: self.linkUi)
            self.linking = nil
            self.adopt(burrow)
        }
        linking = nil
    }

    public func addDevice(code: String, label: String = "", asKeeper: Bool = false) async {
        guard let burrow else { return }
        linking = Linking(code: code)
        await work {
            try await burrow.addDevice(code: code, label: label.isEmpty ? "Device" : label, asKeeper: asKeeper, ui: self.linkUi)
        }
        linking = nil
        refresh()
    }

    func showSample(linking: Linking) { self.linking = linking }

    public func answerLink(_ same: Bool) {
        linkAnswer?.resume(returning: same)
        linkAnswer = nil
    }

    public func cancelLink() {
        answerLink(false)
        linking = nil
    }

    public func dismissRecoveryPhrase() { recoveryPhrase = nil }

    public func removeDevice(_ device: String) async {
        guard let burrow else { return }
        await work { try await burrow.removeDevice(device: device) }
        refresh()
    }

    public func renameDevice(_ device: String, label: String) async {
        guard let burrow else { return }
        await work { try await burrow.renameDevice(device: device, label: label) }
        refresh()
    }

    public func setName(_ name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let burrow else { return }
        await work { _ = try await burrow.setProfile(name: String(name.prefix(32)), avatar: await self.currentAvatar(burrow)) }
        refresh()
    }

    public func setAvatar(animal: String) async {
        guard let burrow, AvatarAnimals.emoji(animal) != nil else { return }
        await work { _ = try await burrow.setProfile(name: self.name, avatar: .animal(name: animal)) }
        refresh()
    }

    @discardableResult
    public func setPicture(_ data: Data) async -> Bool {
        guard let burrow, !data.isEmpty, data.count <= Int(maxPicture()) else { return false }
        var done = false
        await work {
            _ = try await burrow.setProfile(name: self.name, avatar: .picture(bytes: data))
            done = true
        }
        refresh()
        return done
    }

    private func currentAvatar(_ burrow: Burrow) async -> NewAvatar {
        switch (try? burrow.me())?.profile?.avatar {
        case .picture(let hash):
            if let bytes = try? await burrow.picture(hash: hash) { return .picture(bytes: bytes) }
            return .animal(name: AvatarAnimals.animal(forKey: me?.key.p2p ?? ""))
        case .animal(let name): return .animal(name: name)
        case nil: return .animal(name: AvatarAnimals.animal(forKey: me?.key.p2p ?? ""))
        }
    }

    public func picture(of avatar: OnlineAvatar?) -> URL? {
        guard case .picture(let hash) = avatar else { return nil }
        let url = pictures.appendingPathComponent(hash + ".img")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private var pictures: URL { folder.appendingPathComponent("avatars", isDirectory: true) }

    private func keepPicture(_ hash: Data) async {
        let url = pictures.appendingPathComponent(hash.hex + ".img")
        guard !FileManager.default.fileExists(atPath: url.path), let burrow,
              let bytes = try? await burrow.picture(hash: hash) else { return }
        try? FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        try? bytes.write(to: url, options: .atomic)
        objectWillChange.send()
    }

    public func reload() async {
        await open()
        guard let burrow else { return }
        await burrow.catchUp()
        refresh()
    }

    @discardableResult
    public func sendRequest(invite link: String) async -> Bool {
        await open()
        guard let burrow else { notice = .unreachable; return false }
        guard readInvite(link: link) != nil else { notice = .notAnInvite; return false }
        guard readInvite(link: link)?.person != me?.key.p2p else { notice = .ownFriendCode; return false }
        var sent = false
        await work {
            _ = try await burrow.request(invite: link)
            sent = true
        }
        refresh()
        return sent
    }

    public func perform(_ action: NextendoFriendAction, on friend: OnlinePlayer) async {
        guard let id = friend.key.p2p, let burrow else { return }
        await work {
            switch action {
            case .accept: try await burrow.accept(person: id)
            case .decline: try await burrow.decline(person: id)
            case .remove: try await burrow.remove(person: id)
            case .block: try await burrow.block(person: id)
            case .unblock: try await burrow.unblock(person: id)
            }
        }
        refresh()
    }

    public func setMuted(_ muted: Bool, for friend: OnlinePlayer) async {
        guard let id = friend.key.p2p, let burrow else { return }
        await work { try await burrow.mute(person: id, muted: muted) }
        refresh()
    }

    public func setFavorite(_ favorite: Bool, for friend: OnlinePlayer) {
        guard let id = friend.key.p2p else { return }
        var kept = Set(defaults.stringArray(forKey: "p2p.favorites") ?? [])
        if favorite { kept.insert(id) } else { kept.remove(id) }
        defaults.set(Array(kept).sorted(), forKey: "p2p.favorites")
        refresh()
    }

    public func share(_ presence: OnlinePresence) async {
        lastShared = presence
        guard let burrow else { return }
        let message: Presence = switch presence.status {
        case .offline: .offline
        case .online: .online
        case .playing: .playing(titleId: UInt64(presence.titleID, radix: 16) ?? 0, game: presence.game,
                                room: room.flatMap { $0.hosting && $0.titleID == presence.titleID.uppercased() ? $0.link : nil })
        }
        burrow.setPresence(presence: message)
    }

    public func forget() async {
        leaveRoom()
        if let burrow {
            var forgotten = false
            await work {
                try await burrow.forgetThisDevice()
                forgotten = true
            }
            guard forgotten else { return }
        }
        burrow = nil
        setup = nil
        try? FileManager.default.removeItem(at: pictures)
        me = nil
        list = FriendList()
        blocked = []
        devices = []
        invite = ""
        phase = .closed
        await open()
    }

    private func work(_ body: @escaping @MainActor () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await body()
            notice = nil
        } catch {
            notice = .friends(Self.reason(error))
        }
    }

    static func reason(_ error: Error) -> String {
        switch error as? BurrowError {
        case .Key(let message)?: message
        case .Inner(let message)?: message
        case nil: error.localizedDescription
        }
    }

    private func adopt(_ burrow: Burrow) {
        self.burrow = burrow
        setup = nil
        phase = .ready
        invite = (try? burrow.invite()) ?? ""
        refresh()
        if let lastShared { Task { await share(lastShared) } }
    }

    func refresh() {
        guard let burrow else { return }
        let mine = try? burrow.me()
        if mine?.removed == true { phase = .removed }
        keeper = mine?.keeper ?? false
        devices = burrow.devices().map { OnlineDevice(device: $0.device, label: $0.label, added: $0.added, this: $0.this, keeper: $0.keeper) }
        let favorites = Set(defaults.stringArray(forKey: "p2p.favorites") ?? [])
        me = mine.map { player($0.person, name: $0.profile?.name ?? "", profile: $0.profile, presence: lastShared ?? OnlinePresence(status: .online)) }
        list = FriendList(
            friends: burrow.friends().map { friend in
                var player = self.player(friend.person, name: friend.name, profile: friend.profile, presence: Self.presence(friend.presence))
                player.favorite = favorites.contains(friend.person)
                player.muted = friend.muted
                return player
            },
            requests: burrow.requests().map { player($0.person, name: $0.name, profile: nil, presence: .offline) },
            sent: burrow.sentRequests().map { player($0.person, name: "", profile: nil, presence: .offline) })
        blocked = burrow.blocked().filter(\.blocked).map { player($0.person, name: "", profile: nil, presence: .offline) }
        for profile in [mine?.profile] + burrow.friends().map(\.profile) {
            if case .picture(let hash)? = profile?.avatar { Task { await keepPicture(hash) } }
        }
    }

    private func player(_ person: String, name: String, profile: Profile?, presence: OnlinePresence) -> OnlinePlayer {
        OnlinePlayer(key: .p2p(person), username: name, name: profile?.name ?? "", friendCode: (try? personFriendCode(id: person)) ?? "",
                     color: AvatarAnimals.color(forKey: person), presence: presence, avatar: profile.map { OnlineAvatar($0.avatar) })
    }

    private static func presence(_ presence: Presence) -> OnlinePresence {
        switch presence {
        case .online: return OnlinePresence(status: .online)
        case .playing(let titleID, let game, let room):
            return OnlinePresence(status: .playing, titleID: String(format: "%016llX", titleID), game: game, room: room)
        case .offline: return .offline
        }
    }

    fileprivate func handle(_ event: BurrowEvent) {
        switch event {
        case .profile(_, let profile):
            if case .picture(let hash) = profile.avatar { Task { await keepPicture(hash) } }
        case .thisDeviceRemoved:
            phase = .removed
        case .room(let event):
            roomEvent(event)
        case .roomOpenedAgain:
            Task { await roomOpenedAgain() }
        default:
            break
        }
        refresh()
    }

    fileprivate func showCode(_ code: String, link: String) {
        linking = Linking(code: code, link: link)
    }

    fileprivate func confirmWords(_ words: [String]) async -> Bool {
        linking = Linking(code: linking?.code ?? "", link: linking?.link ?? "", words: words)
        return await withCheckedContinuation { continuation in
            linkAnswer?.resume(returning: false)
            linkAnswer = continuation
        }
    }

    static var deviceLabel: String {
        #if canImport(AppKit)
        Host.current().localizedName ?? "Mac"
        #elseif canImport(UIKit)
        UIDevice.current.name
        #else
        "Device"
        #endif
    }
}

private extension P2PFriends.Phase {
    var failed: Bool { if case .failed = self { true } else { false } }
}

private final class Events: BurrowEvents, @unchecked Sendable {
    weak var owner: P2PFriends?

    init(owner: P2PFriends) { self.owner = owner }

    func event(event: BurrowEvent) {
        let owner = self.owner
        Task { @MainActor in owner?.handle(event) }
    }
}

private final class LinkUi: BurrowLinkUi, @unchecked Sendable {
    weak var owner: P2PFriends?

    init(owner: P2PFriends) { self.owner = owner }

    func showCode(code: String, link: String) {
        let owner = self.owner
        Task { @MainActor in owner?.showCode(code, link: link) }
    }

    func confirmWords(words: [String]) async -> Bool {
        guard let owner = await MainActor.run(body: { self.owner }) else { return false }
        return await owner.confirmWords(words)
    }
}
