import Compression
import CryptoKit
import Darwin
import Foundation

/// Metadata extracted from a `shader_lib` folder or `.img` (`DMROMFS1` archive) matching `dm/tools/shader_lib.py`.
package struct ShaderLibraryStamp: Equatable, Sendable {
    package var exists: Bool
    package var hasLibrary: Bool
    package var hasLeftOutPulling: Bool
    package var gameID: String?
    package var inputsDigest: String?

    package init(
        exists: Bool = false,
        hasLibrary: Bool = false,
        hasLeftOutPulling: Bool = false,
        gameID: String? = nil,
        inputsDigest: String? = nil
    ) {
        self.exists = exists
        self.hasLibrary = hasLibrary
        self.hasLeftOutPulling = hasLeftOutPulling
        self.gameID = gameID
        self.inputsDigest = inputsDigest
    }
}

extension RefreshPrecheck {
    private static let inputTables = [
        "shader_facts.tsv",
        "shader_map.tsv",
        "shader_map.tsv.conflicts.tsv",
        "shader_pairs.tsv",
        "pso_pairs.tsv",
        "bf_want.tsv",
        "geo_mesh.tsv",
        "geo_pairs.tsv",
    ]
    private static let romfsHeaderSize: UInt64 = 32
    private static let romfsEntrySize: UInt64 = 24
    private static let romfsHeaderMagic: [UInt8] = Array("DMROMFS1".utf8)
    private static let maxIndexBytes: UInt64 = 64 * 1024 * 1024

    private static let generatedInputTables: Set<String> = [
        "shader_facts.tsv",
        "shader_map.tsv",
        "shader_map.tsv.conflicts.tsv",
        "shader_pairs.tsv",
        "pso_pairs.tsv",
        "bf_want.tsv",
        "geo_pairs.tsv",
    ]
    private static let emptyPlaceholderText = "# empty table placeholder\n"
    private static let emptyChainPlaceholderText = "# empty table placeholder"

    // MARK: - Profile inputs digest (`dm/gfx/tools/dmsh_chain.py --inputs`)

    /// Computes the 12-hex-digit shader inputs digest identical to `dm/gfx/tools/dmsh_chain.py:inputs(g)`.
    /// When `fallbackTablesDir` is supplied, generated tables missing from `profileDir` (e.g. post-9b1d34a8 profiles)
    /// fall back to `fallbackTablesDir` (typically `<seedDir>/shader/tables`).
    package static func computeProfileInputsDigest(
        profileDir: String,
        fallbackTablesDir: String? = nil,
        fm: FileManager = .default
    ) -> String? {
        let gameTSVPath = profileDir + "/game.tsv"
        guard let gameText = try? String(contentsOfFile: gameTSVPath, encoding: .utf8) else {
            return nil
        }
        var h = SHA256()
        for table in inputTables {
            h.update(data: Data(("game/" + table + "\0").utf8))
            let tablePath = profileDir + "/" + table
            if let data = readInputTableBytes(atPath: tablePath, fm: fm, allowPlaceholder: true) {
                h.update(data: data)
            } else if let fallbackTablesDir, !fallbackTablesDir.isEmpty,
                      generatedInputTables.contains(table),
                      let fbData = readInputTableBytes(atPath: fallbackTablesDir + "/" + table, fm: fm, allowPlaceholder: false) {
                h.update(data: fbData)
            } else {
                h.update(data: Data("missing".utf8))
            }
            h.update(data: Data([0]))
        }

        if let manifestText = readPSOManifestText(profileDir: profileDir, fm: fm) {
            struct Pair: Hashable, Comparable {
                let v: String
                let g: String
                static func < (lhs: Pair, rhs: Pair) -> Bool {
                    if lhs.v != rhs.v { return lhs.v < rhs.v }
                    return lhs.g < rhs.g
                }
            }
            var pairs = Set<Pair>()
            for rawLine in manifestText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
                if cols.first == "G", cols.count >= 3, !cols[1].isEmpty, !cols[2].isEmpty {
                    pairs.insert(Pair(v: String(cols[1].prefix(16)), g: String(cols[2].prefix(16))))
                }
            }
            if !pairs.isEmpty {
                h.update(data: Data("game/pso_manifest.tsv G\0".utf8))
                let serialized = pairs.sorted().map { "\($0.v)\t\($0.g)\n" }.joined()
                h.update(data: Data(serialized.utf8))
                h.update(data: Data([0]))
            }
        }

