import CryptoKit
import Darwin
import Foundation

/// Snapshot metadata for a single save archive (aligned with `ss_meta` in `engine/dm/host/save_sync.c`).
public struct DMSyncSnapshot: Equatable, Sendable, Codable {
    public var hash: String?
    public var saved: Date?
    public var device: String?
    public var titleID: String?

    public init(hash: String?, saved: Date? = nil, device: String? = nil, titleID: String? = nil) {
        self.hash = hash
        self.saved = saved
        self.device = device
        self.titleID = titleID
    }

    public static let empty = DMSyncSnapshot(hash: nil)
}

/// Version snapshot of a single cloud archive captured at decision time to detect concurrent third-party writes before publishing (CR-08).
public struct DMSyncCloudVersion: Equatable, Sendable {
    public var exists: Bool
    public var archiveHash: String?
    public var rawFileSHA256: String?
    public var fileSize: UInt64?
    public var modificationDate: Date?

    public init(
        exists: Bool,
        archiveHash: String? = nil,
        rawFileSHA256: String? = nil,
        fileSize: UInt64? = nil,
        modificationDate: Date? = nil
    ) {
        self.exists = exists
        self.archiveHash = archiveHash
        self.rawFileSHA256 = rawFileSHA256
        self.fileSize = fileSize
        self.modificationDate = modificationDate
    }
}

/// Inspection result for a single cloud archive file (CR-07 + CODE-02: distinguishes undownloaded placeholders, unreadable paths, absence, corruption, and valid archives).
public enum DMSyncCloudInspection: Equatable, Sendable {
    case placeholder(reason: String)
    case unreadable(reason: String)
    case absent(version: DMSyncCloudVersion)
    case corrupt(version: DMSyncCloudVersion)
    case valid(result: DMSyncArchiveResult, version: DMSyncCloudVersion)
}

/// Unified cloud state model shared across UI and execution layers (CODE-02 + PLAN-02).
public enum SwitchCloudState: Equatable, Sendable {
    case disabled
    case configInvalid(reason: String)
    case absent
    case placeholder(reason: String)
    case unreadable(reason: String)
    case corrupt(rawFileSHA256: String?)
    case valid(rawHash: String, canonicalHash: String, saved: Date?, device: String?, files: Int, bytes: UInt64)

    public var isCloudEnabled: Bool {
        switch self {
        case .disabled, .configInvalid:
            return false
        case .absent, .placeholder, .unreadable, .corrupt, .valid:
            return true
        }
    }

    public var rawHash: String? {
        if case .valid(let raw, _, _, _, _, _) = self { return raw }
        return nil
    }

    public var canonicalHash: String? {
        if case .valid(_, let canonical, _, _, _, _) = self { return canonical }
        return nil
    }

    public var savedDate: Date? {
        if case .valid(_, _, let saved, _, _, _) = self { return saved }
        return nil
    }

    public var expectedEntityState: SwitchExpectedEntityState? {
        switch self {
        case .disabled, .configInvalid, .placeholder, .unreadable:
            return nil
        case .absent:
            return .absent
        case .corrupt(let rawSHA):
            return .corrupt(rawFileSHA256: rawSHA)
        case .valid(let rawHash, _, _, _, _, _):
            return .present(hash: rawHash)
        }
    }
}

/// Target direction bound to a manual overwrite operation (CODE-01 + PLAN-04).
public enum SwitchManualWriteDirection: String, Equatable, Sendable {
    case switchToCloud
    case cloudToSwitch
    case switchToLocal
    case localToSwitch
}

/// Existence and content version captured for one side at manual write confirmation (distinguishes absent, valid version, and corrupt originals A/B).
public enum SwitchExpectedEntityState: Equatable, Sendable {
    case absent
    case present(hash: String)
    case corrupt(rawFileSHA256: String?)
}

/// Immutable authorization snapshot for manual writes (CODE-01 + PLAN-04):
/// Binds direction, device/UID/title/slot/path/config generation, and both snapshots. Re-verified inside the save lock so any drift writes nothing.
public struct SwitchManualWriteAuthorization: Equatable, Sendable {
    public var direction: SwitchManualWriteDirection
    public var deviceID: String
    public var expectedUserUID: String?
    public var titleID: String
    public var slot: Int
    public var includeDevice: Bool
    public var localSavePath: String?
    public var cloudFilePath: String?
    public var configGeneration: UInt64
    public var expectedSwitchState: SwitchExpectedEntityState
    public var expectedCloudState: SwitchExpectedEntityState?
    public var expectedLocalState: SwitchExpectedEntityState?
    public var backupsRootPath: String?

    public init(
        direction: SwitchManualWriteDirection,
        deviceID: String,
        expectedUserUID: String? = nil,
        titleID: String,
        slot: Int,
        includeDevice: Bool,
        localSavePath: String? = nil,
        cloudFilePath: String? = nil,
        configGeneration: UInt64 = 0,
        expectedSwitchState: SwitchExpectedEntityState,
        expectedCloudState: SwitchExpectedEntityState? = nil,
        expectedLocalState: SwitchExpectedEntityState? = nil,
        backupsRootPath: String? = nil
    ) {
        self.direction = direction
        self.deviceID = deviceID.lowercased()
        self.expectedUserUID = expectedUserUID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.titleID = titleID.uppercased()
        self.slot = max(1, slot)
        self.includeDevice = includeDevice
        self.localSavePath = localSavePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        self.cloudFilePath = cloudFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        self.configGeneration = configGeneration
        self.expectedSwitchState = expectedSwitchState
        self.expectedCloudState = expectedCloudState
        self.expectedLocalState = expectedLocalState
        self.backupsRootPath = backupsRootPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }
}

/// Granular archive unpack errors distinguishing corrupt archives from healthy-archive disk I/O failures (CODE-06).
public enum DMSyncArchiveExtractError: Error, Equatable, Sendable {
    case corruptArchive(String)
    case ioFailed(String)
}

/// Outcome of a coordinated write to cloud storage (CR-08).
public enum DMSyncCoordinatedPublishResult: Equatable, Sendable {
    case published(DMSyncArchiveResult)
    case conflict(currentCloudHash: String?)
    case failed(String)
}

/// Result of packing or unpacking and verifying an archive.
public struct DMSyncArchiveResult: Equatable, Sendable {
    public var snapshot: DMSyncSnapshot
    public var files: Int
    public var bytes: UInt64
    public var hasSizeRecord: Bool
    public var hasDeviceSave: Bool
    /// Whether the archive contains macOS `guest-name` alias entries (CR-06).
    public var hasGuestNames: Bool
    /// Canonical hash obtained by rescanning with `guest-name` aliases restored on a case-sensitive filesystem (Switch). Equals `snapshot.hash` when there are no aliases (CR-06).
    public var canonicalNativeHash: String?

    public init(
        snapshot: DMSyncSnapshot,
        files: Int,
        bytes: UInt64,
        hasSizeRecord: Bool = false,
        hasDeviceSave: Bool = false,
        hasGuestNames: Bool = false,
        canonicalNativeHash: String? = nil
    ) {
        self.snapshot = snapshot
        self.files = files
        self.bytes = bytes
        self.hasSizeRecord = hasSizeRecord
        self.hasDeviceSave = hasDeviceSave
        self.hasGuestNames = hasGuestNames
        self.canonicalNativeHash = canonicalNativeHash ?? snapshot.hash
    }
}

