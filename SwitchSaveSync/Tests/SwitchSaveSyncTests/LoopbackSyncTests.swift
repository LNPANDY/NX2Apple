import Darwin
import Foundation
import XCTest
@testable import SwitchSaveSync

/// Local loopback mock Switch server implementing the full `NXSYNC1` UDP/TCP protocol for end-to-end tests.
final class MockSwitchServer: @unchecked Sendable {
    let deviceID: String
    let deviceName: String
    let model: String
    let linkKey: LinkKey
    let savesRoot: URL

    private let lock = NSLock()
    var runningTitle: String = ""
    var paused: Bool = false
    var generation: UInt64 = 1
    var users: [SwitchUser] = [SwitchUser(index: 0, uid: "0123456789abcdef0123456789abcdef", name: "Klaus")]
    var onBeforePullDone: (@Sendable () -> Void)?
    var onBeforePullPack: (@Sendable () -> Void)?
    var onAfterQuery: (@Sendable () -> Void)?
    var pullCount = 0
    var onBeforePushBegin: (@Sendable () -> Void)?
    var overridePushResultHash: String?
    var dropNextPushAck: Bool = false

    private var udpFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private(set) var udpPort: UInt16 = 0
    private(set) var tcpPort: UInt16 = 0
    private var stopFlag = false
    private var thread: Thread?

    init(deviceID: String, deviceName: String, model: String, linkKey: LinkKey, savesRoot: URL) throws {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.linkKey = linkKey
        self.savesRoot = savesRoot
        try FileManager.default.createDirectory(at: savesRoot, withIntermediateDirectories: true)
        try startSockets()
    }

    deinit {
        stop()
    }

    func saveFolder(for titleID: String) -> URL {
        savesRoot.appendingPathComponent(titleID.uppercased(), isDirectory: true)
            .appendingPathComponent("save", isDirectory: true)
    }

    func start() {
        let t = Thread { [weak self] in
            self?.runLoop()
        }
        t.start()
        self.thread = t
    }

    func stop() {
        lock.lock()
        stopFlag = true
        let u = udpFD
        let t = tcpFD
        udpFD = -1
        tcpFD = -1
        lock.unlock()
        if u >= 0 { Darwin.close(u) }
        if t >= 0 { Darwin.close(t) }
    }