        var profileRowsText = ""
        for rawLine in gameText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if line.drop(while: { $0.isWhitespace }).hasPrefix("#") { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard let first = cols.first else { continue }
            let key = first.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.hasPrefix("nvn_") || key.hasPrefix("shader_") {
                let vals = cols.dropFirst().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                profileRowsText += key + "\t" + vals.joined(separator: "\t") + "\n"
            }
        }
        h.update(data: Data(profileRowsText.utf8))

        let digest = h.finalize()
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func readInputTableBytes(atPath path: String, fm: FileManager, allowPlaceholder: Bool) -> Data? {
        guard !isSymlinkPath(path, fm: fm),
              let data = regularFileContents(atPath: path, fm: fm) else {
            return nil
        }
        if !allowPlaceholder && isEmptyTablePlaceholderData(data) {
            return nil
        }
        return data
    }

    private static func readPSOManifestText(profileDir: String, fm: FileManager) -> String? {
        let gzPath = profileDir + "/pso_manifest.tsv.gz"
        if !isSymlinkPath(gzPath, fm: fm),
           let gzData = regularFileContents(atPath: gzPath, fm: fm),
           let plain = decompressGzip(gzData) {
            return String(decoding: plain, as: UTF8.self)
        }
        let tsvPath = profileDir + "/pso_manifest.tsv"
        guard !isSymlinkPath(tsvPath, fm: fm),
              let plain = regularFileContents(atPath: tsvPath, fm: fm) else {
            return nil
        }
        return String(decoding: plain, as: UTF8.self)
    }