/// Save quota record (`save.size` / `save_device.size`, corresponding to `DMSYNC1` `entry type == 3`).
public struct DMSyncSizeRecord: Equatable, Sendable {
    public var dataSize: Int64
    public var journalSize: Int64
    public var modifiedTime: Int64

    public init(dataSize: Int64, journalSize: Int64, modifiedTime: Int64 = 0) {
        self.dataSize = dataSize
        self.journalSize = journalSize
        self.modifiedTime = modifiedTime
    }

    public var canonicalText: String {
        "\(dataSize) \(journalSize)\n"
    }
}

/// Three-way save comparison outcome (aligned with `ss_decide` in `save_sync.c`, plus PLAN-07 symmetric confirmation when the cloud copy disappears after a baseline).
public enum ThreeWayOutcome: Equatable, Sendable {
    case same
    case onlyRemoteChanged
    case onlyLocalChanged
    case noRemoteSave
    case missingRemoteSave
    case missingLocalSave
    case bothChanged
    case unreadable

    public var requiresUserChoice: Bool {
        self == .bothChanged || self == .unreadable || self == .missingRemoteSave || self == .missingLocalSave
    }
}

public enum ThreeWaySync {
    public static func decide(
        local: DMSyncSnapshot,
        baseHash: String?,
        remote: DMSyncSnapshot?
    ) -> ThreeWayOutcome {
        guard let remote else { return .unreadable }
        let l = local.hash ?? ""
        let r = remote.hash ?? ""
        let b = baseHash ?? ""
        if r.isEmpty {
            if l.isEmpty { return .same }
            return b.isEmpty ? .noRemoteSave : .missingRemoteSave
        }
        if l == r { return .same }
        if l.isEmpty {
            return b.isEmpty ? .onlyRemoteChanged : .missingLocalSave
        }
        if !b.isEmpty && l == b { return .onlyRemoteChanged }
        if !b.isEmpty && r == b { return .onlyLocalChanged }
        return .bothChanged
    }
}

/// `DMSYNC1` codec byte-compatible with `engine/dm/host/save_sync.c` (supports `entry type == 1/2/3`).
public enum DMSyncArchive {
    public static let hashDigits = 32
    public static let maxArchiveEntries = 10_000
    public static let maxArchiveBytes: UInt64 = 512 * 1024 * 1024

    private static let headerBytes = 8 + 4 + 4 + hashDigits + 8 + 24 + 64 // 144
    private static let entryHeaderBytes = 24
    private static let chunkBytes = 1 << 16
    private static let magic = Array("DMSYNC1\n".utf8)
    private static let endMarker = Array("DMSYNCE\n".utf8)
    private static let guestAttr = "org.d2rmobile.guest-name"
    private static let saveFolders = ["save", "save_device"]
    private static let sizeFiles = ["save.size", "save_device.size"]

    // MARK: - `.size` record parsing and reading (aligned with `save_sync.c`)

    /// Parses `"<size> <journal>"`, requiring `size > 0`, `journal >= 0`, no NULs, no trailing non-whitespace, and length `< 128`.
    public static func parseSizeRecord(_ data: Data) -> (dataSize: Int64, journalSize: Int64)? {
        guard !data.isEmpty, data.count < 128, !data.contains(0) else { return nil }
        guard let str = String(bytes: data, encoding: .utf8) else { return nil }
        let bytes = Array(str.utf8)
        var i = 0
        func isASCIIWhitespace(_ b: UInt8) -> Bool {
            b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d || b == 0x0b || b == 0x0c
        }
        func skipWS() {
            while i < bytes.count && isASCIIWhitespace(bytes[i]) { i += 1 }
        }
        func parseSignedInt64() -> Int64? {
            skipWS()
            let start = i
            if i < bytes.count && (bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-")) {
                i += 1
            }
            let digitStart = i
            while i < bytes.count && bytes[i] >= UInt8(ascii: "0") && bytes[i] <= UInt8(ascii: "9") {
                i += 1
            }
            guard i > digitStart else { return nil }
            let token = String(decoding: bytes[start..<i], as: UTF8.self)
            return Int64(token)
        }

        guard let sizeVal = parseSignedInt64(), sizeVal > 0 else { return nil }
        guard i < bytes.count && isASCIIWhitespace(bytes[i]) else { return nil }
        guard let journalVal = parseSignedInt64(), journalVal >= 0 else { return nil }
        skipWS()
        guard i == bytes.count else { return nil }
        return (sizeVal, journalVal)
    }

    private enum SizeReadOutcome {
        case absentOrInvalid
        case loaded(DMSyncSizeRecord)
        case ioError
    }

    private static func readSizeRecord(at path: String) -> SizeReadOutcome {
        var st = stat()
        if lstat(path, &st) != 0 {
            return errno == ENOENT ? .absentOrInvalid : .ioError
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .absentOrInvalid }
        let fd = open(path, O_RDONLY)
        if fd < 0 {
            return errno == ENOENT ? .absentOrInvalid : .ioError
        }
        defer { close(fd) }
        var raw = [UInt8](repeating: 0, count: 128)
        var got = 0
        while got < raw.count {
            let k = raw.withUnsafeMutableBytes { buf -> ssize_t in
                guard let base = buf.baseAddress else { return -1 }
                return read(fd, base.advanced(by: got), buf.count - got)
            }
            if k < 0 {
                if errno == EINTR { continue }
                return .ioError
            }
            if k == 0 { break }
            got += Int(k)
        }
        if got == raw.count { return .absentOrInvalid }
        guard let parsed = parseSizeRecord(Data(raw.prefix(got))) else { return .absentOrInvalid }
        return .loaded(DMSyncSizeRecord(
            dataSize: parsed.dataSize,
            journalSize: parsed.journalSize,
            modifiedTime: Int64(st.st_mtimespec.tv_sec)
        ))
    }

    // MARK: - Local save scan (`ss_scan`)

