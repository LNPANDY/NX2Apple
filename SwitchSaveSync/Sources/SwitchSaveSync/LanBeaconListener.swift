import Darwin
import Dispatch
import Foundation

/// Lightweight event-driven passive UDP beacon listener shared by Mac and iOS:
/// Binds the UDP discovery port (default 45871 with `SO_REUSEADDR`/`SO_REUSEPORT`) with zero polling when idle.
/// Parses `NXSYNCB1` packets broadcast every 3 seconds by the Switch and delivers them via callback.
public final class LanBeaconListener: @unchecked Sendable {
    public let udpPort: UInt16
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var closeSemaphore: DispatchSemaphore?
    private let listenerQueue = DispatchSpecificKey<Bool>()
    private var isRunning = false
    private let onBeacon: @Sendable (DiscoveredSwitch) -> Void

    public init(
        udpPort: UInt16 = NXSyncConstants.defaultUDPPort,
        queue: DispatchQueue = DispatchQueue(label: "org.nxnative.switchsync.beacon-listener", qos: .utility),
        onBeacon: @escaping @Sendable (DiscoveredSwitch) -> Void
    ) {
        self.udpPort = udpPort
        self.queue = queue
        queue.setSpecific(key: listenerQueue, value: true)
        self.onBeacon = onBeacon
    }

    deinit {
        stop()
    }

    /// Starts passive UDP listening. Returns `false` safely if binding fails so callers can fall back to active probing.
    @discardableResult
    public func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isRunning { return true }

        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return false }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sock, F_GETFL, 0)
        guard flags >= 0, fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else {
            Darwin.close(sock)
            return false
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = udpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard bound else {
            Darwin.close(sock)
            return false
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        let callback = onBeacon
        source.setEventHandler { [weak self] in
            let fatal = Self.drainPackets(fd: sock, onBeacon: callback)
            if fatal {
                self?.stopIfMatching(fd: sock)
            }
        }
        let sem = DispatchSemaphore(value: 0)
        source.setCancelHandler {
            Darwin.close(sock)
            sem.signal()
        }

        self.fd = sock
        self.readSource = source
        self.closeSemaphore = sem
        self.isRunning = true
        source.resume()
        return true
    }

    /// Rebuilds the underlying UDP socket (used after iOS foreground resume or Mac wake to recover reclaimed sockets).
    @discardableResult
    public func restart() -> Bool {
        stop(waitForClose: true)
        return start()
    }

    public func stop() {
        stop(waitForClose: false)
    }

    private func stop(waitForClose: Bool) {
        lock.lock()
        let source = readSource
        let closeSem = closeSemaphore
        readSource = nil
        closeSemaphore = nil
        fd = -1
        isRunning = false
        lock.unlock()
        source?.cancel()
        if waitForClose, let closeSem, DispatchQueue.getSpecific(key: listenerQueue) == nil {
            _ = closeSem.wait(timeout: .now() + .milliseconds(500))
        }
    }

    private func stopIfMatching(fd targetFD: Int32) {
        lock.lock()
        guard self.fd == targetFD else {
            lock.unlock()
            return
        }
        let source = readSource
        readSource = nil
        fd = -1
        isRunning = false
        lock.unlock()
        source?.cancel()
    }

    public var running: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRunning
    }

    /// Returns `true` when the UDP socket was revoked or hit an unrecoverable error so callers can stop and rebuild later.
    private static func drainPackets(fd: Int32, onBeacon: @Sendable (DiscoveredSwitch) -> Void) -> Bool {
        var buf = [UInt8](repeating: 0, count: 1024)
        let decoder = JSONDecoder()

        for _ in 0..<64 {
            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &from) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(fd, base, raw.count, 0, sa, &fromLen)
                    }
                }
            }
            if n < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    return false
                }
                if err == EBADF || err == ENOTSOCK || err == ESHUTDOWN || err == EINVAL || err == ENETDOWN {
                    return true
                }
                return false
            }
            if n == 0 {
                return false
            }

            let data = Data(buf.prefix(Int(n)))
            guard let beacon = try? decoder.decode(DiscoveryBeacon.self, from: data),
                  beacon.magic == NXSyncConstants.beaconMagic,
                  beacon.proto == NXSyncConstants.protocolVersion,
                  beacon.hasValidEndpointAndTitle else {
                continue
            }

            let host = ipString(from: from.sin_addr)
            guard !host.isEmpty else { continue }
            let item = DiscoveredSwitch(
                deviceID: beacon.deviceID,
                deviceName: beacon.deviceName,
                model: beacon.model,
                host: host,
                tcpPort: beacon.tcpPort,
                runningTitle: beacon.runningTitle,
                generation: beacon.generation,
                paused: beacon.paused,
                discoveredAt: Date(),
                probeNonce: beacon.probeNonce
            )
            onBeacon(item)
        }
        return false
    }

    private static func ipString(from addr: in_addr) -> String {
        var copy = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &copy, &buf, socklen_t(buf.count)) != nil else {
            return ""
        }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
