import Darwin
import Foundation

package enum ModBuildError: Error, Equatable {
    case recipe, script, changed, image, missing(String), python, failed(Int32, String), output, publish
}

/// A snapshot for one confirmation. Merely listing mods never opens the manifest or starts Python.
package struct ModRecipe: Equatable {
    package static let filename = "nx2apple-mod.json"
    package let folder: URL
    package let needs: [String]
    package let build: [String]
    private let source: Data

    private struct Manifest: Decodable {
        let needs: [String]
        let build: [String]
    }

    package init(folder: URL) throws {
        let mod = Self.physical(folder)
        guard !mod.path.contains(":"),
              let data = Self.read(mod.appendingPathComponent(Self.filename), limit: 64 * 1024),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              !manifest.needs.isEmpty, manifest.needs.allSatisfy(Self.relative),
              let script = manifest.build.first, Self.relative(script), script.hasSuffix(".py"),
              manifest.build.allSatisfy({ !$0.contains("\0") }),
              manifest.build.contains("{game}"), manifest.build.contains("{out}") else { throw ModBuildError.recipe }
        guard let source = Self.read(mod.appendingPathComponent(script), limit: 4 * 1024 * 1024) else {
            throw ModBuildError.script
        }
        self.folder = mod
        self.needs = manifest.needs
        self.build = manifest.build
        self.source = source
    }

    // Foundation shortens /private/var (including the cache and temporary directories) to /var.
    // Expand only the system aliases. Resolving an arbitrary mod path would hide a link inside it.
    static func physical(_ url: URL) -> URL {
        let path = url.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") {
            return URL(fileURLWithPath: "/private" + path)
        }
        return url
    }

    static func component(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && s.rangeOfCharacter(from: .controlCharacters) == nil
            && !s.contains("/") && !s.contains("\\") && !s.contains(":")
    }

    private static func relative(_ s: String) -> Bool {
        s.components(separatedBy: "/").allSatisfy(component)
    }

    /// Reject links anywhere below the library, including a linked mod or script parent. A FIFO must not block Build.
    static func openFile(_ url: URL) -> FileHandle? {
        let fd = open(physical(url).path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func read(_ url: URL, limit: Int) -> Data? {
        guard let file = openFile(url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1) ?? Data(), data.count <= limit else { return nil }
        return data
    }
}

/// The selected game, independent of whichever game is currently on the Builds page.
package struct ModGame {
    let app: String
    let output: String
    let titleID: String

    package init(app: String, output: String, titleID: String) {
        self.app = app
        self.output = output
        self.titleID = titleID
    }

    func image() throws -> FileHandle {
        for path in MacGameBundle.romfsImageCandidates(inApp: app) {
            if let handle = ModRecipe.openFile(URL(fileURLWithPath: path).standardizedFileURL) { return handle }
        }
        guard titleID.count == 16, titleID.allSatisfy(\.isHexDigit) else { throw ModBuildError.image }
        var roots = [output]
        if !app.isEmpty { roots.append(URL(fileURLWithPath: app).deletingLastPathComponent().path) }
        for root in roots where !root.isEmpty {
            let extract = URL(fileURLWithPath: root).standardizedFileURL.appendingPathComponent(titleID + "_build/extract")
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: extract.path)) ?? []
            let numbers = versions.compactMap { $0.hasPrefix("v") ? UInt($0.dropFirst()) : nil }
            for version in numbers.sorted(by: >) {
                if let file = ModRecipe.openFile(extract.appendingPathComponent("v\(version)/RomFS.img")) { return file }
            }
        }
        throw ModBuildError.image
    }
}

extension RomFSImageIndex {
    /// Follow only requested branches. Treat index names and offsets as untrusted, even inside a selected directory.
    func extract(_ needs: [String], from image: FileHandle, to root: URL) throws {
        let fm = FileManager.default
        var seen = Set<Int>()
        func copy(_ i: Int, into parent: URL, depth: Int) throws {
            try Task.checkCancellation()
            guard depth < 128, seen.insert(i).inserted, let item = entry(i), ModRecipe.component(item.name) else {
                throw ModBuildError.image
            }
            let destination = parent.appendingPathComponent(item.name)
            if item.type == 0 {
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                for child in children(of: i) { try copy(child, into: destination, depth: depth + 1) }
                return
            }
            let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
            guard fd >= 0 else { throw ModBuildError.image }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try image.seek(toOffset: item.a)
            var left = item.b
            while left > 0 {
                try Task.checkCancellation()
                guard let bytes = try image.read(upToCount: Int(min(left, 1 << 20))), !bytes.isEmpty else {
                    throw ModBuildError.image
                }
                try file.write(contentsOf: bytes)
                left -= UInt64(bytes.count)
            }
        }
        for path in needs {
            try Task.checkCancellation()
            var i = 0, parent = root
            let parts = path.components(separatedBy: "/")
            for (n, part) in parts.enumerated() {
                let child = try children(of: i).first { index in
                    guard let item = entry(index) else { throw ModBuildError.image }
                    return item.name.utf8.elementsEqual(part.utf8)
                }
                guard ModRecipe.component(part), let child else { throw ModBuildError.missing(path) }
                i = child
                if n < parts.count - 1 { parent.appendPathComponent(part) }
            }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try copy(i, into: parent, depth: 0)
        }
    }
}
