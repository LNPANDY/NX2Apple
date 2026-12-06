import Foundation
import BurrowKit
#if canImport(Darwin)
import Darwin
#endif

public enum VlanAddress {
    static let network: UInt32 = 0x0A0D_0000
    static let broadcast: UInt32 = 0x0A0D_FFFF

    public static func of(slot: UInt16) -> UInt32 { network | (UInt32(slot) + 1) }

    public static func slot(of address: UInt32) -> UInt16? {
        guard address & 0xFFFF_0000 == network, address != broadcast, address & 0xFFFF != 0 else { return nil }
        return UInt16(address & 0xFFFF - 1)
    }

    public static func isBroadcast(_ address: UInt32) -> Bool { address == broadcast || address == 0xFFFF_FFFF }

    public static func text(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String(address >> UInt32($0) & 0xFF) }.joined(separator: ".")
    }
}

enum VlanHeader {
    static let size = 12
    static let data: UInt8 = 0
    static let connect: UInt8 = 1
    static let hello: UInt8 = 2
    static let log: UInt8 = 3

    static func make(_ kind: UInt8, address: UInt32, port: UInt16, localPort: UInt16) -> [UInt8] {
        [UInt8(ascii: "N"), UInt8(ascii: "V"), kind, 0]
            + withUnsafeBytes(of: address.bigEndian, Array.init)
            + withUnsafeBytes(of: port.bigEndian, Array.init)
            + withUnsafeBytes(of: localPort.bigEndian, Array.init)
    }

    static func read(_ bytes: [UInt8]) -> (kind: UInt8, address: UInt32, port: UInt16, localPort: UInt16)? {
        guard bytes.count >= size, bytes[0] == UInt8(ascii: "N"), bytes[1] == UInt8(ascii: "V") else { return nil }
        let address = bytes[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return (bytes[2], address, UInt16(bytes[8]) << 8 | UInt16(bytes[9]), UInt16(bytes[10]) << 8 | UInt16(bytes[11]))
    }
}

enum VlanFrame {
    static func make(toPort: UInt16, fromPort: UInt16) -> [UInt8] {
        withUnsafeBytes(of: toPort.bigEndian, Array.init) + withUnsafeBytes(of: fromPort.bigEndian, Array.init)
    }

    static func read(_ bytes: [UInt8]) -> (toPort: UInt16, fromPort: UInt16)? {
        guard bytes.count >= 4 else { return nil }
        return (UInt16(bytes[0]) << 8 | UInt16(bytes[1]), UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
    }
}

final class VlanBridge: @unchecked Sendable {
    let port: UInt16
    let address: UInt32
    private let room: BurrowRoom
    private let udp: Int32
    private let listener: Int32
    private let queue = DispatchQueue(label: "io.github.lumysia.nx2apple-online.vlan")
    private var sources: [DispatchSourceRead] = []
    private var tasks: [Task<Void, Never>] = []
    private var inbox: UInt16 = 0
    private var lines: [String] = []
    private var announced: [UInt16: (to: UInt32, port: UInt16)] = [:]
    private var waiting: [UInt16: CheckedContinuation<(to: UInt32, port: UInt16)?, Never>] = [:]

    var environment: [String: String] {
        ["DM_NETWORK": "vlan", "DM_VLAN_IP": "\(VlanAddress.text(address))/16", "DM_VLAN_RELAY": "127.0.0.1:\(port)"]
    }

    init(room: BurrowRoom) throws {
        self.room = room
        address = VlanAddress.of(slot: room.slot())
        let sockets = try Self.bindPair()
        udp = sockets.udp
        listener = sockets.tcp
        port = sockets.port
        let datagrams = DispatchSource.makeReadSource(fileDescriptor: udp, queue: queue)
        datagrams.setEventHandler { [weak self] in self?.readEngine() }
        datagrams.setCancelHandler { [udp] in Darwin.close(udp) }
        let connections = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        connections.setEventHandler { [weak self] in self?.acceptEngine() }
        connections.setCancelHandler { [listener] in Darwin.close(listener) }
        sources = [datagrams, connections]
        sources.forEach { $0.resume() }
        tasks = [
            Task { [room] in
                while let datagram = await room.nextDatagram() { self.deliver(datagram) }
            },
            Task { [room] in
                while let incoming = await room.nextStream() {
                    Task { await self.incoming(incoming) }
                }
            },
        ]
    }

