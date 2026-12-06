import Foundation

public struct NextendoAccount: Equatable, Sendable {
    public var name: String
    public var pid: String
}

public enum NextendoNotice: Equatable, Sendable {
    case noClientID, signedOut, cancelled, listener, expired, scope, network
    case http(String)
    case refused(String)
    case notAllowed(NextendoRefusal)
    case serverFile
    case unknownFriendCode, ownFriendCode, friendListFull
    case friendsScope
    case notAnInvite
    case unreachable
    case noRoom
    case roomClosed
    case friends(String)

    init(_ error: Error) {
        switch error as? NextendoError {
        case .noClientID: self = .noClientID
        case .signedOut: self = .signedOut
        case .expired: self = .expired
        case .timedOut: self = .network
        case .cancelled: self = .cancelled
        case .listener: self = .listener
        case .http(let status, _) where status == 400 || status == 401: self = .expired
        case .http(403, _): self = .scope
        case .http(let status, let code): self = .http(code.map { "\(status) \($0)" } ?? String(status))
        case .refused(let why): self = .refused(why)
        case .notAllowed(let reason): self = .notAllowed(NextendoRefusal(rawValue: reason) ?? .unknown)
        case .badResponse: self = .http("?")
        case nil: self = .network
        }
    }
}

public enum NextendoRefusal: String, Sendable {
    case unverified, discordUnlinked = "discord_unlinked", suspended, disabled, elsewhere, unknown
}

@MainActor
public final class NextendoSession: ObservableObject {
    public static let shared = NextendoSession()

    @Published public private(set) var account: NextendoAccount?
    @Published public private(set) var busy = false
    @Published public var notice: NextendoNotice?

    public let games: NextendoGames
    let api: NextendoAPI
    private let store: NextendoTokenStore
    private let defaults: UserDefaults
    private var signIn: NextendoSignIn?
    private var access: (value: String, until: Date)?
    private var renewing: Task<String, Error>?
    private var ready: (env: [NextendoEnv: String], until: Date)?
    private var preparing: Task<[NextendoEnv: String], Error>?

    public init(api: NextendoAPI = NextendoAPI(), store: NextendoTokenStore? = nil, defaults: UserDefaults = .standard) {
        self.api = api
        self.store = store ?? NextendoStores.platformDefault(for: api.config.server)
        self.defaults = defaults
        games = NextendoGames(defaults: defaults)
        if self.store.load() != nil, let saved = defaults.dictionary(forKey: accountKey) as? [String: String] {
            account = NextendoAccount(name: saved["name"] ?? "", pid: saved["pid"] ?? "")
        }
        if api.config.serverFileUnreadable { notice = .serverFile }
    }

    var accountKey: String { "online.\(server.key).account" }

    public var clientID: String { server.clientID ?? (server.isNextendo ? BakedClientID.value : "") }

    public var server: NextendoServer { api.config.server }

    public var signedIn: Bool { account != nil }

    public convenience init(showing account: NextendoAccount) {
        self.init(store: NextendoStores.none, defaults: UserDefaults(suiteName: "nextendo.preview") ?? .standard)
        self.account = account
    }

    public func signIn(doneTitle: String) async {
        guard !busy else { return }
        guard !clientID.isEmpty else { notice = .noClientID; return }
        busy = true
        notice = nil
        defer { busy = false }
        let pkce = NextendoPKCE()
        let state = NextendoPKCE.randomVerifier()
        let flow = NextendoSignIn(config: api.config)
        signIn = flow
        defer { signIn = nil }
        do {
            let id = clientID
            let (code, redirect) = try await flow.run(state: state, doneTitle: doneTitle) { redirect in
                api.authorizeURL(clientID: id, redirect: redirect, challenge: pkce.challenge, state: state, scope: NextendoFeature.scope())
            }
            let tokens = try await api.exchange(code: code, verifier: pkce.verifier, redirect: redirect, clientID: id)
            guard let refresh = tokens.refresh else { throw NextendoError.badResponse }
            store.save(refresh)
            keep(tokens.access)
            remember(try await api.gameToken(access: tokens.access))
        } catch NextendoError.cancelled {
            notice = nil
        } catch {
            notice = NextendoNotice(error)
        }
    }

