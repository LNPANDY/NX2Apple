import Foundation

public struct NextendoServer: Equatable, Sendable, Decodable {
    public static let fileName = "online-server.json"
    public static let nextendo = NextendoServer(name: "Nextendo Network", api: URL(string: "https://nextendo.network/api")!, clientID: nil)

    public var name: String
    public var api: URL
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
        let local = ["localhost", "127.0.0.1", "::1"].contains(api.host ?? "")
        guard api.scheme == "https" || (api.scheme == "http" && local) else {
            throw DecodingError.dataCorruptedError(forKey: .api, in: c, debugDescription: "not an https address")
        }
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? api.host ?? api.absoluteString
        clientID = try c.decodeIfPresent(String.self, forKey: .clientID).flatMap { $0.isEmpty ? nil : $0 }
    }

    public static func load(in folder: URL = NextendoStores.appFolder()) throws -> NextendoServer? {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["api"] == nil, object["relays"] != nil { return nil }
        return try JSONDecoder().decode(NextendoServer.self, from: data)
    }

    public var isNextendo: Bool { api == Self.nextendo.api }

    public var key: String { (api.host ?? "server").lowercased() }
}

public enum P2PRelays {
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
    public var serverFileUnreadable = false
    public var base: URL { server.api }
    public var redirectHost: String
    public var redirectPath: String
    public var requestTimeout: TimeInterval
    public var gameTokenLife: TimeInterval
    public var accessTokenLife: TimeInterval
    public var launchDeadline: TimeInterval
    public var presenceInterval: TimeInterval
    public var presenceStartWait: TimeInterval

    public static let standard = NextendoConfig(server: .nextendo, redirectHost: "127.0.0.1", redirectPath: "/callback",
                                                requestTimeout: 20, gameTokenLife: 3600, accessTokenLife: 50 * 60, launchDeadline: 8,
                                                presenceInterval: 60, presenceStartWait: 120)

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
