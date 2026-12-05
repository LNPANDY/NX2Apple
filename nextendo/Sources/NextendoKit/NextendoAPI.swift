import Foundation

public enum NextendoError: Error, Equatable, Sendable {
    case noClientID
    case signedOut
    /// Nextendo no longer takes the refresh token (revoked, or older than 30 days): the session signed out.
    case expired
    /// Nextendo did not answer in time for a game's start.
    case timedOut
    case cancelled
    case listener
    case badResponse
    case http(Int, String?)
    case refused(String)
    case notAllowed(String)
}

public struct NextendoTokens: Equatable, Sendable {
    public var access: String
    public var refresh: String?
}

public struct NextendoGameToken: Equatable, Sendable {
    public var token: String
    public var pid: String
    public var username: String
    /// Seconds the token is good for, as Nextendo says.
    public var lifetime: TimeInterval?
}

public struct NextendoNetworkConfig: Equatable, Sendable {
    public var serverHost: String?
    public var natHost: String?
    public var caPEM: String?
}

/// Nextendo Network's API for emulators and recomps (wiki.nextendo.network/developers).
public struct NextendoAPI: Sendable {
    public let config: NextendoConfig
    let session: URLSession

    public init(config: NextendoConfig = .configured(), session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    func url(_ endpoint: NextendoEndpoint) -> URL { config.base.appendingPathComponent(endpoint.rawValue) }

    public func authorizeURL(clientID: String, redirect: String, challenge: String, state: String, scope: String) -> URL {
        var c = URLComponents(url: url(.authorize), resolvingAgainstBaseURL: false)!
        c.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "state", value: state)
        ]
        return c.url!
    }

    public func exchange(code: String, verifier: String, redirect: String, clientID: String) async throws -> NextendoTokens {
        try tokens(await call(.token, form: ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
                                             "client_id": clientID, "code_verifier": verifier]))
    }

    public func refresh(_ refreshToken: String, clientID: String) async throws -> NextendoTokens {
        try tokens(await call(.token, form: ["grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": clientID]))
    }

    public func revoke(_ token: String, clientID: String) async {
        _ = try? await call(.revoke, form: ["token": token, "client_id": clientID])
    }

    public func gameToken(access: String) async throws -> NextendoGameToken {
        let j = try await call(.gameToken, bearer: access)
        guard let token = j.string("nex_token") else { throw NextendoError.badResponse }
        return NextendoGameToken(token: token, pid: j.string("pid") ?? "", username: j.string("username") ?? "",
                                 lifetime: j.int("expires_in").map { TimeInterval(max(0, $0 - 60)) })
    }

    public func networkConfig(access: String) async throws -> NextendoNetworkConfig {
        let j = try await call(.networkConfig, method: "GET", bearer: access)
        let pem = j.string("ca_pem")
        return NextendoNetworkConfig(serverHost: j.string("server_host"), natHost: j.string("nat_host"),
                                     caPEM: pem?.contains("BEGIN CERTIFICATE") == true ? pem : nil)
    }

    /// nil when the account may play online, else Nextendo's reason.
    public func onlineRefusal(gameToken: String) async throws -> String? {
        let j = try await call(.onlineStatus, method: "GET", bearer: gameToken)
        guard j.bool("allow") == false else { return nil }
        return j.string("reason") ?? "unknown"
    }

    func call(_ endpoint: NextendoEndpoint, method: String = "POST", query: [URLQueryItem] = [], form: [String: String]? = nil,
              json: [String: Any]? = nil, bearer: String? = nil) async throws -> NextendoJSON {
        var address = URLComponents(url: url(endpoint), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { address.queryItems = query }
        var request = URLRequest(url: address.url!, timeoutInterval: config.requestTimeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let form {
            request.httpBody = Self.formBody(form)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let answer = NextendoJSON(data: data)
        guard (200..<300).contains(status) else { throw NextendoError.http(status, answer.string("error") ?? answer.string("code")) }
        return answer
    }

    static func formBody(_ form: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return Data(form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").utf8)
    }

    private func tokens(_ j: NextendoJSON) throws -> NextendoTokens {
        guard let access = j.string("access_token") else { throw NextendoError.badResponse }
        return NextendoTokens(access: access, refresh: j.string("refresh_token"))
    }
}
