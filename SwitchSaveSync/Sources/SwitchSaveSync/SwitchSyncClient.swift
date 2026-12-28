import Darwin
import Foundation

/// Specific authentication failure reasons (CR-24: separates device ID mismatch, missing key, and mismatched key).
public enum SwitchAuthFailureReason: Equatable, Sendable {
    case deviceIDMismatch
    case missingLinkKey
    case keyMismatch
    case serverProofMismatch
}

public enum SwitchSyncError: Error, Equatable, Sendable {
    case invalidAddress(String)
    case connectionFailed(String)
    case ioFailed(String)
    case protocolError(String)
    case unauthorized(String)
    case serverAuthenticationFailed
    case gameBusy(String)
    case paused(String)
    case notFound(String)
    case hashMismatch(currentHash: String?, message: String)
    case authorizationStale(String)
    case operationCancelled(String)
    case corruptArchive(String)
    case quotaExceeded(String)
    case remoteError(code: String, message: String)

    public var authFailureReason: SwitchAuthFailureReason? {
        switch self {
        case .serverAuthenticationFailed:
            return .serverProofMismatch
        case .unauthorized(let message):
            let lower = message.lowercased()
            if lower.contains("device_id mismatch") {
                return .deviceIDMismatch
            }
            if lower.contains("not configured") {
                return .missingLinkKey
            }
            return .keyMismatch
        default:
            return nil
        }
    }

    /// Local file failures and unavailable iCloud items must not invalidate LAN presence.
    public var isTransportFailure: Bool {
        switch self {
        case .connectionFailed, .invalidAddress: return true
        case .ioFailed(let reason):
            return reason.hasPrefix("recv() failed:") || reason.hasPrefix("recv() stalled:")
                || reason.hasPrefix("send() failed:") || reason.hasPrefix("send() stalled:")
                || reason.hasPrefix("recv() poll failed:") || reason.hasPrefix("send() poll failed:")
                || reason == "Connection closed by peer." || reason.hasPrefix("Socket closed")
        default: return false
        }
    }

    public var isAuthFailure: Bool {
        authFailureReason != nil
    }
}

/// Authenticated Switch session metadata.
public struct AuthenticatedSwitchSession: Equatable, Sendable {
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var runningTitle: String
    public var generation: UInt64

    public init(deviceID: String, deviceName: String, model: String, runningTitle: String, generation: UInt64) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.runningTitle = runningTitle
        self.generation = generation
    }
}

/// LAN Switch save sync client using POSIX TCP sockets on macOS and iOS with mutual HMAC-SHA256 authentication.
public final class SwitchSyncClient {
    private var fd: Int32 = -1
    private var nextSeq: UInt32 = 1
    private var defaultTimeoutSeconds: Int = 10
    /// Consecutive idle time without write progress before treating a send as stalled. Large saves still finish while bytes keep flowing.
    package var sendStallTimeoutSeconds: TimeInterval = 18
    /// Timeout waiting for initial or final control frames during Switch pack/unpack/commit (pullSaveMeta / pullSaveDone / pushSaveReady / pushSaveOK).
    package var controlReadTimeoutSeconds: TimeInterval = 25
    /// Inter-frame and intra-frame idle timeout while streaming dataChunks. Large saves still finish while bytes keep arriving.
    package var readStallTimeoutSeconds: TimeInterval = 6
    /// Active read timeout for the current phase, switched by pullSave / pushSave between control frames and streaming data.
    private var activeReadStallTimeoutSeconds: TimeInterval?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public private(set) var session: AuthenticatedSwitchSession?

    public init() {}

    deinit {
        disconnect()
    }

    public var isConnected: Bool {
        fd >= 0
    }

