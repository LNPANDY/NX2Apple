import AuthenticationServices
import CryptoKit
import Foundation
import Network
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// PKCE (RFC 7636) for a public client.
public struct NextendoPKCE: Sendable {
    public let verifier: String
    public let challenge: String

    public init(verifier: String = NextendoPKCE.randomVerifier()) {
        self.verifier = verifier
        challenge = Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func randomVerifier() -> String {
        var random = SystemRandomNumberGenerator()   // the system's cryptographically secure generator
        return base64url(Data((0..<48).map { _ in UInt8.random(in: .min ... .max, using: &random) }))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// The callback a loopback redirect brings: `GET /callback?code=…&state=…` (RFC 8252, section 7.3).
struct LoopbackCallback: Equatable {
    var code: String?
    var state: String?
    var error: String?

    init?(request: String, path: String) {
        let line = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", let c = URLComponents(string: "http://127.0.0.1" + parts[1]), c.path == path else { return nil }
        for item in c.queryItems ?? [] {
            switch item.name {
            case "code": code = item.value
            case "state": state = item.value
            case "error": error = item.value
            default: break
            }
        }
    }
}

/// One sign-in: a listener on a free loopback port receives the redirect while the system's web sign-in sheet shows Nextendo's page.
@MainActor
final class NextendoSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var listener: NWListener?
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<String, Error>?
    private var portWaiter: CheckedContinuation<UInt16, Error>?
    private var expectedState = ""
    private var doneTitle = ""
    private let config: NextendoConfig

    init(config: NextendoConfig) { self.config = config }

    func run(state: String, doneTitle: String, authorize: (String) -> URL) async throws -> (code: String, redirect: String) {
        expectedState = state
        self.doneTitle = doneTitle
        let port = try await startListener()
        let redirect = config.redirect(port: port)
        let url = authorize(redirect)
        defer { stop() }
        let code: String = try await withCheckedThrowingContinuation { c in
            continuation = c
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, _ in
                Task { @MainActor in self?.finish(.failure(NextendoError.cancelled)) }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = true
            session = s
            if !s.start() { finish(.failure(NextendoError.cancelled)) }
        }
        return (code, redirect)
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if canImport(AppKit)
            return NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow()
            #else
            return UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
            #endif
        }
    }

    private func startListener() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(config.redirectHost), port: .any)
        guard let l = try? NWListener(using: params) else { throw NextendoError.listener }
        listener = l
        l.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.serve(connection) }
        }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            portWaiter = c
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerChanged(state) }
            }
            l.start(queue: .main)
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        guard let c = portWaiter else { return }
        switch state {
        case .ready:
            portWaiter = nil
            c.resume(returning: listener?.port?.rawValue ?? 0)
        case .failed, .cancelled:
            portWaiter = nil
            c.resume(throwing: NextendoError.listener)
        default:
            break
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            Task { @MainActor in
                guard let self else { connection.cancel(); return }
                let callback = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { LoopbackCallback(request: $0, path: self.config.redirectPath) }
                let page = "<!doctype html><meta charset=utf-8><title>Nextendo</title><body style=\"font:16px -apple-system;text-align:center;padding-top:20vh\">\(Self.escape(self.doneTitle))</body>"
                let body = Data(page.utf8)
                let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
                // another request to the port (a second tab, a scanner) is not the answer: the sign-in keeps waiting for it
                guard let callback, callback.state == self.expectedState else { return }
                if let code = callback.code {
                    self.finish(.success(code))
                } else {
                    self.finish(.failure(NextendoError.refused(callback.error ?? "no code")))
                }
            }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        session?.cancel()
        c.resume(with: result)
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        session = nil
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
