import CryptoKit
import Foundation
import ShellUI

/// Reads `ExpirationDate` from the app's `embedded.mobileprovision` so players using a 7-day free Apple ID signature
/// get a calm heads-up within 48 hours of expiry before iOS stops launching the app.
public enum ProvisioningProfile {
    /// Upper bound on profile file size (4 MiB) so a damaged or unexpected file never allocates unbounded memory.
    public static let maxProfileBytes = 4 * 1024 * 1024
    /// Warn when 48 hours or less remain on the provisioning profile.
    public static let warningWindow: TimeInterval = 48 * 3600

    /// Reads `ExpirationDate` from `Bundle.main`'s `embedded.mobileprovision`, or nil when absent, unreadable,
    /// running inside LiveContainer, or when the live Mach-O executable signature does not match the embedded profile
    /// (such as ad-hoc TrollStore / jailbreak installs or stale profiles left behind by a re-signing tool).
    public static func bundledExpiration(bundle: Bundle = .main,
                                         environment: [String: String] = ProcessInfo.processInfo.environment,
                                         fileManager fm: FileManager = .default) -> Date? {
        if isRunningInLiveContainer(environment: environment) {
            return nil
        }
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = profileData(at: url, fileManager: fm) else {
            return nil
        }
        if let exeURL = bundle.executableURL,
           let sig = FrameworkSignature.inspect(executable: exeURL, fileManager: fm) {
            guard sig.hasCodeSignature, let exeTeam = sig.teamID, !exeTeam.isEmpty else {
                return nil
            }
            if let profileTeam = teamIdentifier(fromProfile: data),
               !profileTeam.isEmpty,
               exeTeam != profileTeam {
                return nil
            }
        }
        return expiration(fromProfile: data)
    }