    public static func scanLocal(save: URL, includeDevice: Bool = true) -> DMSyncArchiveResult? {
        var sha = SHA256()
        var entries: UInt32 = 0
        var files = 0
        var totalBytes: UInt64 = 0
        var newest: Int64 = 0
        var hasSizeRecord = false
        var hasDeviceSave = false
        let folderCount = includeDevice ? 2 : 1

        for index in 0..<folderCount {
            let folder = saveFolders[index]
            let dir = index == 0 ? save.path : save.path + "_device"
            guard let has = hasEntriesChecked(dir) else { return nil }
            guard has else { continue }
            let ok = walk(dir, folder) { abs, rel, st in
                guard entries < UInt32(maxArchiveEntries) else { return false }
                let isFile = (st.st_mode & S_IFMT) == S_IFREG
                var guest = [UInt8](repeating: 0, count: 1024)
                let gl = readGuestName(abs: abs, into: &guest)
                guard gl >= 0 else { return false }
                let pathBytes = Array(rel.utf8)
                guard pathBytes.count <= Int(UInt16.max), gl <= Int(UInt16.max) else { return false }
                let size = isFile ? UInt64(max(0, st.st_size)) : 0
                guard size <= maxArchiveBytes - totalBytes else { return false }
                var h = [UInt8](repeating: 0, count: 16)
                h[0] = isFile ? 2 : 1
                putLE(UInt16(pathBytes.count), into: &h, at: 2)
                putLE(UInt16(gl), into: &h, at: 4)
                putLE(size, into: &h, at: 8)
                sha.update(data: h)
                sha.update(data: pathBytes)
                if gl > 0 { sha.update(data: guest.prefix(gl)) }
                entries += 1
                if index == 1 { hasDeviceSave = true }
                guard isFile else { return true }
                guard streamFileIntoSHA(path: abs, size: size, sha: &sha) else { return false }
                files += 1
                totalBytes += size
                let mt = Int64(st.st_mtimespec.tv_sec)
                if mt > 0 { newest = max(newest, mt) }
                return true
            }
            guard ok else { return nil }
        }

        if files > 0 {
            for index in 0..<folderCount {
                let sp = sizeFilePath(save: save, index: index)
                switch readSizeRecord(at: sp) {
                case .ioError:
                    return nil
                case .absentOrInvalid:
                    continue
                case .loaded(let rec):
                    guard entries < UInt32(maxArchiveEntries) else { return nil }
                    let relBytes = Array(sizeFiles[index].utf8)
                    let payload = Array(rec.canonicalText.utf8)
                    var h = [UInt8](repeating: 0, count: 16)
                    h[0] = 3
                    putLE(UInt16(relBytes.count), into: &h, at: 2)
                    putLE(UInt16(0), into: &h, at: 4)
                    putLE(UInt64(payload.count), into: &h, at: 8)
                    sha.update(data: h)
                    sha.update(data: relBytes)
                    sha.update(data: payload)
                    entries += 1
                    if rec.modifiedTime > 0 { newest = max(newest, rec.modifiedTime) }
                    hasSizeRecord = true
                }
            }
        }

        guard files > 0 else {
            return DMSyncArchiveResult(snapshot: .empty, files: 0, bytes: 0, hasSizeRecord: false, hasDeviceSave: false)
        }
        let hash = digestHex(sha.finalize())
        let snapshot = DMSyncSnapshot(
            hash: hash,
            saved: newest > 0 ? Date(timeIntervalSince1970: TimeInterval(newest)) : nil
        )
        return DMSyncArchiveResult(
            snapshot: snapshot,
            files: files,
            bytes: totalBytes,
            hasSizeRecord: hasSizeRecord,
            hasDeviceSave: hasDeviceSave
        )
    }

    // MARK: - Pack and atomic write (`ss_pack`)

    @discardableResult
    public static func packSave(
        save: URL,
        titleID: String,
        device: String,
        to destination: URL,
        includeDevice: Bool = true,
        fileManager fm: FileManager = .default
    ) -> DMSyncArchiveResult? {
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil),
              let out = try? FileHandle(forWritingTo: destination) else {
            return nil
        }

        var sha = SHA256()
        var entries: UInt32 = 0
        var files = 0
        var totalBytes: UInt64 = 0
        var newest: Int64 = 0
        var hasSizeRecord = false
        var hasDeviceSave = false
        var failed = false
        let folderCount = includeDevice ? 2 : 1

