import Foundation
import XCTest
@testable import NextendoKit

final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var routes: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var seen: [URLRequest] = []
    nonisolated(unsafe) static var delay: TimeInterval = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append(request)
        if Self.delay > 0 { Thread.sleep(forTimeInterval: Self.delay) }
        let key = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        let (status, body) = Self.routes[key] ?? (404, "{}")
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class MemoryStore: NextendoTokenStore, @unchecked Sendable {
    var token: String?
    init(_ token: String?) { self.token = token }
    func load() -> String? { token }
    func save(_ token: String?) { self.token = token }
}

extension NextendoConfig {
    /// Nextendo Network with a client ID, as online-server.json would name one: tests do not depend on the built-in one.
    static var testing: NextendoConfig {
        var config = standard
        config.server.clientID = "nxc_test"
        return config
    }
}

final class NextendoKitTests: XCTestCase {
    func testTheScopeIsTheImplementedFeatures() {
        XCTAssertEqual(NextendoFeature.scope(), NextendoFeature.implemented.flatMap(\.scopes).joined(separator: " "))
        XCTAssertTrue(NextendoFeature.scope().contains("game.matchmaking"))
    }

    func testTheChallengeIsTheVerifiersSHA256InBase64URL() {
        XCTAssertEqual(NextendoPKCE(verifier: "dBjftJeZ4CVP-mJ92K9rkBf8sMl2CIYKX8u55yMEs3k").challenge, "ejyKn3iyUJ-KgtDwUcsC8_ugADN9MDy92GY3rZqoeCE")
        XCTAssertGreaterThanOrEqual(NextendoPKCE.randomVerifier().count, 43)
    }

    func testTheLoopbackCallback() {
        let ok = LoopbackCallback(request: "GET /callback?code=abc&state=s1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", path: "/callback")
        XCTAssertEqual(ok?.code, "abc")
        XCTAssertEqual(ok?.state, "s1")
        XCTAssertEqual(LoopbackCallback(request: "GET /callback?error=access_denied&state=s1 HTTP/1.1\r\n\r\n", path: "/callback")?.error, "access_denied")
        XCTAssertNil(LoopbackCallback(request: "GET /favicon.ico HTTP/1.1\r\n\r\n", path: "/callback"))
    }

    func testTheAuthorizeAddress() {
        let url = NextendoAPI().authorizeURL(clientID: "nxc_1", redirect: "http://127.0.0.1:5000/callback", challenge: "c", state: "s", scope: "game.matchmaking")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(url.host, "nextendo.network")
        XCTAssertEqual(url.path, "/api/oauth/authorize")
        XCTAssertEqual(items.first { $0.name == "redirect_uri" }?.value, "http://127.0.0.1:5000/callback")
        XCTAssertEqual(items.first { $0.name == "code_challenge_method" }?.value, "S256")
    }

    func testFormBodyEncodesReservedCharacters() {
        XCTAssertEqual(String(data: NextendoAPI.formBody(["b": "a+b c", "a": "x/y="]), encoding: .utf8), "a=x%2Fy%3D&b=a%2Bb%20c")
    }

    func testGamesAreKeptByTitleID() {
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        let games = NextendoGames(defaults: defaults)
        games.set("0400c3f00006e000", true)
        XCTAssertTrue(games.isEnabled("0400C3F00006E000"))
        games.set("0400C3F00006E000", false)
        XCTAssertFalse(games.isEnabled("0400c3f00006e000"))
    }