    private func startSockets() throws {
        // 1. Bind a random local loopback UDP port
        let ufd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard ufd >= 0 else { throw NSError(domain: "MockSwitch", code: 1) }
        var uaddr = sockaddr_in()
        uaddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        uaddr.sin_family = sa_family_t(AF_INET)
        uaddr.sin_port = 0
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &uaddr.sin_addr) }
        guard withUnsafePointer(to: &uaddr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(ufd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }) else {
            Darwin.close(ufd)
            throw NSError(domain: "MockSwitch", code: 2)
        }
        var ulen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &uaddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(ufd, $0, &ulen)
            }
        }
        self.udpFD = ufd
        self.udpPort = UInt16(bigEndian: uaddr.sin_port)

        // 2. Bind a random local loopback TCP port
        let tfd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard tfd >= 0 else { throw NSError(domain: "MockSwitch", code: 3) }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(tfd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var taddr = sockaddr_in()
        taddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        taddr.sin_family = sa_family_t(AF_INET)
        taddr.sin_port = 0
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &taddr.sin_addr) }
        guard withUnsafePointer(to: &taddr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(tfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }), Darwin.listen(tfd, 4) == 0 else {
            Darwin.close(tfd)
            throw NSError(domain: "MockSwitch", code: 4)
        }
        var tlen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &taddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(tfd, $0, &tlen)
            }
        }
        self.tcpFD = tfd
        self.tcpPort = UInt16(bigEndian: taddr.sin_port)
    }

    private func runLoop() {
        while true {
            lock.lock()
            let shouldStop = stopFlag
            let ufd = udpFD
            let tfd = tcpFD
            lock.unlock()
            if shouldStop || ufd < 0 || tfd < 0 { break }

            var pfds = [
                pollfd(fd: ufd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: tfd, events: Int16(POLLIN), revents: 0),
            ]
            let rc = Darwin.poll(&pfds, 2, 50)
            if rc <= 0 { continue }

            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                handleUDP(fd: ufd)
            }
            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                var caddr = sockaddr_in()
                var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &caddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(tfd, $0, &clen)
                    }
                }
                if cfd >= 0 {
                    handleClient(fd: cfd)
                    Darwin.close(cfd)
                }
            }
        }
    }

    private func handleUDP(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 512)
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, base, raw.count, 0, $0, &fromLen)
                }
            }
        }
        guard n > 0 else { return }
        let data = Data(buf.prefix(Int(n)))
        guard let probe = try? JSONDecoder().decode(DiscoveryProbe.self, from: data),
              probe.magic == NXSyncConstants.probeMagic else {
            return
        }
        lock.lock()
        let rt = runningTitle
        let gen = generation
        let p = paused
        lock.unlock()

        let beacon = DiscoveryBeacon(
            tcpPort: tcpPort,
            deviceID: deviceID,
            deviceName: deviceName,
            model: model,
            runningTitle: rt,
            generation: gen,
            paused: p,
            probeNonce: probe.probeNonce
        )
        guard let resp = try? JSONEncoder().encode(beacon) else { return }
        resp.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = Darwin.sendto(fd, base, raw.count, 0, $0, fromLen)
                }
            }
        }
    }

    private func handleClient(fd: Int32) {
        let enc = JSONEncoder()
        let dec = JSONDecoder()
        var authenticated = false
        var challengeIssued = false
        var clientNonce = Data()
        var serverNonce = Data()

        var pushTitleID: String?
        var pushExpectedHash = ""
        var pushArchiveHash = ""
        var pushExpectedBytes: UInt64 = 0
        var pushData = Data()

        func sendFrame(_ type: NXSyncMessageType, flags: NXSyncFrameFlags = [], seq: UInt32, payload: Data) -> Bool {
            let hdr = NXSyncFrameHeader(type: type, flags: flags, seq: seq, payloadLength: UInt32(payload.count)).encode()
            return writeAll(fd: fd, data: hdr) && (payload.isEmpty || writeAll(fd: fd, data: payload))
        }

        func sendJSON<T: Encodable>(_ type: NXSyncMessageType, seq: UInt32, value: T) -> Bool {
            guard let d = try? enc.encode(value) else { return false }
            return sendFrame(type, seq: seq, payload: d)
        }

        func sendErr(seq: UInt32, code: String, msg: String, currentHash: String? = nil) {
            _ = sendJSON(.error, seq: seq, value: ErrorPayload(code: code, message: msg, currentHash: currentHash))
        }

        while true {
            guard let rawHdr = readExact(fd: fd, count: NXSyncConstants.frameHeaderBytes),
                  let hdr = NXSyncFrameHeader.decode(rawHdr) else {
                break
            }
            let payload: Data
            if hdr.payloadLength > 0 {
                guard let p = readExact(fd: fd, count: Int(hdr.payloadLength)) else { break }
                payload = p
            } else {
                payload = Data()
            }

            if !authenticated {
                if hdr.type == .hello && !challengeIssued {
                    guard let hello = try? dec.decode(HelloPayload.self, from: payload),
                          let cnonce = LinkAuth.data(fromHex: hello.clientNonce),
                          cnonce.count == 32 else {
                        sendErr(seq: hdr.seq, code: "ERR_PROTOCOL", msg: "Bad hello")
                        break
                    }
                    clientNonce = cnonce
                    serverNonce = LinkAuth.randomBytes(count: 32)
                    challengeIssued = true
                    lock.lock()
                    let rt = runningTitle
                    let gen = generation
                    lock.unlock()
                    let challenge = ChallengePayload(
                        serverNonce: LinkAuth.lowerHex(from: serverNonce),
                        deviceID: deviceID,
                        deviceName: deviceName,
                        model: model,
                        runningTitle: rt,
                        generation: gen
                    )
                    if !sendJSON(.challenge, seq: hdr.seq, value: challenge) { break }
                    continue
                }
                if hdr.type == .auth && challengeIssued {
                    guard let auth = try? dec.decode(AuthPayload.self, from: payload),
                          LinkAuth.verifyClientMAC(
                            hexMAC: auth.clientMAC,
                            linkKey: linkKey,
                            clientNonce: clientNonce,
                            serverNonce: serverNonce,
                            deviceID: deviceID
                          ) else {
                        sendErr(seq: hdr.seq, code: "ERR_UNAUTHORIZED", msg: "HMAC mismatch")
                        break
                    }
                    authenticated = true
                    lock.lock()
                    let gen = generation
                    lock.unlock()
                    let smac = LinkAuth.serverMAC(
                        linkKey: linkKey,
                        serverNonce: serverNonce,
                        clientNonce: clientNonce,
                        deviceID: deviceID
                    )
                    let ok = AuthOKPayload(serverMAC: LinkAuth.lowerHex(from: smac), deviceID: deviceID, generation: gen)
                    if !sendJSON(.authOK, seq: hdr.seq, value: ok) { break }
                    continue
                }
                sendErr(seq: hdr.seq, code: "ERR_UNAUTHORIZED", msg: "Auth required")
                break
            }

            lock.lock()
            let rt = runningTitle
            let gen = generation
            let isPaused = paused
            lock.unlock()

            switch hdr.type {
            case .getInfo:
                lock.lock()
                let curUsers = users
                lock.unlock()
                let info = DeviceInfoResponse(
                    deviceID: deviceID,
                    deviceName: deviceName,
                    model: model,
                    runningTitle: rt,
                    generation: gen,
                    paused: isPaused,
                    users: curUsers
                )
                if !sendJSON(.infoResp, seq: hdr.seq, value: info) { return }

            case .querySaves:
                guard let req = try? dec.decode(QuerySavesRequest.self, from: payload) else {
                    sendErr(seq: hdr.seq, code: "ERR_PROTOCOL", msg: "Bad query")
                    continue
                }
                var items: [SaveStatusItem] = []
                for tid in req.titleIDs {
                    if !rt.isEmpty {
                        items.append(SaveStatusItem(titleID: tid, exists: false, busy: true, hash: "", saved: 0, size: 0, files: 0))
                        continue
                    }
                    let saveURL = saveFolder(for: tid)
                    let scanned = DMSyncArchive.scanLocal(save: saveURL, includeDevice: req.includeDevice)
                    items.append(SaveStatusItem(
                        titleID: tid,
                        // M-1: Strictly match switch_save.cpp line 565: res.exists = (meta.files > 0)
                        exists: (scanned?.files ?? 0) > 0,
                        busy: false,
                        hash: scanned?.snapshot.hash ?? "",
                        saved: Int64(scanned?.snapshot.saved?.timeIntervalSince1970 ?? 0),
                        size: scanned?.bytes ?? 0,
                        files: UInt32(scanned?.files ?? 0),
                        hasDeviceSave: FileManager.default.fileExists(atPath: saveURL.path + "_device"),
                        hasSizeRecord: scanned?.hasSizeRecord ?? false
                    ))
                }
                if !sendJSON(.querySavesResp, seq: hdr.seq, value: QuerySavesResponse(runningTitle: rt, generation: gen, items: items)) {
                    return
                }
                let queryHook: (@Sendable () -> Void)? = {
                    lock.lock()
                    defer { lock.unlock() }
                    let h = onAfterQuery
                    onAfterQuery = nil
                    return h
                }()
                queryHook?()

            case .pullSave:
                if isPaused {
                    sendErr(seq: hdr.seq, code: "ERR_PAUSED", msg: "Paused")
                    continue
                }
                if !rt.isEmpty {
                    sendErr(seq: hdr.seq, code: "ERR_GAME_BUSY", msg: "Game running")
                    continue
                }
                guard let req = try? dec.decode(PullSaveRequest.self, from: payload) else {
                    sendErr(seq: hdr.seq, code: "ERR_PROTOCOL", msg: "Bad pull")
                    continue
                }
                let packHook: (@Sendable () -> Void)? = {
                    lock.lock()
                    defer { lock.unlock() }
                    let h = onBeforePullPack
                    onBeforePullPack = nil
                    return h
                }()
                packHook?()
                lock.lock()
                pullCount += 1
                lock.unlock()
                let tmp = savesRoot.appendingPathComponent("pull-\(UUID().uuidString).dmsync")
                defer { try? FileManager.default.removeItem(at: tmp) }
                guard let packed = DMSyncArchive.packSave(
                    save: saveFolder(for: req.titleID),
                    titleID: req.titleID,
                    device: deviceName,
                    to: tmp,
                    includeDevice: req.includeDevice
                ), let hash = packed.snapshot.hash, let raw = try? Data(contentsOf: tmp) else {
                    sendErr(seq: hdr.seq, code: "ERR_NOT_FOUND", msg: "No save")
                    continue
                }
                let meta = PullSaveMeta(
                    titleID: req.titleID,
                    hash: hash,
                    saved: Int64(packed.snapshot.saved?.timeIntervalSince1970 ?? 0),
                    files: UInt32(packed.files),
                    archiveBytes: UInt64(raw.count)
                )
                if !sendJSON(.pullSaveMeta, seq: hdr.seq, value: meta) { return }
                var offset = 0
                while offset < raw.count {
                    let end = min(raw.count, offset + 1024)
                    let flags: NXSyncFrameFlags = (end == raw.count) ? .endOfStream : []
                    if !sendFrame(.dataChunk, flags: flags, seq: hdr.seq, payload: raw.subdata(in: offset..<end)) { return }
                    offset = end
                }
                let hook: (@Sendable () -> Void)? = {
                    lock.lock()
                    defer { lock.unlock() }
                    let h = onBeforePullDone
                    onBeforePullDone = nil
                    return h
                }()
                hook?()
                let done = PullSaveDone(hash: hash, archiveBytes: UInt64(raw.count), generation: gen)
                if !sendJSON(.pullSaveDone, seq: hdr.seq, value: done) { return }

            case .pushSaveBegin:
                if isPaused {
                    sendErr(seq: hdr.seq, code: "ERR_PAUSED", msg: "Paused")
                    continue
                }
                if !rt.isEmpty {
                    sendErr(seq: hdr.seq, code: "ERR_GAME_BUSY", msg: "Game running")
                    continue
                }
                guard let req = try? dec.decode(PushSaveBegin.self, from: payload) else {
                    sendErr(seq: hdr.seq, code: "ERR_PROTOCOL", msg: "Bad push begin")
                    continue
                }
                let curHash = DMSyncArchive.scanLocal(save: saveFolder(for: req.titleID), includeDevice: req.includeDevice)?.snapshot.hash ?? ""
                if curHash != req.expectedHash {
                    sendErr(seq: hdr.seq, code: "ERR_HASH_MISMATCH", msg: "CAS mismatch", currentHash: curHash)
                    continue
                }
                pushTitleID = req.titleID
                pushExpectedHash = req.expectedHash
                pushArchiveHash = req.archiveHash
                pushExpectedBytes = req.archiveBytes
                pushData = Data()
                if !sendJSON(.pushSaveReady, seq: hdr.seq, value: PushSaveReady(chunkSize: 4096)) { return }

            case .dataChunk:
                pushData.append(payload)

            case .pushSaveCommit:
                guard let tid = pushTitleID, UInt64(pushData.count) == pushExpectedBytes else {
                    sendErr(seq: hdr.seq, code: "ERR_CORRUPT_ARCHIVE", msg: "Incomplete push")
                    continue
                }
                pushTitleID = nil
                let tmp = savesRoot.appendingPathComponent("push-\(UUID().uuidString).dmsync")
                defer { try? FileManager.default.removeItem(at: tmp) }
                try? pushData.write(to: tmp)
                let curHash = DMSyncArchive.scanLocal(save: saveFolder(for: tid))?.snapshot.hash ?? ""
                if curHash != pushExpectedHash {
                    sendErr(seq: hdr.seq, code: "ERR_HASH_MISMATCH", msg: "CAS changed before commit", currentHash: curHash)
                    continue
                }
                let container = savesRoot.appendingPathComponent(tid, isDirectory: true)
                try? FileManager.default.removeItem(at: container)
                guard let unpacked = DMSyncArchive.readArchive(at: tmp, into: container),
                      let hash = unpacked.snapshot.hash,
                      hash == pushArchiveHash else {
                    sendErr(seq: hdr.seq, code: "ERR_CORRUPT_ARCHIVE", msg: "Corrupt archive")
                    continue
                }
                // Mimic real Switch HOS: rename entries with org.d2rmobile.guest-name to native names and strip the macOS xattr
                func flattenGuestNames(in dir: URL) {
                    guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
                    for item in items {
                        var isDir: ObjCBool = false
                        let exists = FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir)
                        guard exists else { continue }
                        if isDir.boolValue { flattenGuestNames(in: item) }
                        var gbuf = [UInt8](repeating: 0, count: 1024)
                        let gl = getxattr(item.path, "org.d2rmobile.guest-name", &gbuf, gbuf.count, 0, XATTR_NOFOLLOW)
                        if gl > 0, let realName = String(bytes: gbuf.prefix(gl), encoding: .utf8) {
                            removexattr(item.path, "org.d2rmobile.guest-name", XATTR_NOFOLLOW)
                            let dst = item.deletingLastPathComponent().appendingPathComponent(realName)
                            try? FileManager.default.moveItem(at: item, to: dst)
                        }
                    }
                }
                flattenGuestNames(in: container)
                let rescannedHash = DMSyncArchive.scanLocal(save: saveFolder(for: tid))?.snapshot.hash ?? hash
                lock.lock()
                generation += 1
                let newGen = generation
                let shouldDropAck = dropNextPushAck
                dropNextPushAck = false
                let overrideHash = overridePushResultHash
                overridePushResultHash = nil
                lock.unlock()
                if shouldDropAck { return }
                if !sendJSON(.pushSaveOK, seq: hdr.seq, value: PushSaveOK(hash: overrideHash ?? rescannedHash, generation: newGen)) { return }

            default:
                sendErr(seq: hdr.seq, code: "ERR_PROTOCOL", msg: "Unsupported")
            }
        }
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            while offset < data.count {
                let n = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while offset < count {
                let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        return ok ? Data(buf) : nil
    }
}