        do {
            try out.write(contentsOf: Data(repeating: 0, count: headerBytes))
            for index in 0..<folderCount {
                let folder = saveFolders[index]
                let dir = index == 0 ? save.path : save.path + "_device"
                guard let has = hasEntriesChecked(dir) else {
                    failed = true
                    break
                }
                guard has else { continue }
                let ok = walk(dir, folder) { abs, rel, st in
                    guard entries < UInt32(maxArchiveEntries) else { return false }
                    let isFile = (st.st_mode & S_IFMT) == S_IFREG
                    var guest = [UInt8](repeating: 0, count: 1024)
                    let gl = readGuestName(abs: abs, into: &guest)
                    guard gl >= 0 else { return false }
                    let pathBytes = Array(rel.utf8)
                    guard pathBytes.count <= Int(UInt16.max), gl <= Int(UInt16.max) else { return false }
                    let size = isFile ? UInt64(max(0, st.st_size)) : 0
                    guard size <= maxArchiveBytes - totalBytes else { return false }
                    let mt = Int64(st.st_mtimespec.tv_sec)

                    var h = [UInt8](repeating: 0, count: entryHeaderBytes)
                    h[0] = isFile ? 2 : 1
                    putLE(UInt16(pathBytes.count), into: &h, at: 2)
                    putLE(UInt16(gl), into: &h, at: 4)
                    putLE(size, into: &h, at: 8)
                    putLE(mt, into: &h, at: 16)

                    sha.update(data: h.prefix(16))
                    sha.update(data: pathBytes)
                    if gl > 0 { sha.update(data: guest.prefix(gl)) }

                    do {
                        try out.write(contentsOf: Data(h))
                        try out.write(contentsOf: Data(pathBytes))
                        if gl > 0 { try out.write(contentsOf: Data(guest.prefix(gl))) }
                    } catch {
                        return false
                    }
                    entries += 1
                    if index == 1 { hasDeviceSave = true }
                    guard isFile else { return true }

                    guard let stream = InputStream(fileAtPath: abs) else { return false }
                    stream.open()
                    defer { stream.close() }
                    var remaining = size
                    var buffer = [UInt8](repeating: 0, count: chunkBytes)
                    while remaining > 0 {
                        let step = Int(min(UInt64(buffer.count), remaining))
                        let got = stream.read(&buffer, maxLength: step)
                        if got <= 0 { return false }
                        sha.update(data: buffer.prefix(got))
                        do {
                            try out.write(contentsOf: Data(buffer.prefix(got)))
                        } catch {
                            return false
                        }
                        remaining -= UInt64(got)
                    }
                    totalBytes += size
                    files += 1
                    if mt > 0 { newest = max(newest, mt) }
                    return true
                }
                if !ok {
                    failed = true
                    break
                }
            }

            if !failed && files > 0 {
                for index in 0..<folderCount {
                    let sp = sizeFilePath(save: save, index: index)
                    switch readSizeRecord(at: sp) {
                    case .ioError:
                        failed = true
                    case .absentOrInvalid:
                        continue
                    case .loaded(let rec):
                        guard entries < UInt32(maxArchiveEntries) else {
                            failed = true
                            break
                        }
                        let relBytes = Array(sizeFiles[index].utf8)
                        let payload = Array(rec.canonicalText.utf8)
                        var h = [UInt8](repeating: 0, count: entryHeaderBytes)
                        h[0] = 3
                        putLE(UInt16(relBytes.count), into: &h, at: 2)
                        putLE(UInt16(0), into: &h, at: 4)
                        putLE(UInt64(payload.count), into: &h, at: 8)
                        putLE(rec.modifiedTime, into: &h, at: 16)
                        sha.update(data: h.prefix(16))
                        sha.update(data: relBytes)
                        sha.update(data: payload)
                        try out.write(contentsOf: Data(h))
                        try out.write(contentsOf: Data(relBytes))
                        try out.write(contentsOf: Data(payload))
                        entries += 1
                        if rec.modifiedTime > 0 { newest = max(newest, rec.modifiedTime) }
                        hasSizeRecord = true
                    }
                    if failed { break }
                }
            }

            if !failed {
                try out.write(contentsOf: Data(endMarker))
                let hash = files > 0 ? digestHex(sha.finalize()) : ""
                var hdr = [UInt8](repeating: 0, count: headerBytes)
                for (i, b) in magic.enumerated() { hdr[i] = b }
                putLE(UInt32(1), into: &hdr, at: 8)
                putLE(entries, into: &hdr, at: 12)
                writeFixedCString(hash, into: &hdr, range: 16..<48, nullTerminated: false)
                putLE(newest, into: &hdr, at: 48)
                let upperTID = titleID.uppercased()
                writeFixedCString(upperTID, into: &hdr, range: 56..<80, nullTerminated: true)
                writeFixedCString(device, into: &hdr, range: 80..<144, nullTerminated: true)
                try out.seek(toOffset: 0)
                try out.write(contentsOf: Data(hdr))
                try out.synchronize()
                try out.close()
                let snapshot = DMSyncSnapshot(
                    hash: hash.isEmpty ? nil : hash,
                    saved: newest > 0 ? Date(timeIntervalSince1970: TimeInterval(newest)) : nil,
                    device: device.isEmpty ? nil : device,
                    titleID: upperTID.isEmpty ? nil : upperTID
                )
                return DMSyncArchiveResult(
                    snapshot: snapshot,
                    files: files,
                    bytes: totalBytes,
                    hasSizeRecord: hasSizeRecord,
                    hasDeviceSave: hasDeviceSave
                )
            }
        } catch {
            failed = true
        }
        try? out.close()
        try? fm.removeItem(at: destination)
        return nil
    }

    /// Atomically writes a single `save.dmsync` file using a `<destination>.<pid>.nosync` temp file and `rename()`.
    @discardableResult
    public static func writeAtomically(
        save: URL,
        titleID: String,
        device: String,
        to destination: URL,
        includeDevice: Bool = true,
        fileManager fm: FileManager = .default
    ) -> DMSyncArchiveResult? {
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let tempURL = URL(fileURLWithPath: "\(destination.path).\(getpid()).\(UUID().uuidString).nosync")
        guard let packed = packSave(
            save: save,
            titleID: titleID,
            device: device,
            to: tempURL,
            includeDevice: includeDevice,
            fileManager: fm
        ) else {
            return nil
        }
        if rename(tempURL.path, destination.path) != 0 {
            unlink(tempURL.path)
            return nil
        }
        return packed
    }

    /// Atomically publishes a verified `.dmsync` file to its destination (via same-volume `.nosync` copy and rename).
    @discardableResult
    public static func publishVerifiedArchive(
        from sourceURL: URL,
        to destinationURL: URL,
        expectedTitleID: String? = nil,
        fileManager fm: FileManager = .default
    ) -> DMSyncArchiveResult? {
        guard let verified = readArchive(at: sourceURL, into: nil, fileManager: fm) else { return nil }
        if let expectedTitleID,
           let foundTitle = verified.snapshot.titleID,
           !foundTitle.isEmpty,
           foundTitle.caseInsensitiveCompare(expectedTitleID) != .orderedSame {
            return nil
        }
        do {
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tempURL = URL(fileURLWithPath: "\(destinationURL.path).\(getpid()).\(UUID().uuidString).nosync")
            defer { unlink(tempURL.path) }
            try fm.copyItem(at: sourceURL, to: tempURL)
            if rename(tempURL.path, destinationURL.path) != 0 {
                return nil
            }
            return verified
        } catch {
            return nil
        }
    }

    /// Path to an iCloud placeholder file (`.<fileName>.icloud`).
    public static func iCloudPlaceholderURL(for cloudFile: URL) -> URL {
        cloudFile.deletingLastPathComponent()
            .appendingPathComponent(".\(cloudFile.lastPathComponent).icloud", isDirectory: false)
    }

    /// Inspects a single cloud `save.dmsync` file (CR-07):
    /// Triggers placeholder download with a bounded timeout. Unreachable directories, missing permissions, or unfinished placeholders return `.unreadable` instead of empty.
    public static func inspectCloudArchive(
        in cloudFolder: URL,
        cloudFile: URL,
        expectedTitleID: String? = nil,
        downloadTimeout: TimeInterval = 4.0,
        fileManager fm: FileManager = .default
    ) -> DMSyncCloudInspection {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cloudFolder.path, isDirectory: &isDir), isDir.boolValue else {
            return .unreadable(reason: "The cloud saves folder could not be reached on this device.")
        }
        guard access(cloudFolder.path, R_OK | X_OK) == 0 else {
            return .unreadable(reason: "The cloud saves folder is not readable.")
        }

        let parentDir = cloudFile.deletingLastPathComponent()
        var parentIsDir: ObjCBool = false
        if fm.fileExists(atPath: parentDir.path, isDirectory: &parentIsDir) {
            guard parentIsDir.boolValue, access(parentDir.path, R_OK | X_OK) == 0 else {
                return .unreadable(reason: "The game cloud save folder is not readable.")
            }
        }

        do {
            switch try CloudFileAccess.state(at: cloudFile, fileManager: fm) {
            case .absent: return .absent(version: DMSyncCloudVersion(exists: false))
            case .available: break
            case .downloading:
                CloudFileAccess.requestDownload(at: cloudFile, fileManager: fm)
                let deadline = ProcessInfo.processInfo.systemUptime + max(0, downloadTimeout)
                while try CloudFileAccess.state(at: cloudFile, fileManager: fm) != .available {
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    guard remaining > 0 else {
                        return .placeholder(reason: "The iCloud save placeholder is not downloaded yet.")
                    }
                    Thread.sleep(forTimeInterval: min(remaining, 0.05))
                }
            }
        } catch {
            return .unreadable(reason: error.localizedDescription)
        }
        guard access(cloudFile.path, R_OK) == 0 else {
            return .unreadable(reason: "The cloud save file is not readable.")
        }

        // Only corrupt bytes need a raw digest for explicit replacement authorization.
        guard let verified = readArchive(at: cloudFile, into: nil, fileManager: fm) else {
            let version = captureCloudVersion(at: cloudFile, fileManager: fm, rawDigest: true)
            guard version.rawFileSHA256 != nil,
                  (try? CloudFileAccess.state(at: cloudFile, fileManager: fm)) == .available,
                  readArchive(at: cloudFile, into: nil, fileManager: fm) == nil else {
                return .unreadable(reason: "The cloud save changed or became unavailable during inspection.")
            }
            return .corrupt(version: version)
        }
        if let expectedTitleID,
           let packedTitle = verified.snapshot.titleID,
           !packedTitle.isEmpty,
           packedTitle.caseInsensitiveCompare(expectedTitleID) != .orderedSame {
            return .unreadable(reason: "The cloud save file belongs to another game.")
        }
        var stampedVersion = captureCloudVersion(at: cloudFile, fileManager: fm, rawDigest: false)
        guard stampedVersion.exists else { return .unreadable(reason: "Cloud save disappeared during inspection.") }
        stampedVersion.archiveHash = verified.snapshot.hash
        return .valid(result: verified, version: stampedVersion)
    }

    /// Re-verifies the cloud version and publishes inside `NSFileCoordinator` (CR-08):
    /// If a third party creates, modifies, or evicts the cloud file during download, keeps both copies and returns `.conflict` instead of overwriting.
    public static func publishVerifiedArchiveCoordinated(
        from sourceURL: URL,
        to destinationURL: URL,
        cloudFolder: URL,
        expectedTitleID: String? = nil,
        expectedVersion: DMSyncCloudVersion,
        conflictCopyDestination: URL? = nil,
        shouldAbortBeforeWrite: (() -> Bool)? = nil,
        beforeReplace: ((URL) throws -> Void)? = nil,
        fileManager fm: FileManager = .default
    ) -> DMSyncCoordinatedPublishResult {
        guard let verified = readArchive(at: sourceURL, into: nil, fileManager: fm),
              let incomingHash = verified.snapshot.hash else {
            return .failed("Incoming DMSYNC1 archive failed verification.")
        }
        if let expectedTitleID,
           let foundTitle = verified.snapshot.titleID,
           !foundTitle.isEmpty,
           foundTitle.caseInsensitiveCompare(expectedTitleID) != .orderedSame {
            return .failed("Incoming archive TitleID mismatch.")
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cloudFolder.path, isDirectory: &isDir), isDir.boolValue,
              access(cloudFolder.path, R_OK | W_OK | X_OK) == 0 else {
            return .failed("The cloud saves folder is not writable.")
        }

        do {
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .failed("Could not create cloud game directory: \(error.localizedDescription)")
        }

        var coordError: NSError?
        var outcome: DMSyncCoordinatedPublishResult = .failed("File coordination did not execute.")
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: destinationURL, options: .forReplacing, error: &coordError) { coordinatedURL in
            guard let state = try? CloudFileAccess.state(at: coordinatedURL, fileManager: fm),
                  state != .downloading else {
                CloudFileAccess.requestDownload(at: coordinatedURL, fileManager: fm)
                preserveConflictCopy(from: sourceURL, to: conflictCopyDestination, fileManager: fm)
                outcome = .failed("Cloud save became an undownloaded iCloud placeholder during sync.")
                return
            }

            let existsNow = state == .available
            if !expectedVersion.exists {
                if existsNow {
                    let currentVerified = readArchive(at: coordinatedURL, into: nil, fileManager: fm)
                    let currentHash = currentVerified?.snapshot.hash
                    if currentHash == incomingHash {
                        outcome = .published(verified)
                        return
                    }
                    preserveConflictCopy(from: sourceURL, to: conflictCopyDestination, fileManager: fm)
                    outcome = .conflict(currentCloudHash: currentHash)
                    return
                }
            } else {
                if !existsNow {
                    preserveConflictCopy(from: sourceURL, to: conflictCopyDestination, fileManager: fm)
                    outcome = .conflict(currentCloudHash: nil)
                    return
                }
                let currentVerified = readArchive(at: coordinatedURL, into: nil, fileManager: fm)
                let currentHash = currentVerified?.snapshot.hash

                let unchanged: Bool = {
                    if let expectedHash = expectedVersion.archiveHash, let curHash = currentHash {
                        return expectedHash == curHash
                    }
                    // Compare strictly by raw file SHA-256 when the previous cloud copy was corrupt
                    if currentHash == nil, let expectedRaw = expectedVersion.rawFileSHA256 {
                        return expectedRaw == captureCloudVersion(at: coordinatedURL, fileManager: fm, rawDigest: true).rawFileSHA256
                    }
                    return false
                }()
                if currentHash == incomingHash {
                    outcome = .published(verified)
                    return
                }
                if !unchanged {
                    preserveConflictCopy(from: sourceURL, to: conflictCopyDestination, fileManager: fm)
                    outcome = .conflict(currentCloudHash: currentHash)
                    return
                }
            }

            if existsNow, let beforeReplace {
                do {
                    try beforeReplace(coordinatedURL)
                } catch {
                    outcome = .failed("Failed to back up existing cloud save before replacing: \(error.localizedDescription)")
                    return
                }
            }

            let tempURL = URL(fileURLWithPath: "\(coordinatedURL.path).\(getpid()).\(UUID().uuidString).nosync")
            do {
                try? fm.removeItem(at: tempURL)
                try fm.copyItem(at: sourceURL, to: tempURL)
                guard shouldAbortBeforeWrite?() != true else {
                    throw SwitchSyncError.operationCancelled("Sync cancelled before publishing cloud save.")
                }
                if rename(tempURL.path, coordinatedURL.path) != 0 {
                    unlink(tempURL.path)
                    outcome = .failed("Atomic rename of save.dmsync failed.")
                    return
                }
                outcome = .published(verified)
            } catch {
                try? fm.removeItem(at: tempURL)
                outcome = .failed("Failed to stage save.dmsync: \(error.localizedDescription)")
            }
        }

        if let coordError {
            return .failed("File coordination failed: \(coordError.localizedDescription)")
        }
        return outcome
    }

    private static func captureCloudVersion(at url: URL, fileManager fm: FileManager, rawDigest: Bool) -> DMSyncCloudVersion {
        guard fm.fileExists(atPath: url.path) else {
            return DMSyncCloudVersion(exists: false)
        }
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value
        let mtime = attrs?[.modificationDate] as? Date
        var sha = SHA256()
        var rawHex: String?
        if rawDigest, let stream = InputStream(url: url) {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: chunkBytes)
            var ok = true
            while true {
                let got = stream.read(&buf, maxLength: buf.count)
                if got < 0 { ok = false; break }
                if got == 0 { break }
                sha.update(data: buf.prefix(got))
            }
            if ok {
                rawHex = sha.finalize().map { String(format: "%02x", $0) }.joined()
            }
        }
        return DMSyncCloudVersion(
            exists: true,
            archiveHash: nil,
            rawFileSHA256: rawHex,
            fileSize: size,
            modificationDate: mtime
        )
    }

    private static func preserveConflictCopy(from sourceURL: URL, to conflictURL: URL?, fileManager fm: FileManager) {
        guard let conflictURL else { return }
        do {
            try fm.createDirectory(at: conflictURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: conflictURL)
            try fm.copyItem(at: sourceURL, to: conflictURL)
        } catch {
            // Keep the original sourceURL (relay.dmsync) as a fallback copy
        }
    }

    // MARK: - Verify and unpack (`ss_read`, supports `type == 1/2/3`)

    /// Strictly separates archive corruption from unpack disk I/O failures (CODE-06):
    /// Validates bytes, structure, and SHA-256 read-only before unpacking.
    /// A healthy archive that fails disk writes (mkdir/open/setxattr/write/close) throws `.ioFailed` and is never reported as corrupt.
    public static func extractVerifiedArchive(
        at bundleURL: URL,
        into targetRoot: URL,
        fileManager fm: FileManager = .default
    ) throws -> DMSyncArchiveResult {
        guard let verified = readArchive(at: bundleURL, into: nil, fileManager: fm) else {
            throw DMSyncArchiveExtractError.corruptArchive("DMSYNC1 archive failed integrity verification.")
        }
        guard verified.files > 0 else {
            throw DMSyncArchiveExtractError.corruptArchive("DMSYNC1 archive contains no save files.")
        }
        var ioFailureMessage: String?
        let extracted = readArchiveInternal(
            at: bundleURL,
            into: targetRoot,
            fileManager: fm,
            ioFailureOut: &ioFailureMessage
        )
        if let ioFailureMessage {
            throw DMSyncArchiveExtractError.ioFailed(ioFailureMessage)
        }
        guard let extracted, extracted.snapshot.hash == verified.snapshot.hash else {
            throw DMSyncArchiveExtractError.ioFailed("Archive extraction did not complete cleanly.")
        }
        return extracted
    }

    public static func readArchive(
        at bundleURL: URL,
        into targetRoot: URL?,
        fileManager fm: FileManager = .default
    ) -> DMSyncArchiveResult? {
        var ignoredIO: String?
        return readArchiveInternal(at: bundleURL, into: targetRoot, fileManager: fm, ioFailureOut: &ignoredIO)
    }

    private static func readArchiveInternal(
        at bundleURL: URL,
        into targetRoot: URL?,
        fileManager fm: FileManager,
        ioFailureOut: inout String?
    ) -> DMSyncArchiveResult? {
        guard let handle = try? FileHandle(forReadingFrom: bundleURL) else { return nil }
        defer { try? handle.close() }

        func fail(ioError: String? = nil) -> DMSyncArchiveResult? {
            if let ioError {
                ioFailureOut = ioError
            }
            if let targetRoot {
                for folder in saveFolders {
                    try? fm.removeItem(at: targetRoot.appendingPathComponent(folder, isDirectory: true))
                }
                for sf in sizeFiles {
                    try? fm.removeItem(at: targetRoot.appendingPathComponent(sf, isDirectory: false))
                }
            }
            return nil
        }

        guard let hdr = readExact(handle, count: headerBytes),
              Array(hdr.prefix(8)) == magic else { return fail() }
        let version = loadLE(UInt32.self, from: hdr, at: 8)
        let entryCount = loadLE(UInt32.self, from: hdr, at: 12)
        guard version == 1, entryCount <= UInt32(maxArchiveEntries) else { return fail() }

        let wantHash = readCString(hdr, range: 16..<48)
        let savedSec = loadLE(Int64.self, from: hdr, at: 48)
        let packedTitle = readCString(hdr, range: 56..<80)
        let device = readCString(hdr, range: 80..<144)

        if !wantHash.isEmpty {
            guard wantHash.count == hashDigits, isLowerHexString(wantHash) else { return fail() }
        }

        var sha = SHA256()
        var files = 0
        var usedBytes: UInt64 = 0
        var seenSizeMask: UInt32 = 0
        var hasDeviceSave = false
        var hasGuestNames = false
        struct NativeEntryRef {
            let kind: UInt8
            let logicalPath: String
            let payloadOffset: UInt64
            let size: UInt64
        }
        var nativeEntries: [NativeEntryRef] = []
        var nativeSizeEntries: [(relPath: String, payload: Data)] = []
        var seenSourcePaths: Set<String> = []
        var dirGuestMap: [String: String] = [:]
        var logicalDirTargets: Set<String> = []
        var logicalFileTargets: Set<String> = []
        var hostDirTargets: Set<String> = []
        var hostFileTargets: Set<String> = []

        for _ in 0..<entryCount {
            guard let eh = readExact(handle, count: entryHeaderBytes) else { return fail() }
            let kind = eh[0]
            let pathLen = Int(loadLE(UInt16.self, from: eh, at: 2))
            let guestLen = Int(loadLE(UInt16.self, from: eh, at: 4))
            let size = loadLE(UInt64.self, from: eh, at: 8)
            let mtime = loadLE(Int64.self, from: eh, at: 16)

            guard (kind == 1 || kind == 2 || kind == 3),
                  pathLen > 0, pathLen < Int(PATH_MAX),
                  guestLen <= 1024 else {
                return fail()
            }
            if kind == 1 && size != 0 { return fail() }
            if kind == 3 && (guestLen != 0 || size == 0 || size >= 128) { return fail() }
            if kind == 2 {
                guard size <= maxArchiveBytes - usedBytes else { return fail() }
                usedBytes += size
            }

            guard let pathData = readExact(handle, count: pathLen),
                  let guestData = readExact(handle, count: guestLen),
                  !pathData.contains(0),
                  let relPath = String(bytes: pathData, encoding: .utf8) else {
                return fail()
            }

            if kind == 3 {
                guard let sizeIndex = sizeFiles.firstIndex(of: relPath) else { return fail() }
                let bit = UInt32(1) << UInt32(sizeIndex)
                guard (seenSizeMask & bit) == 0 else { return fail() }
                guard let sizePayload = readExact(handle, count: Int(size)),
                      parseSizeRecord(sizePayload) != nil else {
                    return fail()
                }
                seenSizeMask |= bit
                sha.update(data: eh.prefix(16))
                sha.update(data: pathData)
                sha.update(data: sizePayload)
                nativeSizeEntries.append((relPath: relPath, payload: sizePayload))

                if let targetRoot {
                    do {
                        try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)
                    } catch {
                        return fail(ioError: "Failed to create directory for \(relPath): \(error.localizedDescription)")
                    }
                    let targetURL = targetRoot.appendingPathComponent(relPath, isDirectory: false)
                    let fd = open(targetURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
                    if fd < 0 {
                        let code = errno
                        return fail(ioError: "Failed to create \(relPath) (errno=\(code))")
                    }
                    let wroteOK = sizePayload.withUnsafeBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return true }
                        return writeAll(fd: fd, ptr: base, count: sizePayload.count)
                    }
                    // B11: Keep entry mtime as 0 (unknown) when <= 0 instead of falling back to savedSec, which may reflect container write time.
                    let effectiveMtime: Int64 = mtime > 0 ? mtime : 0
                    var times = [timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0), timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0)]
                    _ = futimens(fd, &times)
                    let closeRC = close(fd)
                    if !wroteOK || closeRC != 0 {
                        return fail(ioError: "Failed to write \(relPath)")
                    }
                }
                continue
            }

            guard isSafeArchivePath(relPath) else { return fail() }
            if relPath.hasPrefix("save_device/") { hasDeviceSave = true }

            // CR-13: Strictly validate guest names and build per-level mappings, checking duplicate sources, target collisions, and file/directory type conflicts.
            var guestName: String? = nil
            if guestLen > 0 {
                guard !guestData.contains(0),
                      let decodedGuest = String(bytes: guestData, encoding: .utf8),
                      isValidGuestName(decodedGuest) else {
                    return fail()
                }
                guestName = decodedGuest
            }
            guard seenSourcePaths.insert(relPath).inserted else { return fail() }

            let parts = relPath.split(separator: "/").map(String.init)
            var srcPrefix = parts[0]
            var logicalPrefix = parts[0]
            for idx in 1..<parts.count {
                let seg = parts[idx]
                let isLast = (idx == parts.count - 1)
                srcPrefix += "/" + seg
                if !isLast {
                    if let mapped = dirGuestMap[srcPrefix] {
                        logicalPrefix = mapped
                    } else {
                        logicalPrefix += "/" + seg
                    }
                    if logicalFileTargets.contains(logicalPrefix) || hostFileTargets.contains(srcPrefix) {
                        return fail()
                    }
                    logicalDirTargets.insert(logicalPrefix)
                    hostDirTargets.insert(srcPrefix)
                } else {
                    let finalSeg = guestName ?? seg
                    logicalPrefix += "/" + finalSeg
                    if kind == 1 {
                        if logicalFileTargets.contains(logicalPrefix) || logicalDirTargets.contains(logicalPrefix) {
                            return fail()
                        }
                        if hostFileTargets.contains(srcPrefix) || hostDirTargets.contains(srcPrefix) {
                            return fail()
                        }
                        logicalDirTargets.insert(logicalPrefix)
                        hostDirTargets.insert(srcPrefix)
                        dirGuestMap[srcPrefix] = logicalPrefix
                    } else {
                        if logicalFileTargets.contains(logicalPrefix) || logicalDirTargets.contains(logicalPrefix) {
                            return fail()
                        }
                        if hostFileTargets.contains(srcPrefix) || hostDirTargets.contains(srcPrefix) {
                            return fail()
                        }
                        logicalFileTargets.insert(logicalPrefix)
                        hostFileTargets.insert(srcPrefix)
                    }
                }
            }

            sha.update(data: eh.prefix(16))
            sha.update(data: pathData)
            if guestLen > 0 {
                hasGuestNames = true
                sha.update(data: guestData)
            }
            let payloadOffset = (try? handle.offset()) ?? 0
            nativeEntries.append(NativeEntryRef(
                kind: kind,
                logicalPath: logicalPrefix,
                payloadOffset: payloadOffset,
                size: size
            ))

            var outFD: Int32 = -1
            defer {
                if outFD >= 0 { close(outFD) }
            }

            if let targetRoot {
                let targetURL = targetRoot.appendingPathComponent(relPath, isDirectory: kind == 1)
                let targetPath = targetURL.path
                guard !hasSymlinkComponent(relPath: relPath, under: targetRoot) else {
                    return fail(ioError: "Refused symlink component while extracting \(relPath)")
                }
                if kind == 1 {
                    do {
                        try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                    } catch {
                        return fail(ioError: "Failed to create directory \(relPath): \(error.localizedDescription)")
                    }
                } else {
                    do {
                        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    } catch {
                        return fail(ioError: "Failed to create parent directory for \(relPath): \(error.localizedDescription)")
                    }
                    outFD = open(targetPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
                    if outFD < 0 {
                        let code = errno
                        return fail(ioError: "Failed to open \(relPath) for extraction (errno=\(code))")
                    }
                }
                if guestLen > 0 {
                    let rc = guestData.withUnsafeBytes { raw -> Int32 in
                        guard let base = raw.baseAddress else { return -1 }
                        return setxattr(targetPath, guestAttr, base, guestLen, 0, XATTR_NOFOLLOW)
                    }
                    if rc != 0 {
                        let code = errno
                        return fail(ioError: "Failed to set guest-name xattr on \(relPath) (errno=\(code))")
                    }
                }
            }

            var remaining = size
            while remaining > 0 {
                let step = Int(min(UInt64(chunkBytes), remaining))
                guard let chunk = readExact(handle, count: step) else { return fail() }
                sha.update(data: chunk)
                if outFD >= 0 {
                    let wroteOK = chunk.withUnsafeBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return true }
                        return writeAll(fd: outFD, ptr: base, count: step)
                    }
                    if !wroteOK {
                        return fail(ioError: "Failed to write extracted bytes for \(relPath)")
                    }
                }
                remaining -= UInt64(step)
            }

            if outFD >= 0 {
                // B11: Keep entry mtime as 0 (unknown) when <= 0 instead of falling back to savedSec, which may reflect container write time.
                let effectiveMtime: Int64 = mtime > 0 ? mtime : 0
                var times = [timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0), timespec(tv_sec: time_t(effectiveMtime), tv_nsec: 0)]
                _ = futimens(outFD, &times)
                let closeRC = close(outFD)
                outFD = -1
                if closeRC != 0 {
                    return fail(ioError: "Failed to close extracted file \(relPath)")
                }
            }

            if kind == 2 {
                files += 1
            }
        }

        // Align with save_sync.c: reject archives containing only .size records and no regular files
        if seenSizeMask != 0 && files == 0 {
            return fail()
        }

        guard let tail = readExact(handle, count: endMarker.count),
              Array(tail) == endMarker else {
            return fail()
        }
        do {
            if let extra = try handle.read(upToCount: 1), !extra.isEmpty {
                return fail()
            }
        } catch {
            return fail()
        }

        let computed = files > 0 ? digestHex(sha.finalize()) : ""
        guard computed == wantHash else { return fail() }

        // CR-06: When guest-name aliases are present, recompute the canonical guest-free hash in case-sensitive native traversal order (matching dmsync.cpp).
        let canonicalNativeHash: String?
        if files == 0 {
            canonicalNativeHash = nil
        } else if !hasGuestNames {
            canonicalNativeHash = computed
        } else {
            func compareNativeWalkOrder(_ a: NativeEntryRef, _ b: NativeEntryRef) -> Bool {
                let aIsDev = a.logicalPath.hasPrefix("save_device/")
                let bIsDev = b.logicalPath.hasPrefix("save_device/")
                if aIsDev != bIsDev { return !aIsDev }
                let aParts = a.logicalPath.split(separator: "/").map(String.init)
                let bParts = b.logicalPath.split(separator: "/").map(String.init)
                let common = min(aParts.count, bParts.count)
                for i in 0..<common {
                    if aParts[i] != bParts[i] {
                        return aParts[i].utf8.lexicographicallyPrecedes(bParts[i].utf8)
                    }
                }
                return aParts.count < bParts.count
            }
            var nativeSHA = SHA256()
            for entry in nativeEntries.sorted(by: compareNativeWalkOrder) {
                let pathBytes = Array(entry.logicalPath.utf8)
                var nh = [UInt8](repeating: 0, count: 16)
                nh[0] = entry.kind
                putLE(UInt16(pathBytes.count), into: &nh, at: 2)
                putLE(UInt16(0), into: &nh, at: 4)
                putLE(entry.size, into: &nh, at: 8)
                nativeSHA.update(data: nh)
                nativeSHA.update(data: pathBytes)
                if entry.kind == 2, entry.size > 0 {
                    guard (try? handle.seek(toOffset: entry.payloadOffset)) != nil else { return fail() }
                    var rem = entry.size
                    while rem > 0 {
                        let step = Int(min(UInt64(chunkBytes), rem))
                        guard let chunk = readExact(handle, count: step) else { return fail() }
                        nativeSHA.update(data: chunk)
                        rem -= UInt64(step)
                    }
                }
            }
            for sizeName in sizeFiles {
                if let sz = nativeSizeEntries.first(where: { $0.relPath == sizeName }) {
                    let pathBytes = Array(sz.relPath.utf8)
                    var nh = [UInt8](repeating: 0, count: 16)
                    nh[0] = 3
                    putLE(UInt16(pathBytes.count), into: &nh, at: 2)
                    putLE(UInt16(0), into: &nh, at: 4)
                    putLE(UInt64(sz.payload.count), into: &nh, at: 8)
                    nativeSHA.update(data: nh)
                    nativeSHA.update(data: pathBytes)
                    nativeSHA.update(data: sz.payload)
                }
            }
            canonicalNativeHash = digestHex(nativeSHA.finalize())
        }

        let snapshot = DMSyncSnapshot(
            hash: computed.isEmpty ? nil : computed,
            saved: savedSec > 0 ? Date(timeIntervalSince1970: TimeInterval(savedSec)) : nil,
            device: device.isEmpty ? nil : device,
            titleID: packedTitle.isEmpty ? nil : packedTitle
        )
        return DMSyncArchiveResult(
            snapshot: snapshot,
            files: files,
            bytes: usedBytes,
            hasSizeRecord: seenSizeMask != 0,
            hasDeviceSave: hasDeviceSave,
            hasGuestNames: hasGuestNames,
            canonicalNativeHash: canonicalNativeHash
        )
    }

    /// Quickly reads the `DMSYNC1` header and verifies the trailing `DMSYNCE\n` marker.
    public static func inspectHeader(at fileURL: URL) -> DMSyncSnapshot? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        guard let head = readExact(handle, count: headerBytes),
              Array(head.prefix(8)) == magic,
              loadLE(UInt32.self, from: head, at: 8) == 1,
              let fileSize = try? handle.seekToEnd(),
              fileSize >= UInt64(headerBytes + endMarker.count) else {
            return nil
        }
        try? handle.seek(toOffset: fileSize - UInt64(endMarker.count))
        guard let tail = readExact(handle, count: endMarker.count),
              Array(tail) == endMarker else {
            return nil
        }
        let hash = readCString(head, range: 16..<48)
        let savedSec = loadLE(Int64.self, from: head, at: 48)
        let title = readCString(head, range: 56..<80)
        let device = readCString(head, range: 80..<144)
        return DMSyncSnapshot(
            hash: hash.isEmpty ? nil : hash,
            saved: savedSec > 0 ? Date(timeIntervalSince1970: TimeInterval(savedSec)) : nil,
            device: device.isEmpty ? nil : device,
            titleID: title.isEmpty ? nil : title
        )
    }

    public static func isIgnoredSaveName<S: StringProtocol>(_ name: S) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._")
    }

    public static func isSafeArchivePath(_ path: String) -> Bool {
        guard path.hasPrefix("save/") || path.hasPrefix("save_device/") else { return false }
        if path.contains("\\") || path.contains(":") || path.hasSuffix("/") { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." || isIgnoredSaveName(part) { return false }
        }
        return true
    }

    public static func isValidGuestName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 1024 else { return false }
        if name == "." || name == ".." || isIgnoredSaveName(name) { return false }
        return !name.contains("/") && !name.contains("\\") && !name.contains(":") && !name.contains("\0")
    }

    public static func isLowerHexString<S: StringProtocol>(_ s: S) -> Bool {
        s.allSatisfy { ch in
            guard let ascii = ch.asciiValue else { return false }
            return (ascii >= UInt8(ascii: "0") && ascii <= UInt8(ascii: "9"))
                || (ascii >= UInt8(ascii: "a") && ascii <= UInt8(ascii: "f"))
        }
    }

    // MARK: - Internal helpers

    private static func sizeFilePath(save: URL, index: Int) -> String {
        index == 0 ? (save.path + ".size") : (save.path + "_device.size")
    }

    private static func readGuestName(abs: String, into buffer: inout [UInt8]) -> Int {
        let gl = getxattr(abs, guestAttr, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        if gl < 0 {
            return errno == ENOATTR ? 0 : -1
        }
        return Int(gl)
    }

    private static func streamFileIntoSHA(path: String, size: UInt64, sha: inout SHA256) -> Bool {
        guard let stream = InputStream(fileAtPath: path) else { return false }
        stream.open()
        defer { stream.close() }
        var remaining = size
        var buffer = [UInt8](repeating: 0, count: chunkBytes)
        while remaining > 0 {
            let step = Int(min(UInt64(buffer.count), remaining))
            let got = stream.read(&buffer, maxLength: step)
            if got <= 0 { return false }
            sha.update(data: buffer.prefix(got))
            remaining -= UInt64(got)
        }
        return true
    }

    private static func digestHex(_ digest: SHA256.Digest) -> String {
        digest.prefix(hashDigits / 2).map { String(format: "%02x", $0) }.joined()
    }

    private static func hasSymlinkComponent(relPath: String, under root: URL) -> Bool {
        var cur = root
        for part in relPath.split(separator: "/") {
            cur = cur.appendingPathComponent(String(part))
            var st = stat()
            if lstat(cur.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return true
            }
        }
        return false
    }

    private static func namesInByteOrder(_ dir: String) -> [String]? {
        guard let d = opendir(dir) else { return nil }
        defer { closedir(d) }
        var out: [[UInt8]] = []
        while true {
            errno = 0
            guard let e = readdir(d) else {
                if errno != 0 { return nil }
                break
            }
            let name = withUnsafeBytes(of: e.pointee.d_name) { raw in
                Array(raw.prefix(Int(e.pointee.d_namlen)))
            }
            if name == [46] || name == [46, 46] { continue }
            out.append(name)
        }
        return out.sorted { $0.lexicographicallyPrecedes($1) }.map { String(decoding: $0, as: UTF8.self) }
    }

    private static func hasEntriesChecked(_ dir: String) -> Bool? {
        if let list = namesInByteOrder(dir) {
            return list.contains { !isIgnoredSaveName($0) }
        }
        return errno == ENOENT ? false : nil
    }

    private static func walk(_ abs: String, _ rel: String, _ visit: (String, String, stat) -> Bool) -> Bool {
        guard let list = namesInByteOrder(abs) else { return false }
        for name in list where !isIgnoredSaveName(name) {
            let a = abs + "/" + name
            let r = rel + "/" + name
            var st = stat()
            guard lstat(a, &st) == 0 else { return false }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                guard visit(a, r, st), walk(a, r, visit) else { return false }
            case S_IFREG:
                guard visit(a, r, st) else { return false }
            default:
                continue
            }
        }
        return true
    }

    private static func putLE<T: FixedWidthInteger>(_ value: T, into bytes: inout [UInt8], at offset: Int) {
        withUnsafeBytes(of: value.littleEndian) { raw in
            for (i, b) in raw.enumerated() {
                bytes[offset + i] = b
            }
        }
    }

    private static func loadLE<T: FixedWidthInteger>(_ type: T.Type, from data: Data, at offset: Int) -> T {
        var value: T = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + MemoryLayout<T>.size))
        }
        return T(littleEndian: value)
    }

    private static func writeFixedCString(_ string: String, into bytes: inout [UInt8], range: Range<Int>, nullTerminated: Bool) {
        let maxCount = nullTerminated ? max(0, range.count - 1) : range.count
        let utf8 = Array(string.utf8.prefix(maxCount))
        for (i, b) in utf8.enumerated() {
            bytes[range.lowerBound + i] = b
        }
    }

    private static func readCString(_ data: Data, range: Range<Int>) -> String {
        let slice = data.subdata(in: range).prefix { $0 != 0 }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func readExact(_ handle: FileHandle, count: Int) -> Data? {
        if count == 0 { return Data() }
        guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    private static func writeAll(fd: Int32, ptr: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = write(fd, ptr.advanced(by: offset), count - offset)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}