    /// True when the app is executing as a guest inside LiveContainer (`LC_HOME_PATH` or `LP_HOME_PATH` set by `LCBootstrap`).
    public static func isRunningInLiveContainer(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        for key in ["LC_HOME_PATH", "LP_HOME_PATH"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return true
            }
        }
        return false
    }

    /// Reads `TeamIdentifier` (10-character Apple developer team ID) from `Bundle.main`, preferring the live executable's
    /// Mach-O signature when running inside LiveContainer (where a guest bundle may lack or retain a stale `embedded.mobileprovision`).
    public static func bundledTeamIdentifier(bundle: Bundle = .main,
                                             environment: [String: String] = ProcessInfo.processInfo.environment,
                                             fileManager fm: FileManager = .default) -> String? {
        let exeTeam = bundle.executableURL
            .flatMap { FrameworkSignature.inspect(executable: $0, fileManager: fm)?.teamID }
            .flatMap { $0.isEmpty ? nil : $0 }
        let profileTeam = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { teamIdentifier(at: $0, fileManager: fm) }
        if isRunningInLiveContainer(environment: environment), let exeTeam {
            return exeTeam
        }
        return profileTeam ?? exeTeam
    }

    /// Reads `TeamIdentifier` from a `.mobileprovision` file at `url`, returning nil safely on missing, oversize or damaged files.
    public static func teamIdentifier(at url: URL, fileManager fm: FileManager = .default) -> String? {
        guard let data = profileData(at: url, fileManager: fm) else { return nil }
        return teamIdentifier(fromProfile: data)
    }

    /// Extracts the signing team identifier from raw CMS-signed `.mobileprovision` bytes or a plain XML/binary property list.
    public static func teamIdentifier(fromProfile data: Data) -> String? {
        guard let dict = plist(fromProfile: data) else { return nil }
        if let teams = dict["TeamIdentifier"] as? [String], let first = teams.first(where: { !$0.isEmpty }) {
            return first
        }
        if let entitlements = dict["Entitlements"] as? [String: Any],
           let team = entitlements["com.apple.developer.team-identifier"] as? String, !team.isEmpty {
            return team
        }
        if let prefixes = dict["ApplicationIdentifierPrefix"] as? [String], let first = prefixes.first(where: { !$0.isEmpty }) {
            return first
        }
        return nil
    }

    /// Reads `ExpirationDate` from a `.mobileprovision` file at `url`, returning nil safely on missing, oversize or damaged files.
    public static func expiration(at url: URL, fileManager fm: FileManager = .default) -> Date? {
        guard let data = profileData(at: url, fileManager: fm) else { return nil }
        return expiration(fromProfile: data)
    }

    /// Extracts `ExpirationDate` from raw CMS-signed `.mobileprovision` bytes or a plain XML/binary property list.
    public static func expiration(fromProfile data: Data) -> Date? {
        plist(fromProfile: data)?["ExpirationDate"] as? Date
    }

    /// Extracts the app identifier (with the `<TeamID>.` prefix stripped) from `Entitlements["application-identifier"]`.
    public static func applicationIdentifier(fromProfile data: Data) -> String? {
        guard let dict = plist(fromProfile: data),
              let entitlements = dict["Entitlements"] as? [String: Any],
              let raw = (entitlements["application-identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        var prefixes: [String] = []
        if let appPrefixes = dict["ApplicationIdentifierPrefix"] as? [String] {
            prefixes.append(contentsOf: appPrefixes)
        }
        if let teamIDs = dict["TeamIdentifier"] as? [String] {
            prefixes.append(contentsOf: teamIDs)
        }
        for prefix in prefixes where !prefix.isEmpty {
            let dotted = prefix + "."
            if raw.hasPrefix(dotted) {
                let stripped = String(raw.dropFirst(dotted.count))
                return stripped.isEmpty ? nil : stripped
            }
        }
        if let dot = raw.firstIndex(of: ".") {
            let head = String(raw[..<dot])
            let tail = String(raw[raw.index(after: dot)...])
            if head.count == 10, !tail.isEmpty {
                return tail
            }
        }
        return raw
    }

    /// True when a provisioning profile's `application-identifier` pattern (exact, `*`, or `com.example.*`) matches `bundleID`.
    public static func appIDPattern(_ pattern: String, matchesBundleID bundleID: String) -> Bool {
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !b.isEmpty else { return false }
        if p == "*" { return true }
        if p.hasSuffix(".*") {
            let prefix = String(p.dropLast(1))
            return b.count > prefix.count && b.lowercased().hasPrefix(prefix.lowercased())
        }
        return p.caseInsensitiveCompare(b) == .orderedSame
    }

    /// Detects a mismatch between `bundle.bundleIdentifier` and `embedded.mobileprovision`'s `application-identifier`.
    /// Returns nil when matching, when signed with a wildcard profile, when profile/identifier is absent, or inside LiveContainer.
    public static func bundledBundleIDMismatch(bundle: Bundle = .main,
                                               environment: [String: String] = ProcessInfo.processInfo.environment,
                                               fileManager fm: FileManager = .default) -> BundleIDMismatchWarning? {
        if isRunningInLiveContainer(environment: environment) {
            return nil
        }
        guard let bundleID = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty,
              let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = profileData(at: url, fileManager: fm),
              let profileAppID = applicationIdentifier(fromProfile: data) else {
            return nil
        }
        if appIDPattern(profileAppID, matchesBundleID: bundleID) {
            return nil
        }
        return BundleIDMismatchWarning(bundleID: bundleID, profileAppID: profileAppID)
    }

    /// Extracts the SHA-1 fingerprint (40 uppercase hex chars) of the leaf certificate in `Bundle.main.executableURL`'s code signature.
    public static func bundledSigningCertificateSHA1(bundle: Bundle = .main, fileManager fm: FileManager = .default) -> String? {
        guard let exeURL = bundle.executableURL else { return nil }
        return FrameworkSignature.signingCertificateSHA1(executable: exeURL, fileManager: fm)
    }

    /// True when the app's provisioning profile carries development execution privileges (`get-task-allow = true`
    /// and not an enterprise `ProvisionsAllDevices` profile), or when executing inside LiveContainer (which re-signs
    /// the guest executable with a development identity without writing `embedded.mobileprovision`).
    public static func bundledAllowsHotFrameworkLoading(bundle: Bundle = .main,
                                                        environment: [String: String] = ProcessInfo.processInfo.environment,
                                                        fileManager fm: FileManager = .default) -> Bool {
        let inLiveContainer = isRunningInLiveContainer(environment: environment)
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = profileData(at: url, fileManager: fm) else {
            return inLiveContainer
        }
        if inLiveContainer {
            let exeTeam = bundle.executableURL
                .flatMap { FrameworkSignature.inspect(executable: $0, fileManager: fm)?.teamID }
                .flatMap { $0.isEmpty ? nil : $0 }
            let profTeam = teamIdentifier(fromProfile: data)
            if let exeTeam, let profTeam, exeTeam != profTeam {
                // Guest bundle carries a stale build-time profile from another team while LiveContainer re-signed the binary.
                return true
            }
        }
        return allowsHotFrameworkLoading(fromProfile: data)
    }

    /// Evaluates raw `.mobileprovision` bytes for `Documents/Frameworks/` execution eligibility (`get-task-allow`).
    public static func allowsHotFrameworkLoading(fromProfile data: Data) -> Bool {
        guard let dict = plist(fromProfile: data) else { return false }
        if (dict["ProvisionsAllDevices"] as? Bool) == true {
            return false
        }
        guard let entitlements = dict["Entitlements"] as? [String: Any] else { return false }
        return (entitlements["get-task-allow"] as? Bool) == true
    }

    private static func profileData(at url: URL, fileManager fm: FileManager) -> Data? {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > 0, size <= Int64(maxProfileBytes),
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return nil
        }
        return data
    }

    private static func plist(fromProfile data: Data) -> [String: Any]? {
        guard !data.isEmpty, data.count <= maxProfileBytes else { return nil }
        if let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] {
            return dict
        }
        let xmlStart = Data("<?xml".utf8)
        let xmlEnd = Data("</plist>".utf8)
        guard let start = data.range(of: xmlStart),
              let end = data.range(of: xmlEnd, in: start.lowerBound..<data.endIndex),
              start.lowerBound < end.upperBound else {
            return nil
        }
        let slice = data.subdata(in: start.lowerBound..<end.upperBound)
        return (try? PropertyListSerialization.propertyList(from: slice, options: [], format: nil)) as? [String: Any]
    }

    /// Returns the warning banner state when `expiration` is within 48 hours of `now` (including already expired), else nil.
    public static func warning(expiration: Date?, now: Date) -> SigningWarning? {
        guard let expiration else { return nil }
        let remaining = expiration.timeIntervalSince(now)
        guard remaining <= warningWindow else { return nil }
        if remaining <= 0 {
            return .expired
        }
        if remaining < 3600 {
            return .expiringSoon
        }
        let hours = max(1, Int((remaining / 3600).rounded(.down)))
        return .expiringHours(hours)
    }
}

