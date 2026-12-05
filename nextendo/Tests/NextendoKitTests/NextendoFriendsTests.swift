import Foundation
import XCTest
@testable import NextendoKit

@MainActor
final class NextendoFriendsTests: XCTestCase {
    private func signedIn(_ routes: [String: (Int, String)], startWait: TimeInterval = 120) -> NextendoSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.seen = []
        StubProtocol.delay = 0
        StubProtocol.routes = routes.merging(["POST /api/oauth/token": (200, #"{"access_token":"a1","refresh_token":"r2"}"#)]) { own, _ in own }
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        defaults.set(["name": "lia", "pid": "7"], forKey: "online.nextendo.network.account")
        var nextendo = NextendoConfig.testing
        nextendo.presenceStartWait = startWait
        let session = NextendoSession(api: NextendoAPI(config: nextendo, session: URLSession(configuration: config)), store: MemoryStore("r1"), defaults: defaults)
        return session
    }

    private func body(_ request: URLRequest) -> [String: Any] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                guard n > 0 else { break }
                data.append(buffer, count: n)
            }
            stream.close()
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func testTheSignInAsksForTheScopesOfTheFriendsFeatures() {
        let scopes = Set(NextendoFeature.scope().split(separator: " ").map(String.init))
        XCTAssertEqual(scopes, ["game.matchmaking", "identity", "friends", "history", "presence"])
        XCTAssertFalse(scopes.contains("profil"), "no feature edits the profile")
        XCTAssertFalse(scopes.contains("nextrupees.user"), "no game the app knows uses NextRupees")
    }

    func testTheListsAreReadWithOneRenewal() async {
        let session = signedIn([
            "GET /api/me": (200, #"{"account":{"pid":7,"username":"lia","name":"Lia","friend_code":"1234-5678-9012"},"presence":{"status":1}}"#),
            "GET /api/friends": (200, #"""
                {"friends":[{"pid":"8","username":"mo","friend_code":"2222","color":"#3a2a6a","favorite":true,"since":"2026-11-02T10:00:00Z",
                             "presence":{"status":2,"app_id":"0400C3F00006E000","jeu":"Mario Kart World","app_detail":"Knockout Tour "}},
                            {"pid":9,"username":"kit","name":"Kit"}, {"username":"no pid"}],
                 "requests":[{"pid":10,"username":"new"}],"sent":[{"pid":11,"username":"asked"}]}
                """#),
            "GET /api/friends/blocked": (200, #"{"blocked":[{"pid":12,"username":"rude"}]}"#),
            "GET /api/history": (200, #"{"history":[{"title_id":"0400C3F00006E000","name":"Mario Kart World","seconds":5400,"last_played":1764900000}]}"#)
        ])
        let friends = NextendoFriends(session: session)
        await friends.reload()
        XCTAssertNil(friends.notice)
        XCTAssertEqual(friends.me?.friendCode, "1234-5678-9012")
        XCTAssertEqual(friends.me?.presence.status, .online)
        XCTAssertEqual(friends.list.friends.map(\.key), [.nextendo(8), .nextendo(9)])
        let mo = friends.list.friends[0]
        XCTAssertEqual(mo.presence, OnlinePresence(status: .playing, titleID: "0400C3F00006E000", game: "Mario Kart World", detail: "Knockout Tour"))
        XCTAssertTrue(mo.favorite)
        XCTAssertNotNil(mo.since)
        XCTAssertEqual(friends.list.friends[1].displayName, "Kit")
        XCTAssertEqual(friends.list.requests.map(\.username), ["new"])
        XCTAssertEqual(friends.list.sent.map(\.username), ["asked"])
        XCTAssertEqual(friends.blocked.map(\.key), [.nextendo(12)])
        XCTAssertEqual(friends.played.first?.seconds, 5400)
        XCTAssertEqual(friends.played.first?.lastPlayed, Date(timeIntervalSince1970: 1764900000))
        XCTAssertEqual(StubProtocol.seen.filter { $0.url?.path == "/api/oauth/token" }.count, 1, "the four reads share one access token")
        let list = StubProtocol.seen.first { $0.url?.path == "/api/friends" }
        XCTAssertEqual(list?.url?.query, "images=0")
        XCTAssertEqual(list?.value(forHTTPHeaderField: "Authorization"), "Bearer a1")

        await session.signOut()
        XCTAssertNil(friends.me)
        XCTAssertTrue(friends.list.friends.isEmpty)
    }

    func testAFriendRequestSaysWhyNextendoRefusedIt() async {
        let session = signedIn(["POST /api/friends": (404, #"{"error":"not_found"}"#)])
        let friends = NextendoFriends(session: session)
        let sent = await friends.sendRequest(friendCode: "1234 5678-9012")
        XCTAssertFalse(sent)
        XCTAssertEqual(friends.notice, .unknownFriendCode)
        let request = StubProtocol.seen.first { $0.url?.path == "/api/friends" && $0.httpMethod == "POST" }
        XCTAssertEqual(request.map(body)?["friend_code"] as? String, "123456789012")

        StubProtocol.routes["POST /api/friends/remove"] = (403, "{}")
        await friends.perform(.remove, on: OnlinePlayer(key: .nextendo(8), username: "mo"))
        XCTAssertEqual(friends.notice, .friendsScope)
    }

    func testAnActionSendsThePlayerAndReadsTheListsAgain() async {
        let session = signedIn(["POST /api/friends/accept": (200, #"{"friend":{"pid":10}}"#), "GET /api/me": (200, #"{"account":{"pid":7}}"#)])
        let friends = NextendoFriends(session: session)
        await friends.perform(.accept, on: OnlinePlayer(key: .nextendo(10), username: "new"))
        let accept = StubProtocol.seen.first { $0.url?.path == "/api/friends/accept" }
        XCTAssertEqual(accept.map(body)?["pid"] as? Int, 10)
        XCTAssertTrue(StubProtocol.seen.contains { $0.url?.path == "/api/me" }, "the lists are read again")
    }

    func testThePresenceNamesTheGameAndTheEmulator() async throws {
        let session = signedIn(["POST /api/presence": (200, #"{"ok":true}"#)])
        try await session.authorized { try await session.api.publish(OnlinePresence(status: .playing, titleID: "0400C3F00006E000",
                                                                                      detail: String(repeating: "x", count: 80)), access: $0) }
        let sent = try XCTUnwrap(StubProtocol.seen.first { $0.url?.path == "/api/presence" }.map(body))
        XCTAssertEqual(sent["status"] as? Int, 2)
        XCTAssertEqual(sent["app_id"] as? String, "0400C3F00006E000")
        XCTAssertEqual(sent["platform"] as? String, "emulator")
        XCTAssertEqual((sent["app_detail"] as? String)?.count, 64)
    }

    func testAnAccessTokenNextendoNoLongerTakesIsRenewedOnce() async throws {
        let session = signedIn(["GET /api/me": (401, "{}")])
        do {
            _ = try await session.authorized { try await session.api.me(access: $0) }
            XCTFail("401 twice is an error")
        } catch NextendoError.http(401, _) {}
        XCTAssertEqual(StubProtocol.seen.filter { $0.url?.path == "/api/oauth/token" }.count, 2)
        XCTAssertEqual(StubProtocol.seen.filter { $0.url?.path == "/api/me" }.count, 2)
    }

    func testAPresenceWaitsForTheGameToRun() async throws {
        let session = signedIn(["POST /api/presence": (200, #"{"ok":true}"#)], startWait: 0.5)
        let feed = NextendoPresenceFeed(session: session, defaults: UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!)
        feed.playing("0100000000010000") { false }
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertFalse(StubProtocol.seen.contains { $0.url?.path == "/api/presence" }, "a game that never ran shows nothing")
        feed.playing("0100000000010000") { true }
        try await Task.sleep(nanoseconds: 500_000_000)
        let sent = StubProtocol.seen.filter { $0.url?.path == "/api/presence" }.map(body)
        XCTAssertEqual(sent.first?["status"] as? Int, 2)
    }

    func testWhatFriendsSeeIsThePlayersChoice() async throws {
        let session = signedIn(["POST /api/presence": (200, #"{"ok":true}"#)])
        let defaults = UserDefaults(suiteName: "nextendo.tests.\(UUID().uuidString)")!
        let feed = NextendoPresenceFeed(session: session, defaults: defaults)
        XCTAssertEqual(feed.visibility, .playing, "friends see the game by default")
        feed.playing("0100000000010000") { true }
        try await Task.sleep(nanoseconds: 500_000_000)
        feed.visibility = .online
        try await Task.sleep(nanoseconds: 300_000_000)
        feed.visibility = .offline
        try await Task.sleep(nanoseconds: 300_000_000)
        let sent = StubProtocol.seen.filter { $0.url?.path == "/api/presence" }.map(body)
        XCTAssertEqual(sent.map { $0["status"] as? Int }, [2, 1, 0], "a change is sent at once while the game runs")
        XCTAssertEqual(sent[1]["app_id"] as? String, "", "online hides the game")
        XCTAssertEqual(NextendoPresenceFeed(session: session, defaults: defaults).visibility, .offline, "the choice is kept")
    }
}