    public func disconnect() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        session = nil
    }

    /// Connects to the Switch and completes mutual HMAC-SHA256 challenge-response authentication.
    @discardableResult
    public func connectAndAuthenticate(
        host: String,
        port: UInt16 = NXSyncConstants.defaultTCPPort,
        linkKey: LinkKey,
        clientName: String = "NX2Apple",
        expectedDeviceID: String? = nil,
        timeoutSeconds: Int = 10
    ) throws -> AuthenticatedSwitchSession {
        var lastError: Error?
        for attempt in 0..<4 {
            do {
                return try authenticateOnce(
                    host: host,
                    port: port,
                    linkKey: linkKey,
                    clientName: clientName,
                    expectedDeviceID: expectedDeviceID,
                    timeoutSeconds: timeoutSeconds
                )
            } catch {
                disconnect()
                lastError = error
                guard attempt < 3, Self.isTransientConnectError(error) else { throw error }
                let backoff = [0.10, 0.20, 0.35][attempt]
                Thread.sleep(forTimeInterval: backoff)
            }
        }
        throw lastError ?? SwitchSyncError.connectionFailed("Unable to connect to Switch.")
    }

    private func authenticateOnce(
        host: String,
        port: UInt16,
        linkKey: LinkKey,
        clientName: String,
        expectedDeviceID: String?,
        timeoutSeconds: Int
    ) throws -> AuthenticatedSwitchSession {
        try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
        do {
            let clientNonce = LinkAuth.randomBytes(count: 32)
            let hello = HelloPayload(clientName: clientName, clientNonce: LinkAuth.lowerHex(from: clientNonce))
            let helloSeq = allocateSeq()
            try sendJSON(type: .hello, seq: helloSeq, value: hello)

            let challenge: ChallengePayload = try receiveExpectedJSON(expectedType: .challenge, expectedSeq: helloSeq)
            guard challenge.protocol == NXSyncConstants.protocolVersion,
                  challenge.authAlg == NXSyncConstants.authAlgorithmHMACSHA256,
                  let serverNonce = LinkAuth.data(fromHex: challenge.serverNonce),
                  serverNonce.count == 32 else {
                throw SwitchSyncError.protocolError("Invalid challenge payload.")
            }
            if let expectedDeviceID, !expectedDeviceID.isEmpty,
               challenge.deviceID.caseInsensitiveCompare(expectedDeviceID) != .orderedSame {
                throw SwitchSyncError.unauthorized("Connected Switch device_id mismatch.")
            }

            let cMac = LinkAuth.clientMAC(
                linkKey: linkKey,
                clientNonce: clientNonce,
                serverNonce: serverNonce,
                deviceID: challenge.deviceID
            )
            let authSeq = allocateSeq()
            try sendJSON(type: .auth, seq: authSeq, value: AuthPayload(clientMAC: LinkAuth.lowerHex(from: cMac)))

            let authOK: AuthOKPayload = try receiveExpectedJSON(expectedType: .authOK, expectedSeq: authSeq)
            guard authOK.deviceID == challenge.deviceID,
                  LinkAuth.verifyServerMAC(
                    hexMAC: authOK.serverMAC,
                    linkKey: linkKey,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce,
                    deviceID: challenge.deviceID
                  ) else {
                throw SwitchSyncError.serverAuthenticationFailed
            }

            let authenticated = AuthenticatedSwitchSession(
                deviceID: challenge.deviceID,
                deviceName: challenge.deviceName,
                model: challenge.model,
                runningTitle: challenge.runningTitle,
                generation: authOK.generation
            )
            self.session = authenticated
            return authenticated
        } catch {
            disconnect()
            throw error
        }
    }

    /// Retries only brief transient resets/refusals right after the single-threaded Switch server closes the prior session; fails fast on sleep timeouts or unreachable hosts.
    static func isTransientConnectError(_ error: Error) -> Bool {
        switch error {
        case SwitchSyncError.connectionFailed(let message):
            return message.contains("failed: \(ECONNREFUSED)")
                || message.contains("failed: \(ECONNRESET)")
                || message.contains("failed: \(EPIPE)")
        case SwitchSyncError.ioFailed(let message):
            return message.contains("recv() failed: \(ECONNRESET)")
                || message.contains("recv() failed: \(ENOTCONN)")
                || message.contains("recv() failed: \(ECONNREFUSED)")
                || message.contains("send() failed: \(ECONNRESET)")
                || message.contains("send() failed: \(ENOTCONN)")
                || message.contains("send() failed: \(EPIPE)")
                || message.contains("Connection closed by peer.")
                || message.contains("Socket closed during send.")
        default:
            return false
        }
    }

    /// Opens an unauthenticated TCP connection (used primarily by negative tests verifying unauthorized RPC rejection).
    public func connectUnauthenticated(host: String, port: UInt16, timeoutSeconds: Int = 5) throws {
        try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
    }

    // MARK: - WarpPoint mutual pairing confirmation (short unauthenticated pairing channel)

    public static func generatePairingRequestID() -> String {
        LinkAuth.lowerHex(from: LinkAuth.randomBytes(count: 16))
    }

    public func requestPairing(
        host: String,
        port: UInt16 = NXSyncConstants.defaultTCPPort,
        clientName: String,
        clientPlatform: String,
        requestID: String = generatePairingRequestID(),
        clientPubkeyHex: String,
        timeoutSeconds: Int = 5
    ) throws -> PairRequestResponse {
        try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
        defer { disconnect() }
        let seq = allocateSeq()
        let req = PairRequestPayload(
            clientName: clientName,
            clientPlatform: clientPlatform,
            requestID: requestID,
            clientPubkeyHex: clientPubkeyHex
        )
        try sendJSON(type: .pairRequest, seq: seq, value: req)
        return try receiveExpectedJSON(expectedType: .pairRequestResp, expectedSeq: seq)
    }

    public func pollPairingStatus(
        host: String,
        port: UInt16 = NXSyncConstants.defaultTCPPort,
        requestID: String,
        timeoutSeconds: Int = 5
    ) throws -> PairStatusResponse {
        try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
        defer { disconnect() }
        let seq = allocateSeq()
        let req = PairStatusPayload(requestID: requestID)
        try sendJSON(type: .pairStatus, seq: seq, value: req)
        return try receiveExpectedJSON(expectedType: .pairStatusResp, expectedSeq: seq)
    }

    @discardableResult
    public func cancelPairing(
        host: String,
        port: UInt16 = NXSyncConstants.defaultTCPPort,
        requestID: String,
        timeoutSeconds: Int = 4
    ) throws -> PairCancelResponse {
        try openSocket(host: host, port: port, timeoutSeconds: timeoutSeconds)
        defer { disconnect() }
        let seq = allocateSeq()
        let req = PairCancelPayload(requestID: requestID)
        try sendJSON(type: .pairCancel, seq: seq, value: req)
        return try receiveExpectedJSON(expectedType: .pairCancelResp, expectedSeq: seq)
    }

    public func getInfo() throws -> DeviceInfoResponse {
        let seq = allocateSeq()
        try sendFrame(type: .getInfo, flags: [], seq: seq, payload: Data("{}".utf8))
        return try receiveExpectedJSON(expectedType: .infoResp, expectedSeq: seq)
    }

    public func querySaves(
        titleIDs: [String],
        userUID: String = "",
        includeDevice: Bool = true
    ) throws -> QuerySavesResponse {
        // Query in batches of at most 16 TitleIDs to stay under the Switch 32 KiB frame cap and avoid single-read timeouts on large libraries.
        let batchSize = 16
        try setSocketTimeout(seconds: max(defaultTimeoutSeconds, 20))
        defer { try? setSocketTimeout(seconds: defaultTimeoutSeconds) }

        if titleIDs.count <= batchSize {
            let seq = allocateSeq()
            let req = QuerySavesRequest(userUID: userUID, includeDevice: includeDevice, titleIDs: titleIDs)
            try sendJSON(type: .querySaves, seq: seq, value: req)
            return try receiveExpectedJSON(expectedType: .querySavesResp, expectedSeq: seq)
        }

        var mergedItems: [SaveStatusItem] = []
        mergedItems.reserveCapacity(titleIDs.count)
        var latestRunning = ""
        var latestGeneration: UInt64 = 0
        var latestPaused: Bool? = nil
        var offset = 0
        while offset < titleIDs.count {
            let end = min(titleIDs.count, offset + batchSize)
            let slice = Array(titleIDs[offset..<end])
            let seq = allocateSeq()
            let req = QuerySavesRequest(userUID: userUID, includeDevice: includeDevice, titleIDs: slice)
            try sendJSON(type: .querySaves, seq: seq, value: req)
            let resp: QuerySavesResponse = try receiveExpectedJSON(expectedType: .querySavesResp, expectedSeq: seq)
            latestRunning = resp.runningTitle
            latestGeneration = resp.generation
            if let p = resp.paused { latestPaused = p }
            mergedItems.append(contentsOf: resp.items)
            offset = end
        }
        return QuerySavesResponse(runningTitle: latestRunning, generation: latestGeneration, paused: latestPaused, items: mergedItems)
    }

    /// Atomically pulls a `DMSYNC1` archive to `destinationURL` and runs full `DMSYNC1` verification immediately.
    public func pullSave(
        titleID: String,
        userUID: String = "",
        includeDevice: Bool = true,
        purpose: String? = nil,
        to destinationURL: URL,
        fileManager fm: FileManager = .default
    ) throws -> (result: DMSyncArchiveResult, done: PullSaveDone) {
        let seq = allocateSeq()
        let previousReadStall = activeReadStallTimeoutSeconds
        // Use the generous control frame timeout while the single-threaded Switch scans and packs before sending pullSaveMeta.
        activeReadStallTimeoutSeconds = max(0.2, controlReadTimeoutSeconds)
        try setSocketTimeout(seconds: 60)
        defer {
            activeReadStallTimeoutSeconds = previousReadStall
            try? setSocketTimeout(seconds: defaultTimeoutSeconds)
        }
        let req = PullSaveRequest(titleID: titleID, userUID: userUID, includeDevice: includeDevice, purpose: purpose)
        try sendJSON(type: .pullSave, seq: seq, value: req)

        let meta: PullSaveMeta = try receiveExpectedJSON(expectedType: .pullSaveMeta, expectedSeq: seq)
        guard meta.archiveBytes <= DMSyncArchive.maxArchiveBytes + 1024 * 1024 else {
            throw SwitchSyncError.quotaExceeded("Switch archive exceeds quota.")
        }

        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tempURL = URL(fileURLWithPath: "\(destinationURL.path).\(getpid()).\(UUID().uuidString).part")
        defer { unlink(tempURL.path) }
        guard fm.createFile(atPath: tempURL.path, contents: nil),
              let out = try? FileHandle(forWritingTo: tempURL) else {
            throw SwitchSyncError.ioFailed("Cannot create temporary pull file.")
        }

        var received: UInt64 = 0
        var donePayload: PullSaveDone?
        do {
            while true {
                // Keep the tight 6s stall timeout while streaming dataChunks, then switch back to 25s when waiting for pullSaveDone.
                activeReadStallTimeoutSeconds = (received < meta.archiveBytes)
                    ? max(0.2, readStallTimeoutSeconds)
                    : max(0.2, controlReadTimeoutSeconds)
                let (hdr, payload) = try receiveFrame()
                if hdr.type == .error {
                    throw decodeErrorPayload(payload)
                }
                guard hdr.seq == seq else {
                    throw SwitchSyncError.protocolError("Sequence mismatch during pull.")
                }
                if hdr.type == .dataChunk {
                    received += UInt64(payload.count)
                    guard received <= meta.archiveBytes else {
                        throw SwitchSyncError.quotaExceeded("Received more bytes than archive_bytes.")
                    }
                    if !payload.isEmpty {
                        try out.write(contentsOf: payload)
                    }
                } else if hdr.type == .pullSaveDone {
                    donePayload = try decoder.decode(PullSaveDone.self, from: payload)
                    break
                } else {
                    throw SwitchSyncError.protocolError("Unexpected frame \(hdr.type) during pull.")
                }
            }
            try out.synchronize()
            try out.close()
        } catch {
            try? out.close()
            throw error
        }

        guard let done = donePayload, received == meta.archiveBytes, done.archiveBytes == meta.archiveBytes else {
            throw SwitchSyncError.corruptArchive("Pull byte count mismatch.")
        }

        guard let verified = DMSyncArchive.readArchive(at: tempURL, into: nil, fileManager: fm),
              let verifiedHash = verified.snapshot.hash,
              !verifiedHash.isEmpty,
              verifiedHash == done.hash,
              verifiedHash == meta.hash else {
            throw SwitchSyncError.corruptArchive("Pulled DMSYNC1 failed verification.")
        }

        if let packedTitle = verified.snapshot.titleID,
           !packedTitle.isEmpty,
           packedTitle.caseInsensitiveCompare(titleID) != .orderedSame {
            throw SwitchSyncError.corruptArchive("Pulled archive TitleID mismatch.")
        }

        if rename(tempURL.path, destinationURL.path) != 0 {
            throw SwitchSyncError.ioFailed("Atomic rename of pulled archive failed.")
        }
        return (verified, done)
    }

    /// Atomic push with `expectedHash` CAS verification and chunked streaming.
    public func pushSave(
        archiveURL: URL,
        titleID: String,
        userUID: String = "",
        expectedHash: String,
        includeDevice: Bool = true
    ) throws -> PushSaveOK {
        guard let verified = DMSyncArchive.readArchive(at: archiveURL, into: nil),
              let archiveHash = verified.snapshot.hash else {
            throw SwitchSyncError.corruptArchive("Local archive is invalid or empty.")
        }
        if let packedTitle = verified.snapshot.titleID,
           !packedTitle.isEmpty,
           packedTitle.caseInsensitiveCompare(titleID) != .orderedSame {
            throw SwitchSyncError.corruptArchive("Local archive TitleID does not match target.")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: archiveURL.path)
        guard let archiveBytes = (attrs[.size] as? NSNumber)?.uint64Value, archiveBytes > 0 else {
            throw SwitchSyncError.ioFailed("Cannot read archive size.")
        }

        let seq = allocateSeq()
        let previousReadStall = activeReadStallTimeoutSeconds
        // Use the generous control frame timeout for both pushSaveReady (expected_hash scan) and pushSaveOK (unpack and commit).
        activeReadStallTimeoutSeconds = max(0.2, controlReadTimeoutSeconds)
        try setSocketTimeout(seconds: 60)
        defer {
            activeReadStallTimeoutSeconds = previousReadStall
            try? setSocketTimeout(seconds: defaultTimeoutSeconds)
        }
        let begin = PushSaveBegin(
            titleID: titleID,
            userUID: userUID,
            includeDevice: includeDevice,
            expectedHash: expectedHash,
            archiveHash: archiveHash,
            archiveBytes: archiveBytes
        )
        try sendJSON(type: .pushSaveBegin, seq: seq, value: begin)
        let ready: PushSaveReady = try receiveExpectedJSON(expectedType: .pushSaveReady, expectedSeq: seq)
        let chunkLen = Int(max(4096, min(UInt32(NXSyncConstants.maxFramePayload), ready.chunkSize)))

        guard let handle = try? FileHandle(forReadingFrom: archiveURL) else {
            throw SwitchSyncError.ioFailed("Cannot open local archive for push.")
        }
        defer { try? handle.close() }

        var sent: UInt64 = 0
        while sent < archiveBytes {
            let want = Int(min(UInt64(chunkLen), archiveBytes - sent))
            guard let chunk = try? handle.read(upToCount: want), !chunk.isEmpty else {
                throw SwitchSyncError.ioFailed("Unexpected EOF reading local archive.")
            }
            sent += UInt64(chunk.count)
            let flags: NXSyncFrameFlags = (sent >= archiveBytes) ? .endOfStream : []
            try sendFrame(type: .dataChunk, flags: flags, seq: seq, payload: chunk)
        }

        let commit = PushSaveCommit(
            archiveHash: archiveHash,
            archiveBytes: archiveBytes,
            canonicalHash: verified.canonicalNativeHash
        )
        try sendJSON(type: .pushSaveCommit, seq: seq, value: commit)
        return try receiveExpectedJSON(expectedType: .pushSaveOK, expectedSeq: seq)
    }

    // MARK: - Low-level socket and frame I/O

    private func allocateSeq() -> UInt32 {
        let current = nextSeq
        nextSeq &+= 1
        if nextSeq == 0 { nextSeq = 1 }
        return current
    }

    private func openSocket(host: String, port: UInt16, timeoutSeconds: Int) throws {
        disconnect()
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw SwitchSyncError.invalidAddress(host)
        }

        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw SwitchSyncError.connectionFailed("socket() failed: \(errno)")
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // Avoid a delayed ACK between the small request header and its JSON body.
        _ = Darwin.setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        self.defaultTimeoutSeconds = max(1, timeoutSeconds)

        // Use non-blocking connect + poll for a bounded 4s connection timeout instead of blocking 75s when the Switch is asleep.
        let origFlags = Darwin.fcntl(sock, F_GETFL, 0)
        guard origFlags >= 0, Darwin.fcntl(sock, F_SETFL, origFlags | O_NONBLOCK) == 0 else {
            Darwin.close(sock)
            throw SwitchSyncError.connectionFailed("Cannot set nonblocking connect.")
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            let err = errno
            if err == EINPROGRESS {
                let connectTimeoutMS = Int32(min(max(1, timeoutSeconds), 4) * 1000)
                let deadline = ProcessInfo.processInfo.systemUptime + Double(connectTimeoutMS) / 1000
                while true {
                    let remainingMS = Int32(max(1, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000.0)))
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let prc = Darwin.poll(&pfd, 1, remainingMS)
                    if prc < 0 {
                        if errno == EINTR && (deadline - ProcessInfo.processInfo.systemUptime) > 0 { continue }
                        let pollErr = errno
                        Darwin.close(sock)
                        throw SwitchSyncError.connectionFailed("connect(\(host):\(port)) poll failed: \(pollErr)")
                    }
                    if prc == 0 {
                        Darwin.close(sock)
                        throw SwitchSyncError.connectionFailed("connect(\(host):\(port)) timed out: \(ETIMEDOUT)")
                    }
                    var soErr: Int32 = 0
                    var soLen = socklen_t(MemoryLayout<Int32>.size)
                    if Darwin.getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 {
                        let getErr = errno
                        Darwin.close(sock)
                        throw SwitchSyncError.connectionFailed("connect(\(host):\(port)) getsockopt failed: \(getErr)")
                    }
                    if soErr != 0 {
                        Darwin.close(sock)
                        throw SwitchSyncError.connectionFailed("connect(\(host):\(port)) failed: \(soErr)")
                    }
                    break
                }
            } else {
                Darwin.close(sock)
                throw SwitchSyncError.connectionFailed("connect(\(host):\(port)) failed: \(err)")
            }
        }

        guard Darwin.fcntl(sock, F_SETFL, origFlags) == 0 else {
            Darwin.close(sock)
            throw SwitchSyncError.connectionFailed("Cannot restore socket flags.")
        }
        var tv = timeval(tv_sec: self.defaultTimeoutSeconds, tv_usec: 0)
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        self.fd = sock
    }

    private func setSocketTimeout(seconds: Int) throws {
        guard fd >= 0 else { return }
        var tv = timeval(tv_sec: max(1, seconds), tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func sendJSON<T: Encodable>(type: NXSyncMessageType, seq: UInt32, value: T) throws {
        let data = try encoder.encode(value)
        try sendFrame(type: type, flags: [], seq: seq, payload: data)
    }

    private func sendFrame(type: NXSyncMessageType, flags: NXSyncFrameFlags, seq: UInt32, payload: Data) throws {
        guard fd >= 0 else { throw SwitchSyncError.ioFailed("Socket closed.") }
        guard payload.count <= Int(NXSyncConstants.maxFramePayload) else {
            throw SwitchSyncError.protocolError("Payload exceeds max frame size.")
        }
        let header = NXSyncFrameHeader(
            type: type,
            flags: flags,
            seq: seq,
            payloadLength: UInt32(payload.count)
        )
        var frame = header.encode()
        if payload.count <= 4096 {
            frame.append(payload)
            try writeAll(frame)
        } else {
            try writeAll(frame)
            try writeAll(payload)
        }
    }

    private func receiveExpectedJSON<T: Decodable>(expectedType: NXSyncMessageType, expectedSeq: UInt32) throws -> T {
        let (hdr, payload) = try receiveFrame()
        if hdr.type == .error {
            throw decodeErrorPayload(payload)
        }
        guard hdr.type == expectedType, hdr.seq == expectedSeq else {
            throw SwitchSyncError.protocolError("Expected \(expectedType) seq=\(expectedSeq), got \(hdr.type) seq=\(hdr.seq)")
        }
        do {
            return try decoder.decode(T.self, from: payload)
        } catch {
            throw SwitchSyncError.protocolError("JSON decode failed for \(expectedType): \(error)")
        }
    }

    private func receiveFrame() throws -> (NXSyncFrameHeader, Data) {
        let rawHdr = try readExact(NXSyncConstants.frameHeaderBytes)
        guard let hdr = NXSyncFrameHeader.decode(rawHdr) else {
            throw SwitchSyncError.protocolError("Invalid NXS1 frame header.")
        }
        let payload = hdr.payloadLength > 0 ? try readExact(Int(hdr.payloadLength)) : Data()
        return (hdr, payload)
    }

    private func decodeErrorPayload(_ payload: Data) -> SwitchSyncError {
        guard let err = try? decoder.decode(ErrorPayload.self, from: payload) else {
            return .protocolError("Malformed error payload.")
        }
        switch err.code {
        case "ERR_UNAUTHORIZED": return .unauthorized(err.message)
        case "ERR_GAME_BUSY": return .gameBusy(err.message)
        case "ERR_PAUSED": return .paused(err.message)
        case "ERR_NOT_FOUND": return .notFound(err.message)
        case "ERR_HASH_MISMATCH": return .hashMismatch(currentHash: err.currentHash, message: err.message)
        case "ERR_CORRUPT_ARCHIVE": return .corruptArchive(err.message)
        case "ERR_QUOTA_EXCEEDED": return .quotaExceeded(err.message)
        case "ERR_PROTOCOL": return .protocolError(err.message)
        case "ERR_PARTIAL_COMMIT": return .remoteError(code: "ERR_PARTIAL_COMMIT", message: err.message)
        default: return .remoteError(code: err.code, message: err.message)
        }
    }

    private func writeAll(_ data: Data) throws {
        var offset = 0
        let origFlags = Darwin.fcntl(fd, F_GETFL, 0)
        guard origFlags >= 0, Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) == 0 else {
            throw SwitchSyncError.ioFailed("Cannot set nonblocking send.")
        }
        defer {
            if fd >= 0 {
                _ = Darwin.fcntl(fd, F_SETFL, origFlags)
            }
        }
        var lastProgress = ProcessInfo.processInfo.systemUptime
        let stall = max(0.2, sendStallTimeoutSeconds)
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastProgress >= stall {
                    disconnect()
                    throw SwitchSyncError.ioFailed("send() stalled: no progress for \(Int(stall.rounded()))s")
                }
                let remainMs = Int32(max(1, Int(((stall - (now - lastProgress)) * 1000).rounded(.up))))
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let prc = Darwin.poll(&pfd, 1, min(remainMs, 250))
                if prc < 0 {
                    if errno == EINTR { continue }
                    throw SwitchSyncError.ioFailed("send() poll failed: \(errno)")
                }
                if prc == 0 { continue }
                let n = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    throw SwitchSyncError.ioFailed("send() failed: \(errno)")
                }
                if n == 0 {
                    throw SwitchSyncError.ioFailed("Socket closed during send.")
                }
                offset += n
                lastProgress = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// Injects a connected socket in tests to exercise stalled-send timeouts.
    package func attachConnectedSocketForTesting(_ sock: Int32) {
        disconnect()
        fd = sock
    }

    package func writeAllForTesting(_ data: Data) throws {
        try writeAll(data)
    }

    package func setActiveReadStallTimeoutForTesting(_ seconds: TimeInterval?) {
        activeReadStallTimeoutSeconds = seconds
    }

    package func readExactForTesting(_ count: Int) throws -> Data {
        try readExact(count)
    }

    private func readExact(_ count: Int) throws -> Data {
        var buf = Data(count: count)
        var offset = 0
        let stall = activeReadStallTimeoutSeconds.map { max(0.2, $0) }
        var origFlags: Int32 = -1
        if stall != nil {
            origFlags = Darwin.fcntl(fd, F_GETFL, 0)
            guard origFlags >= 0, Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) == 0 else {
                throw SwitchSyncError.ioFailed("Cannot set nonblocking recv.")
            }
        }
        defer {
            if stall != nil, fd >= 0, origFlags >= 0 {
                _ = Darwin.fcntl(fd, F_SETFL, origFlags)
            }
        }
        var lastProgress = ProcessInfo.processInfo.systemUptime
        try buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < count {
                if let stall {
                    let now = ProcessInfo.processInfo.systemUptime
                    let elapsed = now - lastProgress
                    if elapsed >= stall {
                        disconnect()
                        throw SwitchSyncError.ioFailed("recv() stalled: no progress for \(Int(stall.rounded()))s")
                    }
                    let remainMs = Int32(max(1, Int(((stall - elapsed) * 1000).rounded(.up))))
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let prc = Darwin.poll(&pfd, 1, min(remainMs, 250))
                    if prc < 0 {
                        if errno == EINTR { continue }
                        throw SwitchSyncError.ioFailed("recv() poll failed: \(errno)")
                    }
                    if prc == 0 { continue }
                }
                let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    if stall != nil && (errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                    throw SwitchSyncError.ioFailed("recv() failed: \(errno)")
                }
                if n == 0 {
                    throw SwitchSyncError.ioFailed("Connection closed by peer.")
                }
                offset += n
                lastProgress = ProcessInfo.processInfo.systemUptime
            }
        }
        return buf
    }
}

/// Serializes all local TCP sessions per Switch `deviceID` (the sysmodule accepts only one connection at a time):
/// Prevents `refreshTitle` and background auto-sync from colliding on TCP 45872 and causing `ECONNRESET` or online/offline flapping.
public enum SwitchDeviceSessionGate {
    private final class LockTable: @unchecked Sendable {
        private let mapLock = NSLock()
        private var deviceLocks: [String: NSLock] = [:]

        func lock(for deviceID: String) -> NSLock {
            let key = deviceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            mapLock.lock()
            defer { mapLock.unlock() }
            if let existing = deviceLocks[key] {
                return existing
            }
            let created = NSLock()
            deviceLocks[key] = created
            return created
        }
    }

    private static let table = LockTable()

    public static func withLock<T>(deviceID: String, cooldownSeconds: TimeInterval = 0.025, _ body: () throws -> T) rethrows -> T {
        let devLock = table.lock(for: deviceID)
        devLock.lock()
        defer {
            if cooldownSeconds > 0 {
                Thread.sleep(forTimeInterval: cooldownSeconds)
            }
            devLock.unlock()
        }
        return try body()
    }
}