/// Metadata file (`Documents/.shell-host.json`) written at app start so the Mac launcher can verify signing team, glue ABI,
/// shader chain, and remaining profile lifetime before hot-pushing a signed `DmGame<ID>.framework` into `Documents/Frameworks/`.
public struct ShellHostBeacon: Codable, Equatable, Sendable {
    public static let fileName = ".shell-host.json"
    public static let currentSchema = 1
    public static let currentGlueVersion = 3

    public var schema: Int
    public var glueVersion: Int
    public var bundleID: String
    public var teamID: String
    public var chain: String
    public var version: String
    public var expiresAtEpoch: Int64?
    public var allowsHotPush: Bool?
    public var certSHA1: String?

    public init(schema: Int = Self.currentSchema, glueVersion: Int = Self.currentGlueVersion, bundleID: String, teamID: String,
                chain: String, version: String, expiresAtEpoch: Int64? = nil, allowsHotPush: Bool? = nil,
                certSHA1: String? = nil) {
        self.schema = schema
        self.glueVersion = glueVersion
        self.bundleID = bundleID
        self.teamID = teamID
        self.chain = chain
        self.version = version
        self.expiresAtEpoch = expiresAtEpoch
        self.allowsHotPush = allowsHotPush
        self.certSHA1 = certSHA1
    }

