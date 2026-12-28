import Foundation

/// `NXSYNC1` LAN sync protocol constants.
public enum NXSyncConstants {
    public static let protocolVersion: UInt32 = 1
    public static let defaultUDPPort: UInt16 = 45871
    public static let defaultTCPPort: UInt16 = 45872
    public static let frameMagic: [UInt8] = Array("NXS1".utf8)
    public static let frameHeaderBytes = 16
    public static let maxFramePayload: UInt32 = 1024 * 1024
    public static let chunkSize = 65_536
    public static let beaconMagic = "NXSYNCB1"
    public static let probeMagic = "NXSYNCP1"
    public static let authAlgorithmHMACSHA256 = "hmac-sha256"
    public static let authPrefixC2S = "NXSYNC1-AUTH-C2S"
    public static let authPrefixS2C = "NXSYNC1-AUTH-S2C"
}

/// Protocol message types matching `switch-sync/PROTOCOL.md` and C++ `MsgType`.
public enum NXSyncMessageType: UInt16, Sendable, Equatable {
    case hello = 0x0001
    case challenge = 0x0002
    case auth = 0x0003
    case authOK = 0x0004

    case pairRequest = 0x0005
    case pairRequestResp = 0x0006
    case pairStatus = 0x0007
    case pairStatusResp = 0x0008
    case pairCancel = 0x0009
    case pairCancelResp = 0x000A

    case getInfo = 0x0010
    case infoResp = 0x0011
    case querySaves = 0x0012
    case querySavesResp = 0x0013

    case pullSave = 0x0020
    case pullSaveMeta = 0x0021
    case dataChunk = 0x0022
    case pullSaveDone = 0x0023

    case pushSaveBegin = 0x0030
    case pushSaveReady = 0x0031
    case pushSaveCommit = 0x0032
    case pushSaveOK = 0x0033

    case error = 0x00FF
}

public struct NXSyncFrameFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public static let endOfStream = NXSyncFrameFlags(rawValue: 1 << 0)
}

/// Fixed 16-byte little-endian frame header.
public struct NXSyncFrameHeader: Equatable, Sendable {
    public var type: NXSyncMessageType
    public var flags: NXSyncFrameFlags
    public var seq: UInt32
    public var payloadLength: UInt32

    public init(type: NXSyncMessageType, flags: NXSyncFrameFlags = [], seq: UInt32, payloadLength: UInt32) {
        self.type = type
        self.flags = flags
        self.seq = seq
        self.payloadLength = payloadLength
    }

    public func encode() -> Data {
        var bytes = [UInt8](repeating: 0, count: NXSyncConstants.frameHeaderBytes)
        for (i, b) in NXSyncConstants.frameMagic.enumerated() { bytes[i] = b }
        Self.putLE(type.rawValue, into: &bytes, at: 4)
        Self.putLE(flags.rawValue, into: &bytes, at: 6)
        Self.putLE(seq, into: &bytes, at: 8)
        Self.putLE(payloadLength, into: &bytes, at: 12)
        return Data(bytes)
    }

    public static func decode(_ data: Data) -> NXSyncFrameHeader? {
        guard data.count == NXSyncConstants.frameHeaderBytes else { return nil }
        guard Array(data.prefix(4)) == NXSyncConstants.frameMagic else { return nil }
        let rawType = loadLE(UInt16.self, from: data, at: 4)
        guard let msgType = NXSyncMessageType(rawValue: rawType) else { return nil }
        let rawFlags = loadLE(UInt16.self, from: data, at: 6)
        let seq = loadLE(UInt32.self, from: data, at: 8)
        let len = loadLE(UInt32.self, from: data, at: 12)
        guard len <= NXSyncConstants.maxFramePayload else { return nil }
        return NXSyncFrameHeader(
            type: msgType,
            flags: NXSyncFrameFlags(rawValue: rawFlags),
            seq: seq,
            payloadLength: len
        )
    }

