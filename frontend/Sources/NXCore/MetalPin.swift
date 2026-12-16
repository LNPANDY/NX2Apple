import Foundation

/// The Metal compiler the shaders were tested with (dm/gfx/tools/dmsh_chain.lock) against this Mac's. NVN games stop at the
/// start of the shader steps when the compiler is below `own_compilers.py`'s minimum (`32023.920`, Xcode 27.0) or from another
/// generation, so the dependency panel says so beforehand; a compiler of the same generation at or above the minimum builds
/// with a note, like the script's gate. The comparison is the script's: the first line of `xcrun -sdk <sdk> metal --version`,
/// and a compiler that is not there is not a mismatch (its own row reports a missing one).
package enum MetalPin {
    package struct Mismatch: Equatable { package var sdk: String; package var now: String; package var pinned: String }

    package static let lockPath = "dm/gfx/tools/dmsh_chain.lock"
    /// The minimum accepted Apple metal / metalfe version for player builds (`own_compilers.py`: `MIN_METAL_VERSION`).
    package static let minimumVersion = (32023, 920, 0)

    /// `metal_macosx` / `metal_iphoneos` lines of the lock: tab separated, `#` for comments.
    package static func pins(lock: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in lock.split(separator: "\n", omittingEmptySubsequences: true) where !line.hasPrefix("#") {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]).trimmingCharacters(in: .whitespaces) }
        }
        return out
    }

    /// `now`: the compilers found, by SDK name (macosx, iphoneos), nil for one that did not answer.
    /// An iOS compiler is compared only when `iOS` (the build is for an iPhone).
    /// A compiler of the recorded generation at or above `minimumVersion` (or newer than the lock) is not a mismatch:
    /// the engine's gate (`own_compilers.py`) builds with a note instead of stopping.
    package static func mismatches(lock: String, now: [String: String?], iOS: Bool) -> [Mismatch] {
        let pinned = pins(lock: lock)
        var out: [Mismatch] = []
        for sdk in iOS ? ["macosx", "iphoneos"] : ["macosx"] {
            guard let want = pinned["metal_" + sdk], let found = now[sdk] ?? nil, !found.isEmpty, found != want, !buildsOn(tested: want, found: found) else { continue }
            out.append(Mismatch(sdk: sdk, now: found, pinned: want))
        }
        return out
    }

    /// `Apple metal version 32023.921 (metalfe-32023.921.6)` → (32023, 921, 6); nil for another shape.
    package static func version(_ s: String) -> (Int, Int, Int)? {
        let text = s.trimmingCharacters(in: .whitespaces)
        let pattern = "^Apple metal version (\\d+)\\.(\\d+) \\(metalfe-\\d+\\.\\d+(?:\\.(\\d+))?\\)$"
        guard let re = try? NSRegularExpression(pattern: pattern), let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges == 4 else { return nil }
        let ns = text as NSString
        guard let major = Int(ns.substring(with: m.range(at: 1))),
              let minor = Int(ns.substring(with: m.range(at: 2))) else { return nil }
        let patchRange = m.range(at: 3)
        let patch = patchRange.location != NSNotFound ? (Int(ns.substring(with: patchRange)) ?? 0) : 0
        return (major, minor, patch)
    }

    /// Same leading generation and at least the accepted floor (`minimumVersion` for the 32023 generation, else `tested`):
    /// matches `own_compilers.py`'s minimum compiler gate so Xcode 27.0+ builds without a blocking warning.
    package static func buildsOn(tested: String, found: String) -> Bool {
        guard let a = version(tested), let b = version(found), a.0 == b.0 else { return false }
        let floor = (a.0 == minimumVersion.0 && minimumVersion < a) ? minimumVersion : a
        return b >= floor
    }
}