    public static func write(to documents: URL, bundle: Bundle = .main, glueVersion: Int = Self.currentGlueVersion,
                             environment: [String: String] = ProcessInfo.processInfo.environment,
                             fileManager fm: FileManager = .default) {
        let info = bundle.infoDictionary ?? [:]
        let bundleID = (info["CFBundleIdentifier"] as? String) ?? bundle.bundleIdentifier ?? ""
        let rawChain = (info["DMChain"] as? String) ?? ""
        let chain = rawChain.isEmpty || rawChain.hasPrefix("b-") ? rawChain : "b-" + rawChain
        let version = (info["CFBundleShortVersionString"] as? String) ?? ""
        let teamID = ProvisioningProfile.bundledTeamIdentifier(bundle: bundle, environment: environment, fileManager: fm) ?? ""
        let expires = ProvisioningProfile.bundledExpiration(bundle: bundle, environment: environment, fileManager: fm).map { Int64($0.timeIntervalSince1970.rounded()) }
        let allowsHot = ProvisioningProfile.bundledAllowsHotFrameworkLoading(bundle: bundle, environment: environment, fileManager: fm)
        let certSHA1 = ProvisioningProfile.bundledSigningCertificateSHA1(bundle: bundle, fileManager: fm)
        let beacon = ShellHostBeacon(glueVersion: glueVersion, bundleID: bundleID, teamID: teamID,
                                     chain: chain, version: version, expiresAtEpoch: expires,
                                     allowsHotPush: allowsHot, certSHA1: certSHA1)
        guard let data = try? JSONEncoder().encode(beacon) else { return }
        try? fm.createDirectory(at: documents, withIntermediateDirectories: true)
        try? data.write(to: documents.appendingPathComponent(fileName), options: .atomic)
    }
}

/// Pure user-space Mach-O `LC_CODE_SIGNATURE` reader so `Documents/Frameworks/DmGame<ID>.framework` is checked before `dlopen`
/// can trigger a fatal `EXC_BAD_ACCESS (CODESIGNING)` kill on non-JIT iOS when unsigned or signed by another team.
public enum FrameworkSignature {
    public static let maxSignatureBytes = 16 * 1024 * 1024

    public struct Info: Equatable, Sendable {
        public var hasCodeSignature: Bool
        public var teamID: String?
        public var certSHA1: String?
        public var sliceOffset: UInt64
        public var signatureOffset: UInt32
        public var signatureSize: UInt32

        public init(hasCodeSignature: Bool, teamID: String?, certSHA1: String? = nil,
                    sliceOffset: UInt64, signatureOffset: UInt32, signatureSize: UInt32) {
            self.hasCodeSignature = hasCodeSignature
            self.teamID = teamID
            self.certSHA1 = certSHA1
            self.sliceOffset = sliceOffset
            self.signatureOffset = signatureOffset
            self.signatureSize = signatureSize
        }
    }

    private static let mhMagic64: UInt32 = 0xfeed_facf
    private static let fatMagic: UInt32 = 0xcafe_babe
    private static let fatMagic64: UInt32 = 0xcafe_babf
    private static let lcCodeSignature: UInt32 = 0x0000_001d
    private static let csMagicEmbeddedSignature: UInt32 = 0xfade_0cc0
    private static let csMagicCodeDirectory: UInt32 = 0xfade_0c02
    private static let csMagicBlobWrapper: UInt32 = 0xfade_0b01
    private static let csSlotCMSSignature: UInt32 = 0x0001_0000
    private static let csSupportsTeamID: UInt32 = 0x0002_0200
    private static let cpuTypeArm64: UInt32 = 0x0100_000c