    private static func putLE<T: FixedWidthInteger>(_ value: T, into bytes: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            for (i, b) in raw.enumerated() { bytes[offset + i] = b }
        }
    }

    private static func loadLE<T: FixedWidthInteger>(_ type: T.Type, from data: Data, at offset: Int) -> T {
        var value: T = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: value)
    }
}

// MARK: - Discovery and RPC JSON payload models

public struct DiscoveryProbe: Codable, Equatable, Sendable {
    public var magic: String
    public var proto: UInt32
    public var probeNonce: String

    enum CodingKeys: String, CodingKey {
        case magic
        case proto
        case probeNonce = "probe_nonce"
    }

    public init(probeNonce: String) {
        self.magic = NXSyncConstants.probeMagic
        self.proto = NXSyncConstants.protocolVersion
        self.probeNonce = probeNonce
    }
}

public struct DiscoveryBeacon: Codable, Equatable, Sendable {
    public var magic: String
    public var proto: UInt32
    public var tcpPort: UInt16
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var runningTitle: String
    public var generation: UInt64
    public var paused: Bool
    public var probeNonce: String?

    enum CodingKeys: String, CodingKey {
        case magic
        case proto
        case tcpPort = "tcp_port"
        case deviceID = "device_id"
        case deviceName = "device_name"
        case model
        case runningTitle = "running_title"
        case generation
        case paused
        case probeNonce = "probe_nonce"
    }

    public init(
        tcpPort: UInt16 = NXSyncConstants.defaultTCPPort,
        deviceID: String,
        deviceName: String,
        model: String,
        runningTitle: String = "",
        generation: UInt64 = 1,
        paused: Bool = false,
        probeNonce: String? = nil
    ) {
        self.magic = NXSyncConstants.beaconMagic
        self.proto = NXSyncConstants.protocolVersion
        self.tcpPort = tcpPort
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.runningTitle = runningTitle
        self.generation = generation
        self.paused = paused
        self.probeNonce = probeNonce
    }
}

public struct HelloPayload: Codable, Equatable, Sendable {
    public var `protocol`: UInt32
    public var authAlg: String
    public var clientName: String
    public var clientNonce: String

    enum CodingKeys: String, CodingKey {
        case `protocol` = "protocol"
        case authAlg = "auth_alg"
        case clientName = "client_name"
        case clientNonce = "client_nonce"
    }

    public init(clientName: String, clientNonce: String) {
        self.`protocol` = NXSyncConstants.protocolVersion
        self.authAlg = NXSyncConstants.authAlgorithmHMACSHA256
        self.clientName = clientName
        self.clientNonce = clientNonce
    }
}

public struct ChallengePayload: Codable, Equatable, Sendable {
    public var `protocol`: UInt32
    public var authAlg: String
    public var serverNonce: String
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var runningTitle: String
    public var generation: UInt64

    enum CodingKeys: String, CodingKey {
        case `protocol` = "protocol"
        case authAlg = "auth_alg"
        case serverNonce = "server_nonce"
        case deviceID = "device_id"
        case deviceName = "device_name"
        case model
        case runningTitle = "running_title"
        case generation
    }

    public init(
        protocol version: UInt32 = NXSyncConstants.protocolVersion,
        authAlg: String = NXSyncConstants.authAlgorithmHMACSHA256,
        serverNonce: String,
        deviceID: String,
        deviceName: String,
        model: String,
        runningTitle: String,
        generation: UInt64
    ) {
        self.`protocol` = version
        self.authAlg = authAlg
        self.serverNonce = serverNonce
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.runningTitle = runningTitle
        self.generation = generation
    }
}

public struct AuthPayload: Codable, Equatable, Sendable {
    public var clientMAC: String
    enum CodingKeys: String, CodingKey { case clientMAC = "client_mac" }
    public init(clientMAC: String) { self.clientMAC = clientMAC }
}

