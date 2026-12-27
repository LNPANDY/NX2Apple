import Darwin
import Foundation

/// Switch device information discovered over LAN or Personal Hotspot.
public struct DiscoveredSwitch: Equatable, Sendable, Identifiable {
    public var id: String { deviceID }
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var host: String
    public var tcpPort: UInt16
    public var runningTitle: String
    public var generation: UInt64
    public var paused: Bool
    public var discoveredAt: Date
    public var probeNonce: String?

    /// Probe nonces and receive times are transport details, not changes to the device.
    public func hasSameState(as other: DiscoveredSwitch?) -> Bool {
        guard let other else { return false }
        return deviceID.caseInsensitiveCompare(other.deviceID) == .orderedSame
            && host == other.host && tcpPort == other.tcpPort
            && runningTitle == other.runningTitle && paused == other.paused
            && generation == other.generation && deviceName == other.deviceName && model == other.model
    }

    /// Ignore a late TCP completion if discovery has already moved to a new network or game.
    public static func stillCurrent(_ snapshot: DiscoveredSwitch?, current: DiscoveredSwitch?) -> Bool {
        guard let snapshot else { return current == nil }
        return snapshot.hasSameState(as: current)
    }

    public var activeTitle: String? {
        let title = runningTitle.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return title.isEmpty ? nil : title
    }

    /// Generation also changes on server restart, recovery and pushes. It cannot identify a title.
    public func hasUnobservedGenerationBump(
        after previous: DiscoveredSwitch?,
        persistedGeneration: UInt64? = nil
    ) -> Bool {
        guard !paused, activeTitle == nil else { return false }
        if let previous {
            return previous.activeTitle == nil && generation > previous.generation
        }
        if let persistedGeneration {
            return generation > persistedGeneration
        }
        return false
    }

    public func idleRecheck(after previous: DiscoveredSwitch?, lastPlayed: String?) -> String? {
        guard hasUnobservedGenerationBump(after: previous) else { return nil }
        return lastPlayed
    }

    public init(
        deviceID: String,
        deviceName: String,
        model: String,
        host: String,
        tcpPort: UInt16,
        runningTitle: String,
        generation: UInt64,
        paused: Bool,
        discoveredAt: Date = Date(),
        probeNonce: String? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.host = host
        self.tcpPort = tcpPort
        self.runningTitle = runningTitle
        self.generation = generation
        self.paused = paused
        self.discoveredAt = discoveredAt
        self.probeNonce = probeNonce
    }
}

/// LAN discovery supporting passive UDP beacon broadcasts and active unicast UDP probes (optimized for iOS Personal Hotspot `172.20.10.x`).
public enum LanDiscovery {
    /// Generates active probe targets for the default iOS Personal Hotspot `/28` subnet (`172.20.10.2` to `172.20.10.14`).
    public static func hotspotProbeHosts(subnetPrefix: String = "172.20.10") -> [String] {
        (2...14).map { "\(subnetPrefix).\($0)" }
    }