    /// Reads the leaf signing certificate SHA-1 fingerprint (40 uppercase hex chars) from a Mach-O executable's CMS blob.
    public static func signingCertificateSHA1(executable url: URL, fileManager fm: FileManager = .default) -> String? {
        inspect(executable: url, fileManager: fm)?.certSHA1
    }

    public static func inspect(executable url: URL, fileManager fm: FileManager = .default) -> Info? {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let rawSize = (attrs[.size] as? NSNumber)?.uint64Value,
              rawSize >= 32,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        func readBytes(at offset: UInt64, count: Int) -> Data? {
            guard count > 0, offset <= rawSize, UInt64(count) <= rawSize - offset else { return nil }
            do {
                try handle.seek(toOffset: offset)
                guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
                return data
            } catch {
                return nil
            }
        }
        func u32LE(_ d: Data, _ off: Int) -> UInt32 {
            UInt32(d[d.startIndex + off])
                | (UInt32(d[d.startIndex + off + 1]) << 8)
                | (UInt32(d[d.startIndex + off + 2]) << 16)
                | (UInt32(d[d.startIndex + off + 3]) << 24)
        }
        func u32BE(_ d: Data, _ off: Int) -> UInt32 {
            (UInt32(d[d.startIndex + off]) << 24)
                | (UInt32(d[d.startIndex + off + 1]) << 16)
                | (UInt32(d[d.startIndex + off + 2]) << 8)
                | UInt32(d[d.startIndex + off + 3])
        }
        func u64BE(_ d: Data, _ off: Int) -> UInt64 {
            (UInt64(u32BE(d, off)) << 32) | UInt64(u32BE(d, off + 4))
        }

        guard let head = readBytes(at: 0, count: 32) else { return nil }
        var sliceOffset: UInt64 = 0
        var sliceSize: UInt64 = rawSize
        let firstBE = u32BE(head, 0)
        if firstBE == fatMagic || firstBE == fatMagic64 {
            let nfat = u32BE(head, 4)
            let stride = firstBE == fatMagic64 ? 32 : 20
            guard nfat > 0, nfat <= 16, let table = readBytes(at: 8, count: Int(nfat) * stride) else { return nil }
            var chosen: (off: UInt64, size: UInt64)?
            for i in 0..<Int(nfat) {
                let base = i * stride
                let cputype = u32BE(table, base)
                let off = firstBE == fatMagic64 ? u64BE(table, base + 8) : UInt64(u32BE(table, base + 8))
                let sz = firstBE == fatMagic64 ? u64BE(table, base + 16) : UInt64(u32BE(table, base + 12))
                guard off <= rawSize, sz >= 32, sz <= rawSize - off else { continue }
                if cputype == cpuTypeArm64 || chosen == nil {
                    chosen = (off, sz)
                    if cputype == cpuTypeArm64 { break }
                }
            }
            guard let picked = chosen else { return nil }
            sliceOffset = picked.off
            sliceSize = picked.size
        }

        guard let mh = readBytes(at: sliceOffset, count: 32), u32LE(mh, 0) == mhMagic64 else { return nil }
        let ncmds = u32LE(mh, 16)
        let sizeofcmds = UInt64(u32LE(mh, 20))
        guard ncmds <= 4096, sizeofcmds <= sliceSize - 32, sizeofcmds <= 4 * 1024 * 1024,
              let cmds = readBytes(at: sliceOffset + 32, count: Int(sizeofcmds)) else { return nil }

        var cursor = 0
        var sigDataOff: UInt32 = 0
        var sigDataSize: UInt32 = 0
        for _ in 0..<ncmds {
            guard cursor <= cmds.count - 8 else { return nil }
            let cmd = u32LE(cmds, cursor)
            let cmdsize = Int(u32LE(cmds, cursor + 4))
            guard cmdsize >= 8, cmdsize <= cmds.count - cursor else { return nil }
            if cmd == lcCodeSignature, cmdsize >= 16 {
                sigDataOff = u32LE(cmds, cursor + 8)
                sigDataSize = u32LE(cmds, cursor + 12)
                break
            }
            cursor += cmdsize
        }

        guard sigDataOff > 0, sigDataSize >= 12,
              UInt64(sigDataOff) <= sliceSize,
              UInt64(sigDataSize) <= sliceSize - UInt64(sigDataOff),
              Int(sigDataSize) <= maxSignatureBytes,
              let blob = readBytes(at: sliceOffset + UInt64(sigDataOff), count: Int(sigDataSize)),
              u32BE(blob, 0) == csMagicEmbeddedSignature else {
            return Info(hasCodeSignature: false, teamID: nil, sliceOffset: sliceOffset, signatureOffset: 0, signatureSize: 0)
        }

        let sbLen = Int(u32BE(blob, 4))
        let count = Int(u32BE(blob, 8))
        guard sbLen >= 12, sbLen <= blob.count, count >= 0, count <= (sbLen - 12) / 8 else {
            return Info(hasCodeSignature: false, teamID: nil, sliceOffset: sliceOffset, signatureOffset: 0, signatureSize: 0)
        }

        var foundCD = false
        var teamID: String?
        var certSHA1: String?
        for i in 0..<count {
            let slotType = u32BE(blob, 12 + i * 8)
            let entryOff = Int(u32BE(blob, 12 + i * 8 + 4))
            guard entryOff >= 12, entryOff <= sbLen - 8 else { continue }
            let magic = u32BE(blob, entryOff)
            let len = Int(u32BE(blob, entryOff + 4))
            guard len >= 8, len <= sbLen - entryOff else { continue }
            if magic == csMagicCodeDirectory, len >= 44 {
                foundCD = true
                let version = u32BE(blob, entryOff + 8)
                if version >= csSupportsTeamID, len >= 52 {
                    let teamOff = Int(u32BE(blob, entryOff + 48))
                    if teamOff >= 52, teamOff < len {
                        let start = blob.startIndex + entryOff + teamOff
                        let limit = blob.startIndex + entryOff + len
                        if let nul = blob[start..<limit].firstIndex(of: 0), nul > start,
                           let text = String(data: blob[start..<nul], encoding: .utf8), !text.isEmpty {
                            teamID = text
                        }
                    }
                }
            } else if slotType == csSlotCMSSignature, magic == csMagicBlobWrapper, len > 8 {
                let cmsRange = (blob.startIndex + entryOff + 8)..<(blob.startIndex + entryOff + len)
                certSHA1 = leafCertificateSHA1(fromCMS: Data(blob[cmsRange]))
            }
        }
        guard foundCD else {
            return Info(hasCodeSignature: false, teamID: nil, sliceOffset: sliceOffset, signatureOffset: 0, signatureSize: 0)
        }
        return Info(hasCodeSignature: true, teamID: teamID, certSHA1: certSHA1, sliceOffset: sliceOffset,
                    signatureOffset: sigDataOff, signatureSize: sigDataSize)
    }