final class LoopbackSyncTests: XCTestCase {
    private var root: URL!
    private var server: MockSwitchServer!
    private let titleID = "0100ABCDEF000000"
    private let deviceID = "deadbeef01234567"
    private var linkKey: LinkKey!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("switch-loopback-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        linkKey = LinkKey.generateRandom()
        server = try MockSwitchServer(
            deviceID: deviceID,
            deviceName: "Test Switch OLED",
            model: "Switch OLED",
            linkKey: linkKey,
            savesRoot: root.appendingPathComponent("mock-switch", isDirectory: true)
        )
        server.start()
    }

    override func tearDownWithError() throws {
        server?.stop()
        try? FileManager.default.removeItem(at: root)
    }

    func testEndToEndDiscoveryAuthPullPushConflictAndBusyGuards() throws {
        let fm = FileManager.default

        // 1. Active unicast UDP probe discovery (simulating iOS Personal Hotspot probing)
        let discovered = LanDiscovery.discover(
            udpPort: server.udpPort,
            probeHosts: ["127.0.0.1"],
            sendBroadcastProbe: false,
            bindListenPort: false,
            timeout: 0.5
        )
        XCTAssertEqual(discovered.count, 1)
        let found = try XCTUnwrap(discovered.first)
        XCTAssertEqual(found.deviceID, deviceID)
        XCTAssertEqual(found.tcpPort, server.tcpPort)
        XCTAssertEqual(found.model, "Switch OLED")
        XCTAssertNotNil(found.probeNonce)

        // 2. Reject wrong key and unauthenticated requests
        let badClient = SwitchSyncClient()
        XCTAssertThrowsError(
            try badClient.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: LinkKey.generateRandom())
        ) { error in
            guard case SwitchSyncError.unauthorized = error else {
                return XCTFail("Expected unauthorized, got \(error)")
            }
        }
        let unauthClient = SwitchSyncClient()
        try unauthClient.connectUnauthenticated(host: "127.0.0.1", port: server.tcpPort)
        XCTAssertThrowsError(try unauthClient.getInfo()) { error in
            guard case SwitchSyncError.unauthorized = error else {
                return XCTFail("Expected unauthorized for unauthenticated getInfo, got \(error)")
            }
        }
        unauthClient.disconnect()