    func say(_ line: String) {
        queue.async {
            self.lines.append(line)
            if self.lines.count > 64 { self.lines.removeFirst(self.lines.count - 64) }
            self.tell(line)
        }
    }

    func close() {
        tasks.forEach { $0.cancel() }
        queue.async {
            self.sources.forEach { $0.cancel() }
            self.sources = []
            self.waiting.values.forEach { $0.resume(returning: nil) }
            self.waiting = [:]
        }
    }

    private static func bindPair() throws -> (udp: Int32, tcp: Int32, port: UInt16) {
        for _ in 0..<16 {
            let udp = socket(AF_INET, SOCK_DGRAM, 0)
            guard udp >= 0 else { break }
            var address = loopback(0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            guard withSockaddr(&address, { bind(udp, $0, length) }) == 0,
                  withSockaddr(&address, { getsockname(udp, $0, &length) }) == 0 else { Darwin.close(udp); continue }
            let port = UInt16(bigEndian: address.sin_port)
            let tcp = socket(AF_INET, SOCK_STREAM, 0)
            var on: Int32 = 1
            setsockopt(tcp, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            var same = loopback(port)
            guard tcp >= 0, withSockaddr(&same, { bind(tcp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }) == 0, listen(tcp, 32) == 0 else {
                Darwin.close(udp)
                if tcp >= 0 { Darwin.close(tcp) }
                continue
            }
            _ = fcntl(udp, F_SETFL, fcntl(udp, F_GETFL) | O_NONBLOCK)
            _ = fcntl(tcp, F_SETFL, fcntl(tcp, F_GETFL) | O_NONBLOCK)
            return (udp, tcp, port)
        }
        throw POSIXError(.EADDRINUSE)
    }

    private func readEngine() {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let size = withSockaddr(&from) { recvfrom(udp, &buffer, buffer.count, 0, $0, &length) }
            guard size >= 0 else { return }
            guard from.sin_addr.s_addr == UInt32(0x7F00_0001).bigEndian,
                  let header = VlanHeader.read(Array(buffer[0..<size])) else { continue }
            let fromPort = UInt16(bigEndian: from.sin_port)
            switch header.kind {
            case VlanHeader.data:
                let target: UInt16
                if VlanAddress.isBroadcast(header.address) {
                    target = roomEveryone()
                } else if header.address != address, let slot = VlanAddress.slot(of: header.address) {
                    target = slot
                } else {
                    continue
                }
                let frame = VlanFrame.make(toPort: header.port, fromPort: fromPort) + buffer[VlanHeader.size..<size]
                try? room.sendDatagram(to: target, data: Data(frame))
            case VlanHeader.connect:
                let target = (to: header.address, port: header.port)
                if let waiter = waiting.removeValue(forKey: header.localPort) {
                    waiter.resume(returning: target)
                } else {
                    announced[header.localPort] = target
                }
            case VlanHeader.hello:
                inbox = fromPort
                lines.forEach(tell)
            default:
                continue
            }
        }
    }

    private func tell(_ line: String) {
        guard inbox != 0 else { return }
        let text = line.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        let bytes = VlanHeader.make(VlanHeader.log, address: 0, port: 0, localPort: 0) + Array(String(String.UnicodeScalarView(text)).utf8.prefix(400))
        send(bytes, to: inbox)
    }

    private func send(_ bytes: [UInt8], to port: UInt16) {
        var target = Self.loopback(port)
        _ = withSockaddr(&target) { sendto(udp, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }

    private func deliver(_ datagram: BurrowDatagram) {
        let bytes = [UInt8](datagram.data)
        guard let frame = VlanFrame.read(bytes) else { return }
        let header = VlanHeader.make(VlanHeader.data, address: VlanAddress.of(slot: datagram.from), port: frame.fromPort, localPort: 0)
        send(header + bytes[4...], to: frame.toPort)
    }

    private func acceptEngine() {
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = withSockaddr(&from) { accept(listener, $0, &length) }
            guard fd >= 0 else { return }
            guard from.sin_addr.s_addr == UInt32(0x7F00_0001).bigEndian else { Darwin.close(fd); continue }
            let peer = UInt16(bigEndian: from.sin_port)
            let socket = VlanSocket(fd: fd, queue: queue)
            Task { await self.outgoing(socket, from: peer) }
        }
    }

    private func announcement(for port: UInt16) async -> (to: UInt32, port: UInt16)? {
        await withCheckedContinuation { continuation in
            queue.async {
                if let target = self.announced.removeValue(forKey: port) {
                    continuation.resume(returning: target)
                    return
                }
                self.waiting[port] = continuation
                self.queue.asyncAfter(deadline: .now() + 2) {
                    self.waiting.removeValue(forKey: port)?.resume(returning: nil)
                }
            }
        }
    }

    private func outgoing(_ socket: VlanSocket, from peer: UInt16) async {
        guard let target = await announcement(for: peer), target.to != address, let slot = VlanAddress.slot(of: target.to),
              let stream = try? await room.openStream(to: slot),
              (try? await stream.send(data: Data(VlanFrame.make(toPort: target.port, fromPort: peer)))) != nil else {
            socket.close()
            return
        }
        await Self.pump(socket, stream)
    }

    private func incoming(_ incoming: BurrowIncomingStream) async {
        var head = [UInt8]()
        while head.count < 4 {
            guard let chunk = try? await incoming.stream.receive() else { return }
            head += chunk
        }
        guard let frame = VlanFrame.read(head) else { return }
        let inbox = queue.sync { self.inbox }
        guard inbox != 0 else { return }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var local = Self.loopback(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        guard Self.withSockaddr(&local, { bind(fd, $0, length) }) == 0,
              Self.withSockaddr(&local, { getsockname(fd, $0, &length) }) == 0 else { Darwin.close(fd); return }
        send(VlanHeader.make(VlanHeader.connect, address: VlanAddress.of(slot: incoming.from), port: frame.fromPort,
                             localPort: UInt16(bigEndian: local.sin_port)), to: inbox)
        var engine = Self.loopback(frame.toPort)
        guard Self.withSockaddr(&engine, { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }) == 0 else {
            Darwin.close(fd)
            return
        }
        let socket = VlanSocket(fd: fd, queue: queue)
        if head.count > 4, !socket.write(Data(head[4...])) {
            socket.close()
            return
        }
        await Self.pump(socket, incoming.stream)
    }

    private static func pump(_ socket: VlanSocket, _ stream: BurrowStream) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await chunk in socket.chunks {
                    guard (try? await stream.send(data: chunk)) != nil else { break }
                }
                try? await stream.finish()
            }
            group.addTask {
                while let chunk = try? await stream.receive() {
                    guard socket.write(chunk) else { break }
                }
                socket.finishWriting()
            }
        }
        socket.close()
    }

    static func loopback(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        return address
    }

    static func withSockaddr<T>(_ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body) }
    }