    /// Builds deduplicated probe targets from known IPs, hotspot `172.20.10.2..14`, dynamic hotspot subnets, and custom hosts.
    public static func buildProbeTargets(
        knownHosts: [String] = [],
        includeHotspotRange: Bool = true,
        extraHosts: [String] = []
    ) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        func appendUnique(_ host: String) {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            out.append(trimmed)
        }
        knownHosts.forEach(appendUnique)
        extraHosts.forEach(appendUnique)
        if includeHotspotRange {
            hotspotProbeHosts().forEach(appendUnique)
            localHotspotProbeHosts().forEach(appendUnique)
        }
        return out
    }

    /// Enumerates unicast probe hosts on small active local hotspot interfaces (such as iOS `bridge100`) to cover non-default subnets.
    public static func localHotspotProbeHosts() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }

        var seen: Set<String> = []
        var out: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor?.pointee {
            cursor = ifa.ifa_next
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addrPtr = ifa.ifa_addr,
                  addrPtr.pointee.sa_family == sa_family_t(AF_INET),
                  let maskPtr = ifa.ifa_netmask,
                  maskPtr.pointee.sa_family == sa_family_t(AF_INET),
                  let namePtr = ifa.ifa_name else {
                continue
            }
            let ifName = String(cString: namePtr)
            let ipHostOrder = UInt32(bigEndian: addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            let maskHostOrder = UInt32(bigEndian: maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
            let isHotspotPrefix = (ipHostOrder & 0xFFFF_FF00) == 0xAC14_0A00 // 172.20.10.x
            guard ifName.hasPrefix("bridge") || isHotspotPrefix else { continue }
            let network = ipHostOrder & maskHostOrder
            let broadcast = network | (~maskHostOrder)
            let hostCount = broadcast > network ? Int(broadcast - network) : 0
            // Enumerate only /26 or smaller hotspot subnets to avoid flooding large networks
            guard hostCount >= 2 && hostCount <= 64 else { continue }
            for offset in 1..<hostCount {
                let candidate = network + UInt32(offset)
                if candidate == ipHostOrder { continue }
                let str = ipString(from: in_addr(s_addr: candidate.bigEndian))
                if !str.isEmpty, seen.insert(str).inserted {
                    out.append(str)
                }
            }
        }
        return out
    }

    /// Runs one LAN discovery pass, optionally broadcasting and unicasting probes and collecting `NXSYNCB1` replies until `timeout`.
    public static func discover(
        udpPort: UInt16 = NXSyncConstants.defaultUDPPort,
        probeHosts: [String] = hotspotProbeHosts(),
        sendBroadcastProbe: Bool = true,
        bindListenPort: Bool = false,
        timeout: TimeInterval = 1.6
    ) -> [DiscoveredSwitch] {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        var localAddr = sockaddr_in()
        localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        localAddr.sin_family = sa_family_t(AF_INET)
        localAddr.sin_port = bindListenPort ? udpPort.bigEndian : 0
        localAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindOK = withUnsafePointer(to: &localAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        if !bindOK && bindListenPort {
            // Fall back to an ephemeral port if the discovery port is already in use so unicast probes still run
            localAddr.sin_port = 0
            _ = withUnsafePointer(to: &localAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        let probeNonce = LinkAuth.lowerHex(from: LinkAuth.randomBytes(count: 8))
        let probe = DiscoveryProbe(probeNonce: probeNonce)
        let probeData = try? JSONEncoder().encode(probe)
        let broadcastTargets: [String] = {
            guard sendBroadcastProbe else { return [] }
            var list = localBroadcastAddresses()
            if !list.contains("255.255.255.255") { list.append("255.255.255.255") }
            return list
        }()
        func emitProbes() {
            guard let probeData else { return }
            for bcast in broadcastTargets {
                sendDatagram(fd: fd, data: probeData, host: bcast, port: udpPort)
            }
            for host in probeHosts {
                sendDatagram(fd: fd, data: probeData, host: host, port: udpPort)
            }
        }
        emitProbes()

        let start = ProcessInfo.processInfo.systemUptime
        let deadline = start + max(0.05, timeout)
        let retrySchedule: [TimeInterval] = [0.35, 0.85]
        var nextRetryIndex = 0
        var byDeviceID: [String: DiscoveredSwitch] = [:]
        var recvBuf = [UInt8](repeating: 0, count: 1024)
        let decoder = JSONDecoder()

        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let remaining = deadline - now
            if remaining <= 0 { break }
            if nextRetryIndex < retrySchedule.count,
               now - start >= retrySchedule[nextRetryIndex],
               remaining > 0.15 {
                nextRetryIndex += 1
                emitProbes()
            }
            let waitMS = Int32(max(1, min(100, Int(remaining * 1000))))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, waitMS)
            if rc == 0 || (rc < 0 && errno == EINTR) { continue }
            guard rc > 0, (pfd.revents & Int16(POLLIN)) != 0 else { break }

            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = recvBuf.withUnsafeMutableBytes { raw -> ssize_t in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &from) { fromPtr in
                    fromPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(fd, base, raw.count, 0, sa, &fromLen)
                    }
                }
            }
            guard n > 0 else { continue }

            let data = Data(recvBuf.prefix(Int(n)))
            guard let beacon = try? decoder.decode(DiscoveryBeacon.self, from: data),
                  beacon.magic == NXSyncConstants.beaconMagic,
                  beacon.proto == NXSyncConstants.protocolVersion,
                  beacon.hasValidEndpointAndTitle,
                  beacon.probeNonce == nil || beacon.probeNonce == probeNonce else {
                continue
            }

            let host = ipString(from: from.sin_addr)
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
            byDeviceID[beacon.deviceID.lowercased()] = item
        }

        return byDeviceID.values.sorted { $0.deviceID < $1.deviceID }
    }

    private static func sendDatagram(fd: Int32, data: Data, host: String, port: UInt16) {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else { return }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = Darwin.sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Enumerates directed broadcast addresses on active IPv4 LAN interfaces (e.g. `192.168.31.255`) so multi-NIC Macs route broadcasts properly.
    public static func localBroadcastAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }

        var seen: Set<String> = []
        var out: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor?.pointee {
            cursor = ifa.ifa_next
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  (flags & IFF_BROADCAST) != 0,
                  let addrPtr = ifa.ifa_addr,
                  addrPtr.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            var bcastAddr: in_addr?
            if let dstPtr = ifa.ifa_dstaddr, dstPtr.pointee.sa_family == sa_family_t(AF_INET) {
                let sin = dstPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                bcastAddr = sin.sin_addr
            } else if let maskPtr = ifa.ifa_netmask, maskPtr.pointee.sa_family == sa_family_t(AF_INET) {
                let ip = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                let mask = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                bcastAddr = in_addr(s_addr: (ip & mask) | (~mask))
            }
            if let bcastAddr {
                let str = ipString(from: bcastAddr)
                if !str.isEmpty, str != "0.0.0.0", seen.insert(str).inserted {
                    out.append(str)
                }
            }
        }
        return out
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

extension DiscoveryBeacon {
    var hasValidEndpointAndTitle: Bool {
        tcpPort != 0 && deviceID.utf8.count == 16 && DMSyncArchive.isLowerHexString(deviceID.lowercased())
            && (runningTitle.isEmpty || (runningTitle.utf8.count == 16 && DMSyncArchive.isLowerHexString(runningTitle.lowercased())))
    }
}
