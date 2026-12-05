import Foundation

/// The server the online features talk to: Nextendo Network unless the player names another one that speaks its API, in
/// `online-server.json` in the app's folder (NextendoStores.appFolder): `{"name": "…", "api": "https://…/api", "client_id": "…"}`.
/// Everything else (the game servers, the NAT server, the certificate authority) comes from that server's network configuration.
public struct NextendoServer: Equatable, Sendable, Decodable {
    public static let fileName = "online-server.json"
    public static let nextendo = NextendoServer(name: "Nextendo Network", api: URL(string: "https://nextendo.network/api")!, clientID: nil)

    public var name: String
    /// The API's base address, the one with oauth/authorize under it.
    public var api: URL
    /// The client ID of this app's registration with the server. Nextendo's is built into the app.
    public var clientID: String?

    public init(name: String, api: URL, clientID: String?) {
        self.name = name
        self.api = api
        self.clientID = clientID
    }

    private enum Keys: String, CodingKey { case name, api, clientID = "client_id" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        api = try c.decode(URL.self, forKey: .api)
        // https, or http to this machine for a server being developed
        let local = ["localhost", "127.0.0.1", "::1"].contains(api.host ?? "")
        guard api.scheme == "https" || (api.scheme == "http" && local) else {
            throw DecodingError.dataCorruptedError(forKey: .api, in: c, debugDescription: "not an https address")
        }
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? api.host ?? api.absoluteString
        clientID = try c.decodeIfPresent(String.self, forKey: .clientID).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The server `online-server.json` in `folder` names, nil without the file. A file that does not read as one throws.
    public static func load(in folder: URL = NextendoStores.appFolder()) throws -> NextendoServer? {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file)
        // a file with only `relays` (P2PRelays) names no server
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["api"] == nil, object["relays"] != nil { return nil }
        return try JSONDecoder().decode(NextendoServer.self, from: data)
    }

    public var isNextendo: Bool { api == Self.nextendo.api }

    /// What the session's files and settings of this server are named by: its host.
    public var key: String { (api.host ?? "server").lowercased() }
}

/// Where rooms and friends connect through when two devices cannot reach each other directly: n0's public relays unless
/// `online-server.json` has `"relays": ["https://…"]`, the player's own, or `"relays": []`, direct connections only.
public enum P2PRelays {
    /// nil for n0's public relays.
    public static func load(in folder: URL = NextendoStores.appFolder()) -> [String]? {
        let file = folder.appendingPathComponent(NextendoServer.fileName)
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let relays = object["relays"] as? [String] else { return nil }
        return relays.allSatisfy({ $0.hasPrefix("https://") || $0.hasPrefix("http://") }) ? relays : nil
    }
}

public struct NextendoConfig: Sendable {
    public var server: NextendoServer
    /// online-server.json is there but does not read: the app uses Nextendo Network and says so.
    public var serverFileUnreadable = false
    public var base: URL { server.api }
    public var redirectHost: String
    public var redirectPath: String
    public var requestTimeout: TimeInterval
    /// How long a game token is kept when Nextendo does not say (expires_in).
    public var gameTokenLife: TimeInterval
    /// An access token lives an hour: the session renews it a little before.
    public var accessTokenLife: TimeInterval
    /// How long a game's start waits for Nextendo before it starts offline.
    public var launchDeadline: TimeInterval
    /// Nextendo shows a player offline when their presence is not sent again within 90 seconds.
    public var presenceInterval: TimeInterval
    /// How long a game may take to start before its presence is given up (a start that failed).
    public var presenceStartWait: TimeInterval

    public static let standard = NextendoConfig(server: .nextendo, redirectHost: "127.0.0.1", redirectPath: "/callback",
                                                requestTimeout: 20, gameTokenLife: 3600, accessTokenLife: 50 * 60, launchDeadline: 8,
                                                presenceInterval: 60, presenceStartWait: 120)

    /// The standard settings with the server the player configured in `folder`.
    public static func configured(in folder: URL = NextendoStores.appFolder()) -> NextendoConfig {
        var config = standard
        do {
            config.server = try NextendoServer.load(in: folder) ?? .nextendo
        } catch {
            config.serverFileUnreadable = true
        }
        return config
    }

    func redirect(port: UInt16) -> String { "http://\(redirectHost):\(port)\(redirectPath)" }
}

enum NextendoEndpoint: String {
    case authorize = "oauth/authorize"
    case token = "oauth/token"
    case revoke = "oauth/revoke"
    case gameToken = "nex-token"
    case networkConfig = "developers/network-config"
    case onlineStatus = "online-status"
    case me
    case friends
    case accept = "friends/accept"
    case decline = "friends/decline"
    case remove = "friends/remove"
    case block = "friends/block"
    case unblock = "friends/unblock"
    case blocked = "friends/blocked"
    case favorite = "friends/favorite"
    case friendHistory = "friends/history"
    case history
    case presence
    case avatar
}

/// The environment a game reads online play from (the engine patch's DM_NEXTENDO switches).
public enum NextendoEnv: String, CaseIterable, Sendable {
    case enabled = "DM_NEXTENDO"
    case token = "DM_NEXTENDO_TOKEN"
    case pid = "DM_NEXTENDO_PID"
    case name = "DM_NEXTENDO_NAME"
    case server = "DM_NEXTENDO_SERVER"
    case nat = "DM_NEXTENDO_NAT"
    case authority = "DM_NEXTENDO_CA"
    case audience = "DM_NEXTENDO_AUD"
}