    private static func decompressGzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        if bytes.count < 18 || bytes[0] != 0x1F || bytes[1] != 0x8B || bytes[2] != 0x08 {
            return data
        }
        let flg = bytes[3]
        var offset = 10
        if (flg & 0x04) != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if (flg & 0x08) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flg & 0x10) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flg & 0x02) != 0 {
            offset += 2
        }
        guard offset + 8 <= bytes.count else { return nil }
        let payloadEnd = bytes.count - 8
        guard offset < payloadEnd else { return nil }
        let compressedSlice = Data(bytes[offset..<payloadEnd])

        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(
            dst_ptr: dummy, dst_size: 0,
            src_ptr: UnsafePointer(dummy), src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }

        let chunkLen = 65_536
        let maxOutBytes = 64 * 1024 * 1024
        let dstBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkLen)
        defer { dstBuf.deallocate() }

        var result = Data()
        let ok = compressedSlice.withUnsafeBytes { rawIn -> Bool in
            guard let baseIn = rawIn.bindMemory(to: UInt8.self).baseAddress else { return false }
            stream.src_ptr = baseIn
            stream.src_size = compressedSlice.count
            while true {
                stream.dst_ptr = dstBuf
                stream.dst_size = chunkLen
                let st = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkLen - stream.dst_size
                if produced > 0 {
                    if result.count + produced > maxOutBytes { return false }
                    result.append(dstBuf, count: produced)
                }
                if st == COMPRESSION_STATUS_END { return true }
                if st == COMPRESSION_STATUS_ERROR { return false }
                if stream.src_size == 0 && produced == 0 { return false }
            }
        }
        return ok ? result : nil
    }

    // MARK: - Shader library inspection (`dm/tools/shader_lib.py` + `dm/tools/romfs.py`)

    /// Reads `inputs.tsv`, `_bp_left_out`, and `*_b.metallib` presence from a `b-<chain>` folder or `.img` archive.
    package static func readShaderLibraryStamp(
        parentDir: String,
        chain: String,
        isMultiProgram: Bool = false,
        fm: FileManager = .default
    ) -> ShaderLibraryStamp {
        let norm = normalizeChain(chain) ?? chain
        let tag = "b-" + norm
        let primary = readSingleShaderLib(basePath: parentDir + "/" + tag, fm: fm)
        if primary.exists { return primary }
        if isMultiProgram {
            let p0 = readSingleShaderLib(basePath: parentDir + "/p0/" + tag, fm: fm)
            if p0.exists { return p0 }
        }
        return ShaderLibraryStamp()
    }

    static func readSingleShaderLib(basePath: String, fm: FileManager) -> ShaderLibraryStamp {
        let folder = basePath.hasSuffix(".img") ? String(basePath.dropLast(4)) : basePath
        let image = folder + ".img"
        let folderStampPath = folder + "/inputs.tsv"

        // Matches `shader_lib.view`: prefer `.img` unless folder has `inputs.tsv`.
        if fm.fileExists(atPath: image) && !fm.fileExists(atPath: folderStampPath) {
            return readShaderLibImage(path: image)
        }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue {
            return readShaderLibFolder(path: folder, fm: fm)
        }
        if fm.fileExists(atPath: image) {
            return readShaderLibImage(path: image)
        }
        return ShaderLibraryStamp()
    }

    private static func readShaderLibFolder(path: String, fm: FileManager) -> ShaderLibraryStamp {
        guard let entries = try? fm.contentsOfDirectory(atPath: path) else {
            return ShaderLibraryStamp()
        }
        var hasLib = false
        var hasLeftOut = false
        for name in entries where !name.hasPrefix(".") && !name.contains(".tmp") {
            if name.hasSuffix("_b.metallib") { hasLib = true }
            if name == "_bp_left_out" { hasLeftOut = true }
        }
        let stampText = try? String(contentsOfFile: path + "/inputs.tsv", encoding: .utf8)
        let parsed: (gameID: String?, inputsDigest: String?) = stampText.map(parseInputsTSV) ?? (nil, nil)
        return ShaderLibraryStamp(
            exists: true,
            hasLibrary: hasLib,
            hasLeftOutPulling: hasLeftOut,
            gameID: parsed.gameID,
            inputsDigest: parsed.inputsDigest
        )
    }

    private static func readShaderLibImage(path: String) -> ShaderLibraryStamp {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return ShaderLibraryStamp() }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= Int64(romfsHeaderSize) else {
            return ShaderLibraryStamp()
        }
        let fileSize = UInt64(st.st_size)
        var head = [UInt8](repeating: 0, count: Int(romfsHeaderSize))
        guard preadInto(fd: fd, buffer: &head, count: Int(romfsHeaderSize), offset: 0),
              Array(head[0..<8]) == romfsHeaderMagic else {
            return ShaderLibraryStamp()
        }

        let ioff = readUInt64LE(head, at: 8)
        let isz = readUInt64LE(head, at: 16)
        let count = readUInt64LE(head, at: 24)
        guard count > 0, count <= UInt64(UInt32.max),
              ioff >= romfsHeaderSize, ioff <= fileSize,
              isz <= fileSize - ioff, isz <= maxIndexBytes,
              count <= isz / romfsEntrySize else {
            return ShaderLibraryStamp()
        }

        var index = [UInt8](repeating: 0, count: Int(isz))
        guard preadInto(fd: fd, buffer: &index, count: Int(isz), offset: ioff) else {
            return ShaderLibraryStamp()
        }

        let poolOffset = Int(count * romfsEntrySize)
        var hasLib = false
        var hasLeftOut = false
        var gameID: String?
        var inputsDigest: String?

        for k in 1..<Int(count) {
            let base = k * Int(romfsEntrySize)
            let dataOff = readUInt64LE(index, at: base)
            let dataSize = readUInt64LE(index, at: base + 8)
            let nameOff = Int(readUInt32LE(index, at: base + 16))
            let nameLen = Int(readUInt16LE(index, at: base + 20))
            let entryType = index[base + 22]

            guard entryType == 1,
                  nameOff <= index.count - poolOffset,
                  nameLen <= index.count - poolOffset - nameOff,
                  dataOff >= romfsHeaderSize, dataOff <= ioff,
                  dataSize <= ioff - dataOff else {
                continue
            }

            let nameSlice = index[(poolOffset + nameOff)..<(poolOffset + nameOff + nameLen)]
            let name = String(decoding: nameSlice, as: UTF8.self)
            if name.hasSuffix("_b.metallib") { hasLib = true }
            if name == "_bp_left_out" { hasLeftOut = true }
            if name == "inputs.tsv", dataSize <= 65536 {
                var buf = [UInt8](repeating: 0, count: Int(dataSize))
                if preadInto(fd: fd, buffer: &buf, count: Int(dataSize), offset: dataOff) {
                    let text = String(decoding: buf, as: UTF8.self)
                    let parsed = parseInputsTSV(text)
                    gameID = parsed.gameID
                    inputsDigest = parsed.inputsDigest
                }
            }
        }

        return ShaderLibraryStamp(
            exists: true,
            hasLibrary: hasLib,
            hasLeftOutPulling: hasLeftOut,
            gameID: gameID,
            inputsDigest: inputsDigest
        )
    }

    private static func parseInputsTSV(_ text: String) -> (gameID: String?, inputsDigest: String?) {
        var gameID: String?
        var inputsDigest: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let parts = trimmed.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let val = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if key == "game" && !val.isEmpty { gameID = val }
            if key == "inputs" && !val.isEmpty { inputsDigest = val }
        }
        return (gameID, inputsDigest)
    }

    private static func readUInt16LE(_ b: [UInt8], at i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    private static func readUInt32LE(_ b: [UInt8], at i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    private static func readUInt64LE(_ b: [UInt8], at i: Int) -> UInt64 {
        UInt64(readUInt32LE(b, at: i)) | (UInt64(readUInt32LE(b, at: i + 4)) << 32)
    }

    private static func preadInto(fd: Int32, buffer: inout [UInt8], count: Int, offset: UInt64) -> Bool {
        guard count >= 0,
              count <= buffer.count,
              offset <= UInt64(Int64.max),
              UInt64(count) <= UInt64(Int64.max) - offset else {
            return false
        }
        var got = 0
        while got < count {
            let rc = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(fd, base.advanced(by: got), count - got, off_t(offset + UInt64(got)))
            }
            if rc < 0 {
                if errno == EINTR { continue }
                return false
            }
            if rc == 0 { return false }
            got += rc
        }
        return true
    }

    // MARK: - Split tables & shader/pkg validation (`build_seed.py` & `build_seed_hooks.py`)

    package enum ShaderPkgInspectionResult: Equatable, Sendable {
        case ok
        case emptyPkg
        case unkeyed
        case missingShaderMap
        case mapMismatch
        case missingBins
        case staleShaderMap
        case missingFacts
        case missingPairs
    }

    private struct ParsedShaderMapInfo {
        let keys: Set<String>
        let referencedBins: [String]
        let digest: String
    }

    package static func isEmptyTablePlaceholderData(_ data: Data) -> Bool {
        guard data.count <= 128, let text = String(data: data, encoding: .utf8) else {
            return false
        }
        return text == emptyPlaceholderText
    }

    package static func isTableFilePresent(_ path: String, fm: FileManager = .default) -> Bool {
        guard !path.isEmpty, !isSymlinkPath(path, fm: fm),
              let data = regularFileContents(atPath: path, fm: fm),
              !data.isEmpty,
              !isEmptyTablePlaceholderData(data) else {
            return false
        }
        return true
    }

    package static func isChainTablePopulated(_ path: String, fm: FileManager = .default) -> Bool {
        guard !path.isEmpty, !isSymlinkPath(path, fm: fm),
              let data = regularFileContents(atPath: path, fm: fm),
              !data.isEmpty,
              !isEmptyTablePlaceholderData(data) else {
            return false
        }
        let text = String(decoding: data, as: UTF8.self)
        let firstLine = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if firstLine.hasPrefix("# chain ") { return true }
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if rawLine.hasPrefix("package\tindex\tstage\t") || rawLine.hasPrefix("dm_ctl_sha16\tchosen_pc\t") { continue }
            return true
        }
        return false
    }

    private static func isSymlinkPath(_ path: String, fm: FileManager) -> Bool {
        (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
    }

    private static func regularFileContents(atPath path: String, fm: FileManager) -> Data? {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        return fm.contents(atPath: path)
    }

    private static func parseShaderMap(atPath path: String, fm: FileManager) -> ParsedShaderMapInfo? {
        guard !path.isEmpty, !isSymlinkPath(path, fm: fm),
              let data = regularFileContents(atPath: path, fm: fm),
              !data.isEmpty, !isEmptyTablePlaceholderData(data) else {
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
        var bins = Set<String>()
        var keys = Set<String>()
        var hasDataRow = false
        var hasher = SHA256()

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if cols.count > 4 && cols[0].hasSuffix(".bin") {
                hasDataRow = true
                bins.insert(cols[0])
                let keyCol = cols[3]
                if isLowerHex16(keyCol) {
                    keys.insert(keyCol)
                }
                hasher.update(data: Data((cols.joined(separator: "\t") + "\n").utf8))
            }
        }
        guard hasDataRow else { return nil }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return ParsedShaderMapInfo(keys: keys, referencedBins: bins.sorted(), digest: digest)
    }

    private static func isLowerHex16(_ s: String) -> Bool {
        guard s.count == 16 else { return false }
        return s.unicodeScalars.allSatisfy { sc in
            (sc.value >= 0x30 && sc.value <= 0x39) || (sc.value >= 0x61 && sc.value <= 0x66)
        }
    }

    private static let shaderPkgMagic: [UInt8] = Array("BTCDBTCD".utf8)
    private static let shaderPkgScanChunk = 65_536

    private static func scanShaderPkgDirectory(
        _ pkgDir: String,
        fm: FileManager
    ) -> (bins: Set<String>, keys: Set<String>, hasUnkeyed: Bool) {
        var isDir: ObjCBool = false
        guard !pkgDir.isEmpty, !isSymlinkPath(pkgDir, fm: fm),
              fm.fileExists(atPath: pkgDir, isDirectory: &isDir), isDir.boolValue else {
            return ([], [], false)
        }
        let baseURL = URL(fileURLWithPath: pkgDir).standardizedFileURL
        var bins = Set<String>()
        var keys = Set<String>()
        var hasUnkeyed = false
        var visited = Set<String>()
        var stack: [(dir: String, relPrefix: String)] = [(baseURL.path, "")]

        while let current = stack.popLast() {
            let dirKey = BuildSeedCache.canonicalFileIdentityKey(atPath: current.dir)
            guard visited.insert(dirKey).inserted else { continue }
            guard let names = try? fm.contentsOfDirectory(atPath: current.dir) else { continue }
            var subDirs: [(String, String)] = []
            for name in names.sorted() {
                if name.hasPrefix(".") || name.contains(".tmp") { continue }
                let full = current.dir + "/" + name
                guard !isSymlinkPath(full, fm: fm) else { continue }
                var entryDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &entryDir) else { continue }
                let rel = current.relPrefix.isEmpty ? name : (current.relPrefix + "/" + name)
                if entryDir.boolValue {
                    subDirs.append((full, rel))
                } else if name.hasSuffix(".bin") {
                    bins.insert(rel)
                    let scanned = scanShaderPkgBinKeys(atPath: full)
                    if scanned.hasUnkeyed { hasUnkeyed = true }
                    keys.formUnion(scanned.keys)
                }
            }
            for sd in subDirs.reversed() {
                stack.append(sd)
            }
        }
        return (bins, keys, hasUnkeyed)
    }

    private static func scanShaderPkgBinKeys(atPath path: String) -> (keys: Set<String>, hasUnkeyed: Bool) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return ([], false) }
        defer { Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 16 else {
            return ([], false)
        }

        var keys = Set<String>()
        var hasUnkeyed = false
        var tail: [UInt8] = []
        var readBuf = [UInt8](repeating: 0, count: shaderPkgScanChunk)

        while true {
            let n = readBuf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, shaderPkgScanChunk)
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            var buf = tail
            buf.append(contentsOf: readBuf.prefix(n))
            tail.removeAll(keepingCapacity: true)
            var start = 0
            while start + 8 <= buf.count {
                guard let pos = findMagic(shaderPkgMagic, in: buf, from: start) else {
                    if buf.count > 15 {
                        tail = Array(buf.suffix(15))
                    } else {
                        tail = buf
                    }
                    start = buf.count
                    break
                }
                if pos + 16 > buf.count {
                    tail = Array(buf[pos...])
                    start = buf.count
                    break
                }
                let rawKey = buf[(pos + 8)..<(pos + 16)]
                if rawKey.allSatisfy({ $0 == 0 }) {
                    hasUnkeyed = true
                } else {
                    keys.insert(rawKey.map { String(format: "%02x", $0) }.joined())
                }
                start = pos + 16
            }
            if start < buf.count && tail.isEmpty {
                let rem = buf.count - start
                tail = Array(buf.suffix(min(15, rem)))
            }
        }
        return (keys, hasUnkeyed)
    }

    private static func findMagic(_ magic: [UInt8], in buf: [UInt8], from start: Int) -> Int? {
        guard magic.count == 8, buf.count >= start + 8 else { return nil }
        let limit = buf.count - 8
        var i = start
        while i <= limit {
            if buf[i] == magic[0],
               buf[i + 1] == magic[1],
               buf[i + 2] == magic[2],
               buf[i + 3] == magic[3],
               buf[i + 4] == magic[4],
               buf[i + 5] == magic[5],
               buf[i + 6] == magic[6],
               buf[i + 7] == magic[7] {
                return i
            }
            i += 1
        }
        return nil
    }

    package static func inspectNVNSplitTablesAndPkg(
        pkgDir: String,
        tablesDirs: [String],
        profileDir: String?,
        fm: FileManager = .default
    ) -> ShaderPkgInspectionResult {
        let pkgScan = scanShaderPkgDirectory(pkgDir, fm: fm)
        if pkgScan.hasUnkeyed {
            return .unkeyed
        }
        let profileMap = profileDir.flatMap { parseShaderMap(atPath: $0 + "/shader_map.tsv", fm: fm) }
        var seedMap: ParsedShaderMapInfo?
        for tdir in tablesDirs where !tdir.isEmpty {
            if let parsed = parseShaderMap(atPath: tdir + "/shader_map.tsv", fm: fm) {
                seedMap = parsed
                break
            }
        }
        if let profileMap, let seedMap, profileMap.digest != seedMap.digest {
            return .mapMismatch
        }
        if pkgScan.bins.isEmpty {
            return .emptyPkg
        }
        guard let activeMap = profileMap ?? seedMap else {
            return .missingShaderMap
        }
        for rawRef in activeMap.referencedBins {
            let norm = rawRef.replacingOccurrences(of: "\\", with: "/")
            if norm.isEmpty || norm.hasPrefix("/") || norm.contains(":") || norm.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
                return .missingBins
            }
            if !pkgScan.bins.contains(norm) {
                return .missingBins
            }
        }
        if !pkgScan.keys.isEmpty && !pkgScan.keys.isSubset(of: activeMap.keys) {
            return .staleShaderMap
        }
        let allDirs = ([profileDir].compactMap { $0 } + tablesDirs).filter { !$0.isEmpty }
        if !allDirs.contains(where: { isTableFilePresent($0 + "/shader_facts.tsv", fm: fm) }) {
            return .missingFacts
        }
        if !allDirs.contains(where: { isTableFilePresent($0 + "/shader_pairs.tsv", fm: fm) }) {
            return .missingPairs
        }
        return .ok
    }
}