    private static func leafCertificateSHA1(fromCMS cmsData: Data) -> String? {
        guard !cmsData.isEmpty,
              let root = ASN1DER.readElement(in: cmsData, at: cmsData.startIndex),
              root.tag == 0x30,
              let contentInfoChildren = ASN1DER.children(of: root, in: cmsData),
              contentInfoChildren.count >= 2,
              contentInfoChildren[1].tag == 0xA0,
              let explicitChildren = ASN1DER.children(of: contentInfoChildren[1], in: cmsData),
              let signedDataEl = explicitChildren.first,
              signedDataEl.tag == 0x30,
              let sdChildren = ASN1DER.children(of: signedDataEl, in: cmsData) else {
            return nil
        }

        var certsDER: [Data] = []
        var signerIssuerRaw: Data?
        var signerSerialRaw: Data?

        for el in sdChildren {
            if el.tag == 0xA0, let items = ASN1DER.children(of: el, in: cmsData) {
                for cert in items where cert.tag == 0x30 {
                    certsDER.append(cert.fullData(in: cmsData))
                }
            } else if el.tag == 0x31, let infos = ASN1DER.children(of: el, in: cmsData),
                      let firstInfo = infos.first(where: { $0.tag == 0x30 }),
                      let infoFields = ASN1DER.children(of: firstInfo, in: cmsData),
                      infoFields.count >= 2,
                      infoFields[1].tag == 0x30,
                      let sidFields = ASN1DER.children(of: infoFields[1], in: cmsData),
                      sidFields.count >= 2,
                      sidFields[0].tag == 0x30,
                      sidFields[1].tag == 0x02 {
                signerIssuerRaw = sidFields[0].fullData(in: cmsData)
                signerSerialRaw = sidFields[1].fullData(in: cmsData)
            }
        }

        guard !certsDER.isEmpty else { return nil }
        var leafDER: Data?
        if let signerIssuerRaw, let signerSerialRaw {
            leafDER = certsDER.first { der in
                guard let parsed = X509CertificateParser.parse(der: der) else { return false }
                return parsed.issuerRawTLV == signerIssuerRaw && parsed.serialNumberRawTLV == signerSerialRaw
            }
        }
        let chosen = leafDER ?? certsDER[0]
        return Insecure.SHA1.hash(data: chosen).map { String(format: "%02X", $0) }.joined()
    }