    public func signOut() async {
        let refresh = store.load()
        forget()
        notice = nil
        if let refresh, !clientID.isEmpty { await api.revoke(refresh, clientID: clientID) }
    }

    public func launchEnvironment(titleID: String) async -> [String: String] {
        if let room = P2PFriends.shared.roomEnvironment(titleID: titleID) { return room }
        guard games.isEnabled(titleID) else { return [:] }
        do {
            var env = try await readyEnvironment(within: api.config.launchDeadline)
            env[.enabled] = "1"
            if let aud = NextendoGames.audiences[NextendoGames.key(titleID)] { env[.audience] = aud }
            notice = nil
            return Dictionary(uniqueKeysWithValues: env.filter { !$0.value.isEmpty }.map { ($0.key.rawValue, $0.value) })
        } catch {
            notice = NextendoNotice(error)
            return [:]
        }
    }

    func readyEnvironment(within seconds: TimeInterval) async throws -> [NextendoEnv: String] {
        if let ready, ready.until > Date() { return ready.env }
        let task = preparing ?? Task { try await prepare() }
        preparing = task
        return try await Self.first(of: task, within: seconds)
    }

    private nonisolated static func first<T: Sendable>(of task: Task<T, Error>, within seconds: TimeInterval) async throws -> T {
        let race = Race<T>()
        return try await withCheckedThrowingContinuation { continuation in
            race.start(continuation, timer: Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                race.finish(.failure(NextendoError.timedOut))
            })
            Task { race.finish(await task.result) }
        }
    }

    private func prepare() async throws -> [NextendoEnv: String] {
        defer { preparing = nil }
        let access = try await accessToken()
        let token = try await api.gameToken(access: access)
        remember(token)
        let network = try await api.networkConfig(access: access)
        if let reason = try await api.onlineRefusal(gameToken: token.token) { throw NextendoError.notAllowed(reason) }
        let env: [NextendoEnv: String] = [.token: token.token, .pid: token.pid, .name: token.username, .server: network.serverHost ?? "",
                                          .nat: network.natHost ?? "", .authority: network.caPEM ?? ""]
        ready = (env, Date().addingTimeInterval(token.lifetime ?? api.config.gameTokenLife))
        return env
    }

    public func authorized<T>(_ route: (String) async throws -> T) async throws -> T {
        let token = try await accessToken()
        do {
            return try await route(token)
        } catch NextendoError.http(401, _) {
            if access?.value == token { access = nil }
            return try await route(try await accessToken())
        }
    }

    func accessToken() async throws -> String {
        if let access, access.until > Date() { return access.value }
        if let renewing { return try await renewing.value }
        let renewal = Task { try await renew() }
        renewing = renewal
        defer { renewing = nil }
        return try await renewal.value
    }

    private func renew() async throws -> String {
        guard !clientID.isEmpty else { throw NextendoError.noClientID }
        guard let refresh = store.load() else { throw NextendoError.signedOut }
        let tokens: NextendoTokens
        do {
            tokens = try await api.refresh(refresh, clientID: clientID)
        } catch NextendoError.http(let status, _) where status == 400 || status == 401 {
            forget()
            throw NextendoError.expired
        }
        if let next = tokens.refresh { store.save(next) }
        keep(tokens.access)
        return tokens.access
    }

    private func keep(_ token: String) {
        access = (token, Date().addingTimeInterval(api.config.accessTokenLife))
    }

    private func remember(_ token: NextendoGameToken) {
        let next = NextendoAccount(name: token.username, pid: token.pid)
        defaults.set(["name": next.name, "pid": next.pid], forKey: accountKey)
        account = next
    }

    private func forget() {
        store.save(nil)
        defaults.removeObject(forKey: accountKey)
        account = nil
        access = nil
        ready = nil
    }
}

private final class Race<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var outcome: Result<T, Error>?
    private var timer: Task<Void, Never>?

    func start(_ continuation: CheckedContinuation<T, Error>, timer: Task<Void, Never>) {
        lock.lock()
        let early = outcome
        if early == nil { self.continuation = continuation }
        self.timer = timer
        lock.unlock()
        if let early {
            timer.cancel()
            continuation.resume(with: early)
        }
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = continuation
        continuation = nil
        timer?.cancel()
        lock.unlock()
        waiting?.resume(with: result)
    }
}