    func testTheFileStoreIsPrivate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = NextendoFileTokenStore(url: dir.appendingPathComponent("s/token"))
        store.save("r1")
        store.save("r2")
        XCTAssertEqual(store.load(), "r2")
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        store.save(nil)
        XCTAssertNil(store.load())
        try? FileManager.default.removeItem(at: dir)
    }

    @MainActor
    func testAGameStartsWithTheSessionWhenOnlinePlayIsOn() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.seen = []
        StubProtocol.routes = [
            "POST /api/oauth/token": (200, #"{"access_token":"a1","refresh_token":"r2"}"#),
            "POST /api/nex-token": (200, #"{"nex_token":"nx2.abc","pid":1234,"username":"lia"}"#),
            "GET /api/developers/network-config": (200, #"{"server_host":"nex.example","nat_host":"nat.example","ca_pem":"-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----\n"}"#),
            "GET /api/online-status": (200, #"{"allow":true}"#)
        ]
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        let store = MemoryStore("r1")
        let session = NextendoSession(api: NextendoAPI(config: .testing, session: URLSession(configuration: config)), store: store, defaults: defaults)
        let off = await session.launchEnvironment(titleID: "0400C3F00006E000")
        XCTAssertEqual(off, [:])
        session.games.set("0400C3F00006E000", true)
        let env = await session.launchEnvironment(titleID: "0400C3F00006E000")
        XCTAssertEqual(env["DM_NEXTENDO"], "1")
        XCTAssertEqual(env["DM_NEXTENDO_TOKEN"], "nx2.abc")
        XCTAssertEqual(env["DM_NEXTENDO_PID"], "1234")
        XCTAssertEqual(env["DM_NEXTENDO_NAME"], "lia")
        XCTAssertEqual(env["DM_NEXTENDO_SERVER"], "nex.example")
        XCTAssertEqual(env["DM_NEXTENDO_NAT"], "nat.example")
        XCTAssertEqual(env["DM_NEXTENDO_AUD"], "ed9e2f05d286f7b8")
        XCTAssertNotNil(env["DM_NEXTENDO_CA"])
        XCTAssertEqual(store.token, "r2")
        XCTAssertEqual(session.account?.name, "lia")
        XCTAssertNil(session.notice)
        let token = StubProtocol.seen.first { $0.url?.path == "/api/oauth/token" }
        XCTAssertEqual(token?.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
    }

    @MainActor
    func testAnExpiredSignInSignsOutAndStartsTheGameOffline() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.routes = ["POST /api/oauth/token": (400, #"{"error":"invalid_grant"}"#)]
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        let store = MemoryStore("r1")
        let session = NextendoSession(api: NextendoAPI(config: .testing, session: URLSession(configuration: config)), store: store, defaults: defaults)
        session.games.set("0100000000010000", true)
        let env = await session.launchEnvironment(titleID: "0100000000010000")
        XCTAssertEqual(env, [:], "the game starts offline")
        XCTAssertNil(store.token)
        XCTAssertFalse(session.signedIn)
        XCTAssertEqual(session.notice, .expired)
    }

    @MainActor
    func testARefusedAccountSaysWhy() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.routes = [
            "POST /api/oauth/token": (200, #"{"access_token":"a1"}"#),
            "POST /api/nex-token": (200, #"{"nex_token":"nx2.abc","pid":"1","username":"lia"}"#),
            "GET /api/developers/network-config": (200, #"{}"#),
            "GET /api/online-status": (200, #"{"allow":false,"reason":"discord_unlinked"}"#)
        ]
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        let session = NextendoSession(api: NextendoAPI(config: .testing, session: URLSession(configuration: config)), store: MemoryStore("r1"), defaults: defaults)
        session.games.set("0100000000010000", true)
        _ = await session.launchEnvironment(titleID: "0100000000010000")
        XCTAssertEqual(session.notice, .notAllowed(.discordUnlinked))
    }

    @MainActor
    private func stubbed(_ routes: [String: (Int, String)], deadline: TimeInterval = 8) -> NextendoSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.seen = []
        StubProtocol.delay = 0
        StubProtocol.routes = routes
        var nextendo = NextendoConfig.testing
        nextendo.launchDeadline = deadline
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        let session = NextendoSession(api: NextendoAPI(config: nextendo, session: URLSession(configuration: config)), store: MemoryStore("r1"), defaults: defaults)
        session.games.set("0100000000010000", true)
        return session
    }

    private static let ready: [String: (Int, String)] = [
        "POST /api/oauth/token": (200, #"{"access_token":"a1","refresh_token":"r2"}"#),
        "POST /api/nex-token": (200, #"{"nex_token":"nx2.abc","pid":"1","username":"lia","expires_in":3600}"#),
        "GET /api/developers/network-config": (200, #"{}"#),
        "GET /api/online-status": (200, #"{"allow":true}"#)
    ]

    @MainActor
    func testTwoQuickStartsAskNextendoOnceAndTheNextStartAsksNothing() async {
        let session = stubbed(Self.ready)
        async let first = session.launchEnvironment(titleID: "0100000000010000")
        async let second = session.launchEnvironment(titleID: "0100000000010000")
        let (a, b) = await (first, second)
        XCTAssertEqual(a["DM_NEXTENDO_TOKEN"], "nx2.abc")
        XCTAssertEqual(a, b)
        XCTAssertEqual(StubProtocol.seen.filter { $0.url?.path == "/api/oauth/token" }.count, 1, "one renewal: a second one would spend the rotated refresh token")
        let asked = StubProtocol.seen.count
        _ = await session.launchEnvironment(titleID: "0100000000010000")
        XCTAssertEqual(StubProtocol.seen.count, asked, "the game token and the configuration serve until the token expires")
    }

    @MainActor
    func testASlowNextendoStartsTheGameOfflineAndServesTheNextStart() async throws {
        let session = stubbed(Self.ready, deadline: 0.2)
        StubProtocol.delay = 0.3
        let start = Date()
        let env = await session.launchEnvironment(titleID: "0100000000010000")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "the start waits for the deadline, not for Nextendo's four answers")
        XCTAssertEqual(env, [:])
        XCTAssertEqual(session.notice, .network)
        StubProtocol.delay = 0
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let later = await session.launchEnvironment(titleID: "0100000000010000")
        XCTAssertEqual(later["DM_NEXTENDO_TOKEN"], "nx2.abc", "what the first start asked for went on")
    }

    func testTheTokenStoreIsTheAppsOwn() {
        #if os(macOS)
        let store = NextendoStores.platformDefault(for: .nextendo, bundle: .main) as? NextendoFileTokenStore
        XCTAssertEqual(store?.url.lastPathComponent, "nextendo.network.session")
        let other = NextendoServer(name: "Home", api: URL(string: "https://online.example/api")!, clientID: nil)
        XCTAssertEqual((NextendoStores.platformDefault(for: other, bundle: .main) as? NextendoFileTokenStore)?.url.lastPathComponent,
                       "online.example.session", "another server never gets Nextendo's token")
        XCTAssertEqual(store?.url.deletingLastPathComponent().lastPathComponent, Bundle.main.bundleIdentifier ?? "NextendoKit")
        #endif
    }

    func testAnotherServerIsAFileAway() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertEqual(NextendoConfig.configured(in: folder).server, .nextendo, "no file: Nextendo Network")
        XCTAssertFalse(NextendoConfig.configured(in: folder).serverFileUnreadable)
        let file = folder.appendingPathComponent(NextendoServer.fileName)
        try Data(#"{"name":"Home server","api":"https://online.example/api","client_id":"own_1"}"#.utf8).write(to: file)
        let server = NextendoConfig.configured(in: folder).server
        XCTAssertEqual(server, NextendoServer(name: "Home server", api: URL(string: "https://online.example/api")!, clientID: "own_1"))
        XCTAssertFalse(server.isNextendo)
        let url = NextendoAPI(config: NextendoConfig.configured(in: folder)).authorizeURL(clientID: "own_1", redirect: "http://127.0.0.1:1/callback", challenge: "c", state: "s", scope: "x")
        XCTAssertEqual(url.absoluteString.components(separatedBy: "?").first, "https://online.example/api/oauth/authorize")
        for broken in [#"{"api":"ftp://online.example"}"#, #"{"api":"http://online.example/api"}"#, "not json"] {
            try Data(broken.utf8).write(to: file)
            let config = NextendoConfig.configured(in: folder)
            XCTAssertEqual(config.server, .nextendo, broken)
            XCTAssertTrue(config.serverFileUnreadable, "the session says the file does not read: \(broken)")
        }
        try Data(#"{"api":"http://127.0.0.1:8080/api"}"#.utf8).write(to: file)
        XCTAssertEqual(NextendoConfig.configured(in: folder).server.name, "127.0.0.1", "http to this machine, the name defaults to the host")
    }

    func testRelaysAreTheFilesToo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(P2PRelays.load(in: folder), "no file: n0's public relays")
        let file = folder.appendingPathComponent(NextendoServer.fileName)
        try Data(#"{"relays":["https://relay.example"]}"#.utf8).write(to: file)
        XCTAssertEqual(P2PRelays.load(in: folder), ["https://relay.example"])
        let config = NextendoConfig.configured(in: folder)
        XCTAssertEqual(config.server, .nextendo, "relays alone name no server")
        XCTAssertFalse(config.serverFileUnreadable)
        try Data(#"{"relays":[]}"#.utf8).write(to: file)
        XCTAssertEqual(P2PRelays.load(in: folder), [], "direct connections only")
        try Data(#"{"api":"https://online.example/api","relays":["https://relay.example"]}"#.utf8).write(to: file)
        XCTAssertEqual(P2PRelays.load(in: folder), ["https://relay.example"])
        XCTAssertEqual(NextendoConfig.configured(in: folder).server.api, URL(string: "https://online.example/api"))
        try Data(#"{"relays":["relay.example"]}"#.utf8).write(to: file)
        XCTAssertNil(P2PRelays.load(in: folder), "not an address: the public relays")
    }
}