    public static let unsupportedHotFrameworkSigningMessage = "This app signature does not support loading games from Documents/Frameworks. Reinstall the app from NX2Apple on your computer."
    public static let certMismatchHotFrameworkMessage = "Could not load the game framework because the signing certificate does not match this app. Reinstall the app from your computer."

    /// Returns nil when `executable` is safe to pass to `dlopen`, or a readable refusal string when an external framework
    /// is missing, blocked by the host signing profile, unsigned, or signed with a different team/certificate than the host app.
    public static func preflightExternal(executable: URL, appBundleURL: URL, hostTeamID: String?,
                                         hostCertSHA1: String? = nil,
                                         allowsHotLoading: Bool = true,
                                         fileManager fm: FileManager = .default) -> String? {
        let bundlePrefix = appBundleURL.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let exePath = executable.resolvingSymlinksInPath().standardizedFileURL.path
        if exePath.hasPrefix(bundlePrefix) {
            return nil
        }
        guard allowsHotLoading else {
            return hostText("This app signature does not support loading games from Documents/Frameworks. Reinstall the app from NX2Apple on your computer.")
        }
        guard let info = inspect(executable: executable, fileManager: fm) else {
            return hostText("The game's framework executable could not be read. Install the game again from NX2Apple.")
        }
        guard info.hasCodeSignature else {
            return hostText("This game's framework in Documents/Frameworks is unsigned. Reinstall it with the same signing team from NX2Apple, or import your sideload .p12 certificate in Settings to sign it automatically on this device.")
        }
        if let requiredTeam = hostTeamID, !requiredTeam.isEmpty {
            guard info.teamID == requiredTeam else {
                let actual = info.teamID ?? "ad-hoc"
                return hostText("This game's framework is signed for \(actual), while this app is signed for team \(requiredTeam). Reinstall it with the same signing team from NX2Apple, or import your sideload .p12 certificate in Settings to sign it automatically on this device.")
            }
        }
        if let expectedSHA1 = hostCertSHA1, !expectedSHA1.isEmpty,
           let actualSHA1 = info.certSHA1, !actualSHA1.isEmpty,
           expectedSHA1.caseInsensitiveCompare(actualSHA1) != .orderedSame {
            return hostText("Could not load the game framework because the signing certificate does not match this app. Reinstall the app from your computer.")
        }
        return nil
    }
}