        // 3. Prepare a save with .size records on the Switch
        let switchSave = server.saveFolder(for: titleID)
        try fm.createDirectory(at: switchSave, withIntermediateDirectories: true)
        try Data("switch-v1".utf8).write(to: switchSave.appendingPathComponent("slot0.sav"))
        try Data("33554432 4194304\n".utf8).write(to: URL(fileURLWithPath: switchSave.path + ".size"))
        let expectedV1Hash = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)

        // 4. Authenticated GET_INFO + Coordinator pull into isolated relay and publish single-file iCloud save.dmsync
        let client = SwitchSyncClient()
        let session = try client.connectAndAuthenticate(host: found.host, port: found.tcpPort, linkKey: linkKey)
        XCTAssertEqual(session.deviceID, deviceID)
        let info = try client.getInfo()
        XCTAssertEqual(info.users.count, 1)
        XCTAssertEqual(info.users[0].name, "Klaus")

        let registry = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("registry", isDirectory: true))
        try registry.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID,
            deviceName: found.deviceName,
            model: found.model,
            linkKeyHex: linkKey.hexString,
            lastHost: found.host,
            lastPort: found.tcpPort
        ))
        let cloudFolder = root.appendingPathComponent("iCloudSaves", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)

        let pullOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder
        )
        XCTAssertEqual(pullOutcome, .pulledFromSwitchToCloud(hash: expectedV1Hash, files: 1))

        // Verify iCloud contains only save.dmsync with no multi-device relay clutter
        let cloudTitleDir = cloudFolder.appendingPathComponent(titleID, isDirectory: true)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: cloudTitleDir.path), ["save.dmsync"])
        let verifiedCloud = try XCTUnwrap(DMSyncArchive.readArchive(
            at: cloudTitleDir.appendingPathComponent("save.dmsync"),
            into: nil
        ))
        XCTAssertEqual(verifiedCloud.snapshot.hash, expectedV1Hash)
        XCTAssertTrue(verifiedCloud.hasSizeRecord)

        // Syncing again should return alreadyInStep
        let sameOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder
        )
        XCTAssertEqual(sameOutcome, .alreadyInStep(hash: expectedV1Hash, cloudRawHash: expectedV1Hash))

        // 5. Update iCloud save.dmsync -> trigger CAS push back to Switch
        let macWork = root.appendingPathComponent("mac-work/save", isDirectory: true)
        try fm.createDirectory(at: macWork, withIntermediateDirectories: true)
        try Data("mac-v2-progress".utf8).write(to: macWork.appendingPathComponent("slot0.sav"))
        try Data("33554432 4194304\n".utf8).write(to: URL(fileURLWithPath: macWork.path + ".size"))
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID)
        let packedV2 = try XCTUnwrap(DMSyncArchive.writeAtomically(
            save: macWork, titleID: titleID, device: "Mac16,1", to: cloudFile
        ))
        let v2Hash = try XCTUnwrap(packedV2.snapshot.hash)

        let pushOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder
        )
        XCTAssertEqual(pushOutcome, .pushedFromCloudToSwitch(hash: v2Hash, generation: 2, frozenCloudHash: v2Hash))
        XCTAssertEqual(try Data(contentsOf: switchSave.appendingPathComponent("slot0.sav")), Data("mac-v2-progress".utf8))
        XCTAssertEqual(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash, v2Hash)

        // 6. Concurrent edits on both sides -> Coordinator reports conflict and stale expectedHash push is rejected by CAS
        try Data("switch-v3-branch".utf8).write(to: switchSave.appendingPathComponent("slot0.sav"))
        let switchV3Hash = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)
        try Data("mac-v3-branch".utf8).write(to: macWork.appendingPathComponent("slot0.sav"))
        let packedMacV3 = try XCTUnwrap(DMSyncArchive.writeAtomically(
            save: macWork, titleID: titleID, device: "Mac16,1", to: cloudFile
        ))
        let macV3Hash = try XCTUnwrap(packedMacV3.snapshot.hash)

        XCTAssertThrowsError(
            try client.pushSave(archiveURL: cloudFile, titleID: titleID, expectedHash: v2Hash)
        ) { error in
            guard case SwitchSyncError.hashMismatch(let currentHash, _) = error else {
                return XCTFail("Expected hashMismatch, got \(error)")
            }
            XCTAssertEqual(currentHash, switchV3Hash)
        }

        let conflictOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder
        )
        XCTAssertEqual(conflictOutcome, .conflict(cloudHash: macV3Hash, switchHash: switchV3Hash))

        // 7. Running game (busy) strictly rejects reads and writes
        server.runningTitle = titleID
        let busyOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder
        )
        XCTAssertEqual(busyOutcome, .skippedBusy(runningTitle: titleID))
        XCTAssertThrowsError(try client.pullSave(titleID: titleID, to: root.appendingPathComponent("busy.dmsync"))) { error in
            guard case SwitchSyncError.gameBusy = error else {
                return XCTFail("Expected gameBusy, got \(error)")
            }
        }
        client.disconnect()
    }

    /// Regression: >1.1 MiB large save (exceeding the 256/512 KiB sysmodule heap, with root save.meta and multi-slot subdirs) streams in 16 KiB chunks.
    func testLargeArchiveOver1MBStreamingPushAndPullWithRootFiles() throws {
        let fm = FileManager.default
        let largeTID = "01008CF01BAAC000"
        let macWork = root.appendingPathComponent("large-mac/save", isDirectory: true)
        try fm.createDirectory(at: macWork, withIntermediateDirectories: true)

        // Mimic Echoes of Wisdom layout: root save.meta + slot00/file00..05/{main,maps,thumb}.bin (>1.1 MiB total)
        try Data(repeating: 0x5A, count: 2656).write(to: macWork.appendingPathComponent("save.meta"))
        for slotIdx in 0..<6 {
            let slotDir = macWork.appendingPathComponent("slot00/file0\(slotIdx)", isDirectory: true)
            try fm.createDirectory(at: slotDir, withIntermediateDirectories: true)
            try Data((0..<44416).map { UInt8(($0 + slotIdx) & 0xFF) }).write(to: slotDir.appendingPathComponent("main.bin"))
            try Data((0..<28016).map { UInt8(($0 ^ (slotIdx * 17)) & 0xFF) }).write(to: slotDir.appendingPathComponent("maps.bin"))
            try Data((0..<110608).map { UInt8((($0 * 3) + slotIdx) & 0xFF) }).write(to: slotDir.appendingPathComponent("thumb.bin"))
        }

        let archiveURL = root.appendingPathComponent("large-push.dmsync")
        let packed = try XCTUnwrap(DMSyncArchive.packSave(
            save: macWork,
            titleID: largeTID,
            device: "Mac16,1",
            to: archiveURL,
            includeDevice: true
        ))
        XCTAssertEqual(packed.files, 19)
        XCTAssertGreaterThan(packed.bytes, 1_100_000)
        let expectedHash = try XCTUnwrap(packed.snapshot.hash)

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey)

        let pushOK = try client.pushSave(
            archiveURL: archiveURL,
            titleID: largeTID,
            expectedHash: "",
            includeDevice: true
        )
        XCTAssertEqual(pushOK.hash, expectedHash)

        // Immediate QUERY_SAVES after push must return the exact pushed hash
        let queried = try client.querySaves(titleIDs: [largeTID], includeDevice: true)
        let item = try XCTUnwrap(queried.items.first)
        XCTAssertTrue(item.exists)
        XCTAssertEqual(item.files, 19)
        XCTAssertEqual(item.size, packed.bytes)
        XCTAssertEqual(item.hash, expectedHash)

        // Stream back from Switch and verify byte-for-byte
        let pulledURL = root.appendingPathComponent("large-pulled.dmsync")
        let (pulledResult, done) = try client.pullSave(titleID: largeTID, includeDevice: true, to: pulledURL)
        XCTAssertEqual(done.hash, expectedHash)
        XCTAssertEqual(pulledResult.snapshot.hash, expectedHash)
        XCTAssertEqual(pulledResult.files, 19)
        XCTAssertEqual(pulledResult.bytes, packed.bytes)
    }

    /// Regression: passive UDP beacon listener accepts valid `NXSYNCB1`, ignores malformed packets, and stops cleanly.
    func testPassiveLanBeaconListenerReceivesUDPBeaconAndStopsCleanly() throws {
        // Reserve an ephemeral free UDP port so LanBeaconListener avoids colliding with the real port 45871
        let probeFD = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(probeFD, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(probeFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        XCTAssertTrue(bound)
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(probeFD, $0, &addrLen)
            }
        }
        let listenPort = UInt16(bigEndian: addr.sin_port)
        Darwin.close(probeFD)

        final class BeaconBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [DiscoveredSwitch] = []
            func append(_ item: DiscoveredSwitch) -> Int {
                lock.lock()
                defer { lock.unlock() }
                items.append(item)
                return items.count
            }
            func snapshot() -> [DiscoveredSwitch] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }

        let exp = expectation(description: "Receive passive Switch UDP beacon")
        let box = BeaconBox()
        let listener = LanBeaconListener(udpPort: listenPort) { item in
            if box.append(item) == 1 {
                exp.fulfill()
            }
        }
        XCTAssertTrue(listener.start())
        XCTAssertTrue(listener.running)
        defer { listener.stop() }

        let senderFD = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(senderFD, 0)
        defer { Darwin.close(senderFD) }

        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = listenPort.bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &dst.sin_addr) }

        func sendRaw(_ payload: Data) {
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        _ = Darwin.sendto(senderFD, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        // Send an invalid packet (silently ignored) followed by a valid NXSYNCB1 beacon
        sendRaw(Data("{\"magic\":\"BAD\",\"proto\":1}".utf8))
        let beacon = DiscoveryBeacon(
            tcpPort: 45872,
            deviceID: deviceID,
            deviceName: "Switch Lite",
            model: "Switch Lite",
            runningTitle: titleID,
            generation: 9,
            paused: false
        )
        sendRaw(try JSONEncoder().encode(beacon))

        wait(for: [exp], timeout: 2.0)
        let snapshot = box.snapshot()

        XCTAssertEqual(snapshot.count, 1)
        XCTAssertEqual(snapshot[0].deviceID, deviceID)
        XCTAssertEqual(snapshot[0].host, "127.0.0.1")
        XCTAssertEqual(snapshot[0].runningTitle, titleID)
        XCTAssertEqual(snapshot[0].generation, 9)

        listener.stop()
        XCTAssertFalse(listener.running)
    }

    /// Regression: `pullOnlyFromSwitch` auto-sync after game exit never overwrites newer iCloud saves or conflicts.
    func testPullOnlyDirectionPolicyProtectsNewerCloudAndConflicts() throws {
        let fm = FileManager.default
        let registry = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg-auto", isDirectory: true))
        try registry.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID,
            deviceName: "Switch Lite",
            model: "Switch Lite",
            linkKeyHex: linkKey.hexString,
            lastHost: "127.0.0.1",
            lastPort: server.tcpPort
        ))
        let cloudFolder = root.appendingPathComponent("icloud-auto", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID)
        let switchSave = server.saveFolder(for: titleID)
        try fm.createDirectory(at: switchSave, withIntermediateDirectories: true)

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey)

        // 1. First sync when both sides differ (no baseHash): must report conflict instead of overwriting iCloud
        try Data("switch-independent".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let macWork = root.appendingPathComponent("mac-auto/save", isDirectory: true)
        try fm.createDirectory(at: macWork, withIntermediateDirectories: true)
        try Data("cloud-independent".utf8).write(to: macWork.appendingPathComponent("slot.sav"))
        let cloudIndependent = try XCTUnwrap(DMSyncArchive.writeAtomically(
            save: macWork, titleID: titleID, device: "Mac16,1", to: cloudFile
        ))
        let firstConflict = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder,
            directionPolicy: .pullOnlyFromSwitch
        )
        if case .conflict(let cHash, let sHash) = firstConflict {
            XCTAssertEqual(cHash, cloudIndependent.snapshot.hash)
            XCTAssertNotNil(sHash)
            XCTAssertNotEqual(cHash, sHash)
        } else {
            return XCTFail("Expected conflict when both sides differ with no baseHash, got \(firstConflict)")
        }
        // Confirm iCloud file was not overwritten
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudIndependent.snapshot.hash)

        // 2. Clear iCloud and sync with pullOnlyFromSwitch: Switch save publishes safely to iCloud
        try fm.removeItem(at: cloudFile)
        let switchHash1 = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)
        let pulled1 = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder,
            directionPolicy: .pullOnlyFromSwitch
        )
        XCTAssertEqual(pulled1, .pulledFromSwitchToCloud(hash: switchHash1, files: 1))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, switchHash1)

        // 3. Switch advances alone -> auto-pulls to iCloud
        try Data("switch-v2-progress".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let switchHash2 = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)
        let pulled2 = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder,
            directionPolicy: .pullOnlyFromSwitch
        )
        XCTAssertEqual(pulled2, .pulledFromSwitchToCloud(hash: switchHash2, files: 1))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, switchHash2)

        // 4. iCloud is newer than Switch -> pullOnlyFromSwitch returns skippedLocalNewer without overwriting or pushing
        try Data("cloud-v3-newer".utf8).write(to: macWork.appendingPathComponent("slot.sav"))
        let cloudV3 = try XCTUnwrap(DMSyncArchive.writeAtomically(
            save: macWork, titleID: titleID, device: "Mac16,1", to: cloudFile
        ))
        let cloudV3Hash = try XCTUnwrap(cloudV3.snapshot.hash)
        let skippedNewer = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder,
            directionPolicy: .pullOnlyFromSwitch
        )
        XCTAssertEqual(skippedNewer, .skippedLocalNewer(cloudHash: cloudV3Hash, switchHash: switchHash2))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudV3Hash)
        XCTAssertEqual(try Data(contentsOf: switchSave.appendingPathComponent("slot.sav")), Data("switch-v2-progress".utf8))

        // 5. Switch also advances (both changed) -> returns conflict leaving both sides intact
        try Data("switch-v3-conflict".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let switchV3Hash = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)
        let conflict2 = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID,
            titleID: titleID,
            client: client,
            registry: registry,
            cloudFolder: cloudFolder,
            directionPolicy: .pullOnlyFromSwitch
        )
        XCTAssertEqual(conflict2, .conflict(cloudHash: cloudV3Hash, switchHash: switchV3Hash))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudV3Hash)
        XCTAssertEqual(try Data(contentsOf: switchSave.appendingPathComponent("slot.sav")), Data("switch-v3-conflict".utf8))
    }

    /// Regression:
    /// 1) `querySaves` batches more than 16 TitleIDs and merges results.
    /// 2) Corrupt cloud `save.dmsync` returns conflict with no resolution, recovers with `.preferSwitch`, rejects `.preferCloud`.
    /// 3) `LanBeaconListener.restart()` keeps receiving beacons after rebuilding the UDP socket.
    func testBatchedQuerySavesCorruptCloudRecoveryAndBeaconRestart() throws {
        let fm = FileManager.default
        let switchSave = server.saveFolder(for: titleID)
        try fm.createDirectory(at: switchSave, withIntermediateDirectories: true)
        try Data("switch-healthy-v1".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let healthyHash = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey, expectedDeviceID: deviceID.uppercased())

        // 1. Batch query more than 16 TitleIDs (35)
        let manyIDs = (0..<35).map { String(format: "010000000000%04X", $0) }
        let batchResp = try client.querySaves(titleIDs: manyIDs)
        XCTAssertEqual(batchResp.items.count, 35)
        XCTAssertEqual(batchResp.items.first?.titleID, "0100000000000000")
        XCTAssertEqual(batchResp.items.last?.titleID, "0100000000000022")

        // 2. Corrupt iCloud save.dmsync: conflict with no resolution, corruptArchive on preferCloud, recover on preferSwitch
        let registry = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("batch-reg", isDirectory: true))
        try registry.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch OLED", model: "Switch OLED",
            linkKeyHex: linkKey.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))
        let cloudFolder = root.appendingPathComponent("batch-cloud", isDirectory: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID)
        try fm.createDirectory(at: cloudFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("CORRUPT-BYTES".utf8).write(to: cloudFile)

        let outcomeNoRes = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, resolution: nil
        )
        XCTAssertEqual(outcomeNoRes, .conflict(cloudHash: nil, switchHash: healthyHash))

        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, resolution: .preferCloud
        )) { err in
            guard case SwitchSyncError.corruptArchive = err else {
                return XCTFail("Expected corruptArchive, got \(err)")
            }
        }

        let repaired = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, resolution: .preferSwitch
        )
        XCTAssertEqual(repaired, .pulledFromSwitchToCloud(hash: healthyHash, files: 1))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, healthyHash)

        // 3. LanBeaconListener.restart() continues receiving UDP beacons after rebuilding the socket
        let exp = expectation(description: "restarted listener receives beacon")
        let port: UInt16 = 46912
        let expectedID = deviceID
        let listener = LanBeaconListener(udpPort: port) { beacon in
            if beacon.deviceID == expectedID {
                exp.fulfill()
            }
        }
        XCTAssertTrue(listener.start())
        XCTAssertTrue(listener.restart())
        defer { listener.stop() }

        let sender = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(sender, 0)
        defer { Darwin.close(sender) }
        let payload = try JSONEncoder().encode(DiscoveryBeacon(
            tcpPort: 45872, deviceID: deviceID, deviceName: "Restarted", model: "Switch OLED"
        ))
        var dst = sockaddr_in()
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &dst.sin_addr) }
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = Darwin.sendto(sender, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        wait(for: [exp], timeout: 1.5)
    }

    /// Combined regression:
    /// 1) Undownloaded `.save.dmsync.icloud` placeholder must never act as empty (CR-07).
    /// 2) Concurrent cloud edit during download (TOCTOU) returns conflict and keeps both copies (CR-08).
    /// 3) Conflict snapshot drift, preferCloud on missing cloud, and `pullOnlyFromSwitch` + `preferCloud` never push (CR-09).
    /// 4) Multi-slot isolation (slot 1 vs slot 2) and legacy unscoped `meta.json` treated as missing baseline (CR-10).
    /// 5) Lost ACK after commit converges on next query/sync without duplicate commits.
    func testPlaceholderTOCTOUDriftSlotIsolationAndDroppedAckConvergence() throws {
        let fm = FileManager.default
        let registry = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("reg-blindspot3", isDirectory: true))
        try registry.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch OLED", model: "Switch OLED",
            linkKeyHex: linkKey.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))
        let cloudFolder = root.appendingPathComponent("icloud-bs3", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        let switchSave = server.saveFolder(for: titleID)
        try fm.createDirectory(at: switchSave, withIntermediateDirectories: true)
        try Data("switch-v1".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let switchV1Hash = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey)

        // 1. CR-07: Only .save.dmsync.icloud exists -> both bidirectional and pullOnly report unreadable and never overwrite
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)
        try fm.createDirectory(at: cloudFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let placeholder = DMSyncArchive.iCloudPlaceholderURL(for: cloudFile)
        try Data("icloud-placeholder".utf8).write(to: placeholder)
        for policy in [SwitchSyncDirectionPolicy.bidirectional, .pullOnlyFromSwitch] {
            XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
                deviceID: deviceID, titleID: titleID, client: client, registry: registry,
                cloudFolder: cloudFolder, slot: 1, directionPolicy: policy, cloudDownloadTimeout: 0.1
            )) { err in
                guard case SwitchSyncError.ioFailed = err else {
                    return XCTFail("Expected ioFailed for undownloaded placeholder, got \(err)")
                }
            }
            XCTAssertFalse(fm.fileExists(atPath: cloudFile.path))
        }
        try fm.removeItem(at: placeholder)

        // 2. CR-09: Missing cloud rejects uploading Switch even with .preferCloud,
        // and pullOnlyFromSwitch + .preferCloud never bypasses pull-only policy to push
        let noCloudPreferCloud = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 1, resolution: .preferCloud
        )
        XCTAssertEqual(noCloudPreferCloud, .conflict(cloudHash: nil, switchHash: switchV1Hash))
        XCTAssertFalse(fm.fileExists(atPath: cloudFile.path))

        // Establish baseline A (both sides at switch-v1)
        let initPull = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 1
        )
        XCTAssertEqual(initPull, .pulledFromSwitchToCloud(hash: switchV1Hash, files: 1))

        // Third party writes version C to cloud; verify pullOnlyFromSwitch + .preferCloud never pushes Switch
        let macWork = root.appendingPathComponent("mac-bs3/save", isDirectory: true)
        try fm.createDirectory(at: macWork, withIntermediateDirectories: true)
        try Data("cloud-C".utf8).write(to: macWork.appendingPathComponent("slot.sav"))
        let cloudC = try XCTUnwrap(DMSyncArchive.writeAtomically(save: macWork, titleID: titleID, device: "Mac", to: cloudFile))
        let cloudCHash = try XCTUnwrap(cloudC.snapshot.hash)

        let blockedPush = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 1,
            resolution: .preferCloud,
            expectedSnapshots: SwitchSyncExpectedSnapshots(cloudHash: cloudCHash, switchHash: switchV1Hash),
            directionPolicy: .pullOnlyFromSwitch
        )
        XCTAssertEqual(blockedPush, .skippedLocalNewer(cloudHash: cloudCHash, switchHash: switchV1Hash))
        XCTAssertEqual(try Data(contentsOf: switchSave.appendingPathComponent("slot.sav")), Data("switch-v1".utf8))

        // 3. CR-09: Bound snapshot drift after showing conflict rejects reverse overwrite and requests re-confirmation
        let drifted = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 1,
            resolution: .preferSwitch,
            expectedSnapshots: SwitchSyncExpectedSnapshots(cloudHash: switchV1Hash, switchHash: switchV1Hash)
        )
        XCTAssertEqual(drifted, .conflict(cloudHash: cloudCHash, switchHash: switchV1Hash))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, cloudCHash)

        // 4. CR-08: TOCTOU - cloud and baseline at A, Switch at B, third party updates cloud to C during download -> conflict keeping both
        // Align both sides to cloud-C as the new baseline
        let alignPush = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 1, resolution: .preferCloud
        )
        if case .pushedFromCloudToSwitch(let h, _, _) = alignPush {
            XCTAssertEqual(h, cloudCHash)
        } else {
            return XCTFail("Expected pushedFromCloudToSwitch, got \(alignPush)")
        }
        // Switch advances to B
        try Data("switch-B-toctou".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let switchBHash = try XCTUnwrap(DMSyncArchive.scanLocal(save: switchSave)?.snapshot.hash)
        // Inject third-party write cloud-D mid-download
        let macWorkD = root.appendingPathComponent("mac-bs3-d/save", isDirectory: true)
        try fm.createDirectory(at: macWorkD, withIntermediateDirectories: true)
        try Data("cloud-D-third-party".utf8).write(to: macWorkD.appendingPathComponent("slot.sav"))
        let expectedDHash = try XCTUnwrap(DMSyncArchive.scanLocal(save: macWorkD)?.snapshot.hash)
        server.onBeforePullDone = {
            _ = DMSyncArchive.writeAtomically(save: macWorkD, titleID: "01008CF01BAAC000", device: "OtherMac", to: cloudFile)
        }
        let toctouOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 1
        )
        XCTAssertEqual(toctouOutcome, .conflict(cloudHash: expectedDHash, switchHash: switchBHash))
        // Cloud must keep third-party version D
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudFile)?.hash, expectedDHash)
        // Local scope directory must keep Switch B conflict copy (scoped to resolved real UID per CR-10)
        let pinnedUID = "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(registry.device(id: deviceID)?.preferredUserUID, pinnedUID)
        let scope1 = SwitchSyncScope(deviceID: deviceID, titleID: titleID, userUID: pinnedUID, slot: 1, includeDevice: true, cloudFileURL: cloudFile)
        let scope1Files = try fm.contentsOfDirectory(atPath: registry.relayDirectory(scope: scope1).path)
        XCTAssertTrue(scope1Files.contains(where: { $0.hasPrefix("conflict-") && $0.hasSuffix(".dmsync") }))

        // 5. CR-10: Multi-slot isolation + legacy unscoped meta.json treated as no baseline
        let cloudSlot2 = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 2)
        let slot2Pull = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false
        )
        XCTAssertEqual(slot2Pull, .pulledFromSwitchToCloud(hash: switchBHash, files: 1))
        XCTAssertEqual(registry.loadRelayMetadata(scope: scope1)?.lastSyncedHash, cloudCHash)
        let legacyMetaURL = registry.relayDirectory(deviceID: deviceID, titleID: titleID).appendingPathComponent("meta.json")
        try Data("{\"deviceID\":\"\(deviceID)\",\"titleID\":\"\(titleID)\",\"lastSyncedHash\":\"\(switchBHash)\",\"files\":1,\"bytes\":1,\"hasDeviceSave\":false,\"hasSizeRecord\":false}".utf8)
            .write(to: legacyMetaURL)
        let cloudSlot3 = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 3)
        let scope3 = SwitchSyncScope(deviceID: deviceID, titleID: titleID, userUID: pinnedUID, slot: 3, includeDevice: false, cloudFileURL: cloudSlot3)
        XCTAssertNil(registry.loadRelayMetadata(scope: scope3))

        // 6. Lost ACK after commit -> next reconnect sync converges to alreadyInStep without duplicate commit
        try Data("cloud-E-drop-ack".utf8).write(to: macWork.appendingPathComponent("slot.sav"))
        let cloudE = try XCTUnwrap(DMSyncArchive.writeAtomically(save: macWork, titleID: titleID, device: "Mac", to: cloudSlot2))
        let cloudEHash = try XCTUnwrap(cloudE.snapshot.hash)
        server.dropNextPushAck = true
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false
        ))
        XCTAssertEqual(try Data(contentsOf: switchSave.appendingPathComponent("slot.sav")), Data("cloud-E-drop-ack".utf8))
        let client2 = SwitchSyncClient()
        defer { client2.disconnect() }
        _ = try client2.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey)
        let converged = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false
        )
        XCTAssertEqual(converged, .alreadyInStep(hash: cloudEHash, cloudRawHash: cloudEHash))
        let scope2 = SwitchSyncScope(deviceID: deviceID, titleID: titleID, userUID: pinnedUID, slot: 2, includeDevice: false, cloudFileURL: cloudSlot2)
        XCTAssertEqual(registry.loadRelayMetadata(scope: scope2)?.lastSyncedHash, cloudEHash)

        // 7. CR-09 (pull drift guard): Switch changes to switch-drift-before-pull after query -> abort without publishing
        let macWorkF = root.appendingPathComponent("mac-bs3-f/save", isDirectory: true)
        try fm.createDirectory(at: macWorkF, withIntermediateDirectories: true)
        try Data("switch-drift-before-pull".utf8).write(to: macWorkF.appendingPathComponent("slot.sav"))
        let driftedSwitchHash = try XCTUnwrap(DMSyncArchive.scanLocal(save: macWorkF)?.snapshot.hash)
        try Data("switch-before-pull-Q".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        server.onBeforePullPack = {
            try? Data("switch-drift-before-pull".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        }
        let pullDriftOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false
        )
        XCTAssertEqual(pullDriftOutcome, .conflict(cloudHash: cloudEHash, switchHash: driftedSwitchHash))
        XCTAssertEqual(DMSyncArchive.inspectHeader(at: cloudSlot2)?.hash, cloudEHash)

        // 8. CR-09 (cloud edited A->B after confirm): preferCloud with expectedSnapshots for A returns conflict without sending B
        try Data("cloud-changed-B".utf8).write(to: macWork.appendingPathComponent("slot.sav"))
        let cloudChangedB = try XCTUnwrap(DMSyncArchive.writeAtomically(save: macWork, titleID: titleID, device: "Mac", to: cloudSlot2))
        let cloudChangedBHash = try XCTUnwrap(cloudChangedB.snapshot.hash)
        let confirmedCloudDrift = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false,
            resolution: .preferCloud,
            expectedSnapshots: SwitchSyncExpectedSnapshots(cloudHash: cloudEHash, switchHash: driftedSwitchHash)
        )
        XCTAssertEqual(confirmedCloudDrift, .conflict(cloudHash: cloudChangedBHash, switchHash: driftedSwitchHash))
        XCTAssertEqual(try Data(contentsOf: switchSave.appendingPathComponent("slot.sav")), Data("switch-drift-before-pull".utf8))

        // 9. CR-06: Server PUSH_SAVE_OK returns a hash different from the pushed archive -> never report success or corrupt lastSyncedHash
        server.overridePushResultHash = "ffffffffffffffffffffffffffffffff"
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false,
            resolution: .preferCloud,
            expectedSnapshots: SwitchSyncExpectedSnapshots(cloudHash: cloudChangedBHash, switchHash: driftedSwitchHash)
        )) { err in
            guard case SwitchSyncError.protocolError = err else {
                return XCTFail("Expected protocolError on post-commit hash mismatch, got \(err)")
            }
        }
        XCTAssertNotEqual(registry.loadRelayMetadata(scope: scope2)?.lastSyncedHash, "ffffffffffffffffffffffffffffffff")

        // 10. CR-10: Deleting the pinned first user from Switch never silently switches to user 2; returns notFound
        server.users = [SwitchUser(index: 0, uid: "fedcba9876543210fedcba9876543210", name: "User2")]
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false
        )) { err in
            guard case SwitchSyncError.notFound = err else {
                return XCTFail("Expected notFound when pinned Switch user disappeared, got \(err)")
            }
        }

        // 11. CR-10: Empty user list from GET_INFO is rejected even when preferredUserUID is already set
        server.users = []
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 2, includeDevice: false
        )) { err in
            guard case SwitchSyncError.notFound = err else {
                return XCTFail("Expected notFound when Switch reports empty users list, got \(err)")
            }
        }
        server.users = [SwitchUser(index: 0, uid: pinnedUID, name: "Klaus")]

        // 12. CR-10: Registry persistence failure while pinning UID aborts sync instead of swallowing errors
        let roRegDir = root.appendingPathComponent("reg-readonly-cr10", isDirectory: true)
        let roReg = try SwitchDeviceRegistry(rootDirectory: roRegDir)
        try roReg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch RO", model: "Switch OLED",
            linkKeyHex: linkKey.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))
        // Make the registry directory read-only (0555) to force saveLocked write failure
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roRegDir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roRegDir.path) }
        if geteuid() != 0 {
            XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
                deviceID: deviceID, titleID: titleID, client: client2, registry: roReg,
                cloudFolder: cloudFolder, slot: 2, includeDevice: false
            ))
            // Confirm preferredUserUID was not silently stored and no bad baseline was written
            XCTAssertNil(roReg.device(id: deviceID)?.preferredUserUID)
        }

        // 13. CR-06b: After pushing a guest-name archive, shared baseline converges to canonical native hash:
        // Immediate re-query returns alreadyInStep (never false conflict) and subsequent single-side edits sync in the right direction
        let guestTitle = "01008CF01BAAC123"
        let guestCloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: guestTitle, slot: 1)
        let guestMacSave = root.appendingPathComponent("guest-mac-save", isDirectory: true)
        let guestAliasDir = guestMacSave.appendingPathComponent("alias_dir", isDirectory: true)
        try fm.createDirectory(at: guestAliasDir, withIntermediateDirectories: true)
        try Data("guest-v1".utf8).write(to: guestAliasDir.appendingPathComponent("slot.sav"))
        let guestNameBytes = Array("RealGuestDir".utf8)
        XCTAssertEqual(setxattr(guestAliasDir.path, "org.d2rmobile.guest-name", guestNameBytes, guestNameBytes.count, 0, XATTR_NOFOLLOW), 0)

        let packedGuest1 = try XCTUnwrap(DMSyncArchive.writeAtomically(
            save: guestMacSave, titleID: guestTitle, device: "Mac", to: guestCloudFile, includeDevice: false
        ))
        let readGuest1 = try XCTUnwrap(DMSyncArchive.readArchive(at: guestCloudFile, into: nil))
        XCTAssertTrue(readGuest1.hasGuestNames)
        let guestCanon1 = try XCTUnwrap(readGuest1.canonicalNativeHash)
        XCTAssertNotEqual(packedGuest1.snapshot.hash, guestCanon1)

        // (a) When Switch has no save files (exists == false), auto-sync skips without blind-pushing
        let skippedMissing = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: guestTitle, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false
        )
        XCTAssertEqual(skippedMissing, .skippedRemoteMissingContainer(titleID: guestTitle))

        // (a2) When Switch has save files (exists == true), cloud update pushes safely and converges to canonical native hash guestCanon1
        let seedDir = server.saveFolder(for: guestTitle)
        try fm.createDirectory(at: seedDir, withIntermediateDirectories: true)
        try Data("switch-seed".utf8).write(to: seedDir.appendingPathComponent("seed.sav"))
        let seedScan = try XCTUnwrap(DMSyncArchive.scanLocal(save: seedDir, includeDevice: false))
        let seedHash = try XCTUnwrap(seedScan.snapshot.hash)
        let pushGuest1 = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: guestTitle, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false,
            resolution: .preferCloud,
            expectedSnapshots: SwitchSyncExpectedSnapshots(cloudHash: packedGuest1.snapshot.hash, switchHash: seedHash)
        )
        if case .pushedFromCloudToSwitch(let h, _, _) = pushGuest1 {
            XCTAssertEqual(h, guestCanon1)
        } else {
            return XCTFail("Expected pushedFromCloudToSwitch, got \(pushGuest1)")
        }

        // (b) Immediate re-query with no edits must return alreadyInStep, never conflict/bothChanged
        let recheckGuest = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: guestTitle, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false
        )
        XCTAssertEqual(recheckGuest, .alreadyInStep(hash: guestCanon1, cloudRawHash: packedGuest1.snapshot.hash))

        // (c) Switch-only edit resolves to onlyRemoteChanged and pulls to cloud
        let guestSwitchDir = server.saveFolder(for: guestTitle).appendingPathComponent("RealGuestDir", isDirectory: true)
        try Data("switch-advanced-v2".utf8).write(to: guestSwitchDir.appendingPathComponent("slot.sav"))
        let switchV2Hash = try XCTUnwrap(DMSyncArchive.scanLocal(save: server.saveFolder(for: guestTitle), includeDevice: false)?.snapshot.hash)
        let pulledAfterGuest = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: guestTitle, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false
        )
        XCTAssertEqual(pulledAfterGuest, .pulledFromSwitchToCloud(hash: switchV2Hash, files: 1))

        // (d) Cloud-only edit (still containing guest-name) resolves to onlyLocalChanged and pushes to Switch
        try Data("guest-v3-cloud".utf8).write(to: guestAliasDir.appendingPathComponent("slot.sav"))
        _ = try XCTUnwrap(DMSyncArchive.writeAtomically(
            save: guestMacSave, titleID: guestTitle, device: "Mac", to: guestCloudFile, includeDevice: false
        ))
        let readGuest3 = try XCTUnwrap(DMSyncArchive.readArchive(at: guestCloudFile, into: nil))
        let guestCanon3 = try XCTUnwrap(readGuest3.canonicalNativeHash)
        let pushedGuest3 = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: guestTitle, client: client2, registry: registry,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false
        )
        if case .pushedFromCloudToSwitch(let h, _, _) = pushedGuest3 {
            XCTAssertEqual(h, guestCanon3)
        } else {
            return XCTFail("Expected pushedFromCloudToSwitch on cloud-only update, got \(pushedGuest3)")
        }
    }

    /// R3-01 + R3-06 coordinator loopback regression:
    /// Automatic three-way branches (resolution == nil && authorization == nil) on both onlyRemoteChanged (pull) and onlyLocalChanged (push)
    /// must check `shouldAbortBeforeWrite` and perform zero publish/push and zero baseline advancement when it returns true.
    func testR301AutomaticThreeWayBranchesRespectAbortTokenBeforeWriteWithZeroWritesAndPreservedBaseline() throws {
        let fm = FileManager.default
        let deviceID = "abcdef0123456789"
        let linkKey = LinkKey.generateRandom()
        let titleID = "0100301000000000"

        let server = try MockSwitchServer(
            deviceID: deviceID, deviceName: "Switch R301", model: "Switch OLED",
            linkKey: linkKey, savesRoot: root.appendingPathComponent("r301-server", isDirectory: true)
        )
        server.start()
        defer { server.stop() }

        let switchSave = server.saveFolder(for: titleID)
        try fm.createDirectory(at: switchSave, withIntermediateDirectories: true)
        try Data("v1-baseline".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))

        let reg = try SwitchDeviceRegistry(rootDirectory: root.appendingPathComponent("r301-reg", isDirectory: true))
        try reg.upsertDevice(SwitchDeviceRecord(
            deviceID: deviceID, deviceName: "Switch R301", model: "Switch OLED",
            linkKeyHex: linkKey.hexString, lastHost: "127.0.0.1", lastPort: server.tcpPort
        ))
        let cloudFolder = root.appendingPathComponent("r301-cloud", isDirectory: true)
        try fm.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        let cloudFile = SwitchDeviceRegistry.cloudArchiveURL(in: cloudFolder, titleID: titleID, slot: 1)

        let client = SwitchSyncClient()
        defer { client.disconnect() }
        _ = try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey, clientName: "TestHost", expectedDeviceID: deviceID)

        // Establish baseline v1
        let initOutcome = try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false
        )
        let v1Hash: String
        if case .pulledFromSwitchToCloud(let h, _) = initOutcome {
            v1Hash = h
        } else {
            return XCTFail("Expected initial pull, got \(initOutcome)")
        }
        let scope = SwitchSyncScope(deviceID: deviceID, titleID: titleID, userUID: server.users[0].uid, slot: 1, includeDevice: false, cloudFileURL: cloudFile)
        XCTAssertEqual(reg.loadRelayMetadata(scope: scope)?.lastSyncedHash, v1Hash)

        // 1) Auto onlyRemoteChanged (Switch at v2, resolution=nil, authorization=nil): abortToken true -> 0 publishes, baseline stays v1
        try Data("v2-switch-only".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false,
            resolution: nil, authorization: nil, directionPolicy: .bidirectional,
            shouldAbortBeforeWrite: { true }
        )) { err in
            guard case SwitchSyncError.operationCancelled = err else {
                return XCTFail("Expected .operationCancelled on auto pull branch, got \(err)")
            }
        }
        XCTAssertEqual(DMSyncArchive.readArchive(at: cloudFile, into: nil)?.snapshot.hash, v1Hash, "R3-01: aborted auto pull must not publish cloud")
        XCTAssertEqual(reg.loadRelayMetadata(scope: scope)?.lastSyncedHash, v1Hash, "R3-01: aborted auto pull must not advance baseline")

        // 2) Auto onlyLocalChanged (Switch back at v1, cloud at v3, resolution=nil, authorization=nil): abortToken true -> 0 pushes, baseline stays v1
        try Data("v1-baseline".utf8).write(to: switchSave.appendingPathComponent("slot.sav"))
        let v3Stage = root.appendingPathComponent("r301-v3/save", isDirectory: true)
        try fm.createDirectory(at: v3Stage, withIntermediateDirectories: true)
        try Data("v3-cloud-only".utf8).write(to: v3Stage.appendingPathComponent("slot.sav"))
        _ = try XCTUnwrap(DMSyncArchive.writeAtomically(save: v3Stage, titleID: titleID, device: "Mac", to: cloudFile, includeDevice: false))

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func setTrue() { lock.lock(); value = true; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let pushBegan = FlagBox()
        server.onBeforePushBegin = { pushBegan.setTrue() }
        XCTAssertThrowsError(try SwitchSyncCoordinator.syncTitle(
            deviceID: deviceID, titleID: titleID, client: client, registry: reg,
            cloudFolder: cloudFolder, slot: 1, includeDevice: false,
            resolution: nil, authorization: nil, directionPolicy: .bidirectional,
            shouldAbortBeforeWrite: { true }
        )) { err in
            guard case SwitchSyncError.operationCancelled = err else {
                return XCTFail("Expected .operationCancelled on auto push branch, got \(err)")
            }
        }
        XCTAssertFalse(pushBegan.get(), "R3-01: aborted auto push must never start PUSH_SAVE")
        XCTAssertEqual(try String(contentsOf: switchSave.appendingPathComponent("slot.sav")), "v1-baseline")
        XCTAssertEqual(reg.loadRelayMetadata(scope: scope)?.lastSyncedHash, v1Hash, "R3-01: aborted auto push must not advance baseline")
    }

    func testRepeatedQueryDoesNotTransferOrRewriteCloudOrRelay() throws {
        let fm = FileManager.default
        let folder = server.saveFolder(for: titleID)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("save".utf8).write(to: folder.appendingPathComponent("file"))
        let registry = try SwitchDeviceRegistry(rootDirectory: root)
        try registry.upsertDevice(.init(deviceID: deviceID, deviceName: "Mine", model: "Switch", linkKeyHex: linkKey.hexString))
        let client = SwitchSyncClient()
        try client.connectAndAuthenticate(host: "127.0.0.1", port: server.tcpPort, linkKey: linkKey)
        defer { client.disconnect() }
        func sync() throws -> SwitchTitleSyncOutcome {
            try SwitchSyncCoordinator.syncTitle(deviceID: deviceID, titleID: titleID, client: client,
                                                registry: registry, cloudFolder: root)
        }
        guard case .pulledFromSwitchToCloud = try sync() else { return XCTFail() }
        let cloud = SwitchDeviceRegistry.cloudArchiveURL(in: root, titleID: titleID)
        let scope = SwitchSyncScope(deviceID: deviceID, titleID: titleID, userUID: server.users[0].uid,
                                    slot: 1, includeDevice: true, cloudFileURL: cloud)
        server.onBeforePullPack = { XCTFail("Unchanged save must not be pulled") }
        server.onBeforePushBegin = { XCTFail("Unchanged save must not be pushed") }
        guard case .alreadyInStep = try sync() else { return XCTFail() }
        let paths = [cloud, registry.relayMetadataURL(scope: scope), registry.relayArchiveURL(scope: scope)]
        func inode(_ file: URL) throws -> UInt64 {
            try XCTUnwrap(fm.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber).uint64Value
        }
        let before = try paths.map(inode)
        guard case .alreadyInStep = try sync() else { return XCTFail() }
        XCTAssertEqual(try paths.map(inode), before)
    }
}