public struct AuthOKPayload: Codable, Equatable, Sendable {
    public var serverMAC: String
    public var deviceID: String
    public var generation: UInt64

    enum CodingKeys: String, CodingKey {
        case serverMAC = "server_mac"
        case deviceID = "device_id"
        case generation
    }

    public init(serverMAC: String, deviceID: String, generation: UInt64) {
        self.serverMAC = serverMAC
        self.deviceID = deviceID
        self.generation = generation
    }
}

public struct ErrorPayload: Codable, Equatable, Sendable {
    public var code: String
    public var message: String
    public var currentHash: String?

    enum CodingKeys: String, CodingKey {
        case code
        case message
        case currentHash = "current_hash"
    }

    public init(code: String, message: String, currentHash: String? = nil) {
        self.code = code
        self.message = message
        self.currentHash = currentHash
    }
}

public struct SwitchUser: Codable, Equatable, Sendable {
    public var index: Int
    public var uid: String
    public var name: String

    public init(index: Int, uid: String, name: String) {
        self.index = index
        self.uid = uid
        self.name = name
    }
}

public struct DeviceInfoResponse: Codable, Equatable, Sendable {
    public var deviceID: String
    public var deviceName: String
    public var model: String
    public var runningTitle: String
    public var generation: UInt64
    public var paused: Bool
    public var `protocol`: UInt32
    public var maxArchiveBytes: UInt64
    public var users: [SwitchUser]

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case deviceName = "device_name"
        case model
        case runningTitle = "running_title"
        case generation
        case paused
        case `protocol` = "protocol"
        case maxArchiveBytes = "max_archive_bytes"
        case users
    }

    public init(
        deviceID: String,
        deviceName: String,
        model: String,
        runningTitle: String,
        generation: UInt64,
        paused: Bool,
        protocol version: UInt32 = NXSyncConstants.protocolVersion,
        maxArchiveBytes: UInt64 = DMSyncArchive.maxArchiveBytes,
        users: [SwitchUser]
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.runningTitle = runningTitle
        self.generation = generation
        self.paused = paused
        self.`protocol` = version
        self.maxArchiveBytes = maxArchiveBytes
        self.users = users
    }
}

public struct QuerySavesRequest: Codable, Equatable, Sendable {
    public var userUID: String
    public var includeDevice: Bool
    public var titleIDs: [String]

    enum CodingKeys: String, CodingKey {
        case userUID = "user_uid"
        case includeDevice = "include_device"
        case titleIDs = "title_ids"
    }

    public init(userUID: String = "", includeDevice: Bool = true, titleIDs: [String]) {
        self.userUID = userUID
        self.includeDevice = includeDevice
        self.titleIDs = titleIDs.map { $0.uppercased() }
    }
}

public struct SaveStatusItem: Codable, Equatable, Sendable {
    public var titleID: String
    public var exists: Bool
    public var busy: Bool
    public var hash: String
    public var saved: Int64
    public var size: UInt64
    public var files: UInt32
    public var hasDeviceSave: Bool
    public var hasSizeRecord: Bool
    public var error: String

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case exists
        case busy
        case hash
        case saved
        case size
        case files
        case hasDeviceSave = "has_device_save"
        case hasSizeRecord = "has_size_record"
        case error
    }

    public init(
        titleID: String,
        exists: Bool,
        busy: Bool,
        hash: String,
        saved: Int64,
        size: UInt64,
        files: UInt32,
        hasDeviceSave: Bool = false,
        hasSizeRecord: Bool = false,
        error: String = ""
    ) {
        self.titleID = titleID
        self.exists = exists
        self.busy = busy
        self.hash = hash
        self.saved = saved
        self.size = size
        self.files = files
        self.hasDeviceSave = hasDeviceSave
        self.hasSizeRecord = hasSizeRecord
        self.error = error
    }

    public var snapshot: DMSyncSnapshot {
        DMSyncSnapshot(
            hash: hash.isEmpty ? nil : hash,
            saved: saved > 0 ? Date(timeIntervalSince1970: TimeInterval(saved)) : nil,
            titleID: titleID
        )
    }
}