    private func withSockaddr<T>(_ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
        Self.withSockaddr(&address, body)
    }
}

final class VlanSocket: @unchecked Sendable {
    let fd: Int32
    let chunks: AsyncStream<Data>
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var cancelled = false
    private var closing = false

    init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var continuation: AsyncStream<Data>.Continuation?
        chunks = AsyncStream { continuation = $0 }
        let stream = continuation!
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak source] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let size = read(fd, &buffer, buffer.count)
            if size > 0 {
                stream.yield(Data(buffer[0..<size]))
            } else if size == 0 || (errno != EAGAIN && errno != EINTR) {
                source?.cancel()
            }
        }
        source.setCancelHandler { [weak self] in
            stream.finish()
            guard let self else { return }
            self.cancelled = true
            if self.closing { Darwin.close(fd) }
        }
        stream.onTermination = { [weak source] _ in source?.cancel() }
        self.source = source
        source.resume()
    }

    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let written = Darwin.write(fd, base, left)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                left -= written
                base += written
            }
            return true
        }
    }

    func finishWriting() { shutdown(fd, SHUT_WR) }

    func close() {
        queue.async {
            guard !self.closing else { return }
            self.closing = true
            if self.cancelled {
                Darwin.close(self.fd)
            } else {
                self.source?.cancel()
            }
        }
    }
}
