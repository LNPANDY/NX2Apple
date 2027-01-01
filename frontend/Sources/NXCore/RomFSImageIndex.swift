import Foundation

/// The index at the end of a DMROMFS1 image. File contents are read separately in bounded chunks.
struct RomFSImageIndex {
    struct Entry {
        let a: UInt64  // first child or file offset
        let b: UInt64  // child count or file length
        let name: String
        let type: UInt8
    }

    private let index: Data
    private let count: Int
    private let dataEnd: UInt64

    init?(_ handle: FileHandle) {
        guard let fileSize = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil,
              let head = try? handle.read(upToCount: 32), head.count == 32 else { return nil }
        guard head[0..<8].elementsEqual("DMROMFS1".utf8) else { return nil }
        let idxOff: UInt64 = head.littleEndian(8), idxSize: UInt64 = head.littleEndian(16), count: UInt64 = head.littleEndian(24)
        guard idxOff >= 32, idxOff <= fileSize, idxSize <= fileSize - idxOff else { return nil }
        let baseEnd = idxOff + idxSize
        if fileSize > baseEnd {
            guard Self.hasValidMSLTrailer(handle: handle, fileSize: fileSize, baseEnd: baseEnd) else { return nil }
        }
        guard idxSize <= 64 * 1024 * 1024, count >= 1, count <= idxSize / 24,
              (try? handle.seek(toOffset: idxOff)) != nil,
              let idxData = try? handle.read(upToCount: Int(idxSize)), idxData.count == Int(idxSize) else { return nil }
        self.count = Int(count)
        self.index = idxData
        self.dataEnd = idxOff
    }

    func entry(_ i: Int) -> Entry? {
        guard i >= 0, i < count else { return nil }
        let o = i * 24
        let offset: UInt32 = index.littleEndian(o + 16)
        let length: UInt16 = index.littleEndian(o + 20)
        let start = count * 24 + Int(offset), end = start + Int(length)
        guard end <= index.count, let name = String(data: index[start..<end], encoding: .utf8) else { return nil }
        let a: UInt64 = index.littleEndian(o), b: UInt64 = index.littleEndian(o + 8), type = index[o + 22]
        switch type {
        case 0: guard a <= count, b <= UInt64(count) - a else { return nil }
        case 1: guard a >= 32, a <= dataEnd, b <= dataEnd - a else { return nil }
        default: return nil
        }
        return Entry(a: a, b: b, name: name, type: type)
    }

    func children(of i: Int) -> Range<Int> {
        guard let dir = entry(i), dir.type == 0 else { return 0..<0 }
        return Int(dir.a)..<Int(dir.a + dir.b)
    }

    func findChild(in i: Int, named name: String) -> Int? {
        children(of: i).first { entry($0)?.name.utf8.elementsEqual(name.utf8) == true }
    }

    /// Validates the fixed 64-byte `DMMSLTR1` footer at EOF when `fileSize > baseEnd`.
    private static func hasValidMSLTrailer(handle: FileHandle, fileSize: UInt64, baseEnd: UInt64) -> Bool {
        guard fileSize - baseEnd >= 64 else { return false }
        let footerPos = fileSize - 64
        guard (try? handle.seek(toOffset: footerPos)) != nil,
              let footData = try? handle.read(upToCount: 64), footData.count == 64 else { return false }
        let f = [UInt8](footData)
        func le64(_ o: Int) -> UInt64 {
            (0..<8).reduce(0) { $0 | UInt64(f[o + $1]) << (8 * UInt64($1)) }
        }
        let version = UInt32(f[8]) | (UInt32(f[9]) << 8) | (UInt32(f[10]) << 16) | (UInt32(f[11]) << 24)
        let gfxAPI = f[12]
        let chainLen = Int(UInt16(f[14]) | (UInt16(f[15]) << 8))
        let baseRomfsSize = le64(16), mslOffset = le64(24), mslSize = le64(32)
        let pageMask: UInt64 = 16383
        guard f[0..<8].elementsEqual("DMMSLTR1".utf8),
              version == 1,
              (1...3).contains(gfxAPI),
              chainLen <= 24,
              !f[40..<(40 + chainLen)].contains(0),
              f[(40 + chainLen)..<64].allSatisfy({ $0 == 0 }),
              baseRomfsSize == baseEnd,
              baseEnd <= UInt64.max - pageMask,
              mslOffset == ((baseEnd + pageMask) & ~pageMask),
              mslSize >= 32,
              mslOffset <= footerPos,
              mslSize <= footerPos - mslOffset else { return false }
        let rawEnd = mslOffset + mslSize
        guard rawEnd <= UInt64.max - 7, ((rawEnd + 7) & ~UInt64(7)) == footerPos else { return false }
        return true
    }
}

private extension Data {
    func littleEndian<T: FixedWidthInteger>(_ offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