public struct QuerySavesResponse: Codable, Equatable, Sendable {
    public var runningTitle: String
    public var generation: UInt64
    public var paused: Bool?
    public var items: [SaveStatusItem]

    enum CodingKeys: String, CodingKey {
        case runningTitle = "running_title"
        case generation
        case paused
        case items
    }

    public init(runningTitle: String, generation: UInt64, paused: Bool? = nil, items: [SaveStatusItem]) {
        self.runningTitle = runningTitle
        self.generation = generation
        self.paused = paused
        self.items = items
    }
}

public struct PullSaveRequest: Codable, Equatable, Sendable {
    public var titleID: String
    public var userUID: String
    public var includeDevice: Bool
    /// Optional purpose tag: `"backup"` marks a read-only pre-push backup so the Switch separates transient progress from final sync results.
    public var purpose: String?

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case userUID = "user_uid"
        case includeDevice = "include_device"
        case purpose
    }

    public init(titleID: String, userUID: String = "", includeDevice: Bool = true, purpose: String? = nil) {
        self.titleID = titleID.uppercased()
        self.userUID = userUID
        self.includeDevice = includeDevice
        self.purpose = purpose
    }
}

public struct PullSaveMeta: Codable, Equatable, Sendable {
    public var titleID: String
    public var hash: String
    public var saved: Int64
    public var files: UInt32
    public var archiveBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case hash
        case saved
        case files
        case archiveBytes = "archive_bytes"
    }

    public init(titleID: String, hash: String, saved: Int64, files: UInt32, archiveBytes: UInt64) {
        self.titleID = titleID
        self.hash = hash
        self.saved = saved
        self.files = files
        self.archiveBytes = archiveBytes
    }
}

public struct PullSaveDone: Codable, Equatable, Sendable {
    public var hash: String
    public var archiveBytes: UInt64
    public var generation: UInt64

    enum CodingKeys: String, CodingKey {
        case hash
        case archiveBytes = "archive_bytes"
        case generation
    }

    public init(hash: String, archiveBytes: UInt64, generation: UInt64) {
        self.hash = hash
        self.archiveBytes = archiveBytes
        self.generation = generation
    }
}

public struct PushSaveBegin: Codable, Equatable, Sendable {
    public var titleID: String
    public var userUID: String
    public var includeDevice: Bool
    public var expectedHash: String
    public var archiveHash: String
    public var archiveBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case titleID = "title_id"
        case userUID = "user_uid"
        case includeDevice = "include_device"
        case expectedHash = "expected_hash"
        case archiveHash = "archive_hash"
        case archiveBytes = "archive_bytes"
    }

    public init(
        titleID: String,
        userUID: String = "",
        includeDevice: Bool = true,
        expectedHash: String,
        archiveHash: String,
        archiveBytes: UInt64
    ) {
        self.titleID = titleID.uppercased()
        self.userUID = userUID
        self.includeDevice = includeDevice
        self.expectedHash = expectedHash
        self.archiveHash = archiveHash
        self.archiveBytes = archiveBytes
    }
}

public struct PushSaveReady: Codable, Equatable, Sendable {
    public var chunkSize: UInt32
    enum CodingKeys: String, CodingKey { case chunkSize = "chunk_size" }
    public init(chunkSize: UInt32 = UInt32(NXSyncConstants.chunkSize)) { self.chunkSize = chunkSize }
}

public struct PushSaveCommit: Codable, Equatable, Sendable {
    public var archiveHash: String
    public var archiveBytes: UInt64
    public var canonicalHash: String?

    enum CodingKeys: String, CodingKey {
        case archiveHash = "archive_hash"
        case archiveBytes = "archive_bytes"
        case canonicalHash = "canonical_hash"
    }

    public init(archiveHash: String, archiveBytes: UInt64, canonicalHash: String? = nil) {
        self.archiveHash = archiveHash
        self.archiveBytes = archiveBytes
        self.canonicalHash = canonicalHash
    }
}

public struct PushSaveOK: Codable, Equatable, Sendable {
    public var hash: String
    public var generation: UInt64

    public init(hash: String, generation: UInt64) {
        self.hash = hash
        self.generation = generation
    }
}

// MARK: - WarpPoint v2 encrypted pairing payloads (X25519 + HKDF-SHA256 + ChaCha20-Poly1305 IETF, no plaintext fallback)

public struct PairRequestPayload: Codable, Equatable, Sendable {
    public var clientName: String
    public var clientPlatform: String
    public var requestID: String
    public var clientPubkeyHex: String

    enum CodingKeys: String, CodingKey {
        case clientName = "client_name"
        case clientPlatform = "client_platform"
        case requestID = "request_id"
        case clientPubkeyHex = "client_pubkey_hex"
    }

    public init(clientName: String, clientPlatform: String, requestID: String, clientPubkeyHex: String) {
        self.clientName = clientName
        self.clientPlatform = clientPlatform
        self.requestID = requestID
        self.clientPubkeyHex = clientPubkeyHex
    }
}

public struct PairRequestResponse: Codable, Equatable, Sendable {
    public var status: String
    public var `protocol`: UInt32?
    public var serverPubkeyHex: String?
    public var deviceID: String?
    public var deviceName: String?
    public var model: String?
    public var tcpPort: UInt16?
    public var expiresInSec: UInt64?

    enum CodingKeys: String, CodingKey {
        case status
        case `protocol` = "protocol"
        case serverPubkeyHex = "server_pubkey_hex"
        case deviceID = "device_id"
        case deviceName = "device_name"
        case model
        case tcpPort = "tcp_port"
        case expiresInSec = "expires_in_sec"
    }

    public init(
        status: String,
        protocol version: UInt32? = 2,
        serverPubkeyHex: String? = nil,
        deviceID: String? = nil,
        deviceName: String? = nil,
        model: String? = nil,
        tcpPort: UInt16? = nil,
        expiresInSec: UInt64? = nil
    ) {
        self.status = status
        self.`protocol` = version
        self.serverPubkeyHex = serverPubkeyHex
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.model = model
        self.tcpPort = tcpPort
        self.expiresInSec = expiresInSec
    }
}

public struct PairStatusPayload: Codable, Equatable, Sendable {
    public var requestID: String

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
    }

    public init(requestID: String) {
        self.requestID = requestID
    }
}

public struct PairStatusResponse: Codable, Equatable, Sendable {
    public var status: String
    public var `protocol`: UInt32?
    public var expiresInSec: UInt64?
    public var deviceID: String?
    public var nonceHex: String?
    public var ciphertextHex: String?

    enum CodingKeys: String, CodingKey {
        case status
        case `protocol` = "protocol"
        case expiresInSec = "expires_in_sec"
        case deviceID = "device_id"
        case nonceHex = "nonce_hex"
        case ciphertextHex = "ciphertext_hex"
    }

    public init(
        status: String,
        protocol version: UInt32? = 2,
        expiresInSec: UInt64? = nil,
        deviceID: String? = nil,
        nonceHex: String? = nil,
        ciphertextHex: String? = nil
    ) {
        self.status = status
        self.`protocol` = version
        self.expiresInSec = expiresInSec
        self.deviceID = deviceID
        self.nonceHex = nonceHex
        self.ciphertextHex = ciphertextHex
    }
}

public struct PairCancelPayload: Codable, Equatable, Sendable {
    public var requestID: String

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
    }

    public init(requestID: String) {
        self.requestID = requestID
    }
}

public struct PairCancelResponse: Codable, Equatable, Sendable {
    public var status: String

    public init(status: String) {
        self.status = status
    }
}
