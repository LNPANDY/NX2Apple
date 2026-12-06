import Foundation
import XCTest
@testable import NXCore

final class AmiiboLibraryTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nxnative-amiibo-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Deterministic NTAG215 Vector & Validation

    func testDeterministicNTAG215MatchesCrossPlatformVector() throws {
        let bin = try AmiiboNTAG215.generate(idHex: "0181010100b40502")
        XCTAssertEqual(bin.count, 540)
        XCTAssertEqual(
            AmiiboNTAG215.sha256Hex(bin),
            "c590b7452fd4118a1875822dc2424e1e3b1c75a4fa9964422d1e31df286a1e6c"
        )

        let bytes = [UInt8](bin)
        let uidHex = ([bytes[0], bytes[1], bytes[2], bytes[4], bytes[5], bytes[6], bytes[7]])
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(uidHex, "040cc18cf3d524")
        XCTAssertEqual(bytes[0x03], 0x88 ^ bytes[0] ^ bytes[1] ^ bytes[2])
        XCTAssertEqual(bytes[0x08], bytes[4] ^ bytes[5] ^ bytes[6] ^ bytes[7])
        XCTAssertEqual(bytes[0x09], 0x48)
        XCTAssertEqual(Array(bytes[0x0A...0x0B]), [0x0F, 0xE0])
        XCTAssertEqual(Array(bytes[0x0C...0x0F]), [0xF1, 0x10, 0xFF, 0xEE])
        XCTAssertEqual(Array(bytes[0x10...0x12]), [0xA5, 0x01, 0x02])
        XCTAssertEqual(AmiiboNTAG215.extractIDHex(from: bin), "0181010100b40502")

        // Leading 0x and uppercase input must produce identical bytes.
        let prefixed = try AmiiboNTAG215.generate(idHex: "0X0181010100B40502")
        XCTAssertEqual(prefixed, bin)
    }

    func testGenerateRejectsMalformedAndNon02IDs() {
        XCTAssertThrowsError(try AmiiboNTAG215.generate(idHex: "0181010100b40500"))
        XCTAssertThrowsError(try AmiiboNTAG215.generate(idHex: "0181010100b405"))
        XCTAssertThrowsError(try AmiiboNTAG215.generate(idHex: "0181010100b405gg"))
        XCTAssertThrowsError(try AmiiboNTAG215.generate(idHex: ""))
    }

    func testValidateRejectsBadSizeBadMagicAndBadTrailer() throws {
        let valid = try AmiiboNTAG215.generate(idHex: "0181010100b40502")
        XCTAssertNoThrow(try AmiiboNTAG215.validate(valid))

        XCTAssertThrowsError(try AmiiboNTAG215.validate(Data(repeating: 0, count: 519)))
        XCTAssertThrowsError(try AmiiboNTAG215.validate(Data(repeating: 0, count: 4097)))

        var badMagic = [UInt8](valid)
        badMagic[0x0C] = 0x00
        XCTAssertThrowsError(try AmiiboNTAG215.validate(Data(badMagic)))

        var badTrailer = [UInt8](valid)
        badTrailer[0x5B] = 0x01
        XCTAssertThrowsError(try AmiiboNTAG215.validate(Data(badTrailer)))
    }

    func testSanitizedFileNameMatchesSpec() {
        XCTAssertEqual(
            AmiiboNTAG215.sanitizedFileName(name: "Isabelle - Winter", idHex: "0181010100b40502"),
            "Isabelle_Winter_00b405.bin"
        )
        XCTAssertEqual(
            AmiiboNTAG215.sanitizedFileName(name: "Isabelle (Winter)", idHex: "0x0181010100B40502"),
            "Isabelle_Winter_00b405.bin"
        )
        XCTAssertEqual(
            AmiiboNTAG215.sanitizedFileName(name: "西施惠", idHex: "0181010100b40502"),
            "amiibo_00b405.bin"
        )
        let longName = String(repeating: "A", count: 80)
        let sanitized = AmiiboNTAG215.sanitizedFileName(name: longName, idHex: "0181010100b40502")
        XCTAssertEqual(sanitized, String(repeating: "A", count: 48) + "_00b405.bin")
    }

    // MARK: - Catalog Parsing, Filtering & Caching

    func testCatalogParsingAndTitleIDMatching() throws {
        let amiiboJSON = """
        {
          "amiibos": {
            "0x0181010100b40502": { "name": "Isabelle - Winter" },
            "0x0100000000040002": { "name": "Link" },
            "0x0100000000040000": { "name": "Invalid Trailer" },
            "not-an-id": { "name": "Bad Key" }
          },
          "amiibo_series": {
            "0x05": "Animal Crossing",
            "0x00": "Super Smash Bros."
          },
          "game_series": {
            "0x018": "Animal Crossing",
            "0x010": "The Legend of Zelda"
          },
          "types": {
            "0x01": "Card",
            "0x00": "Figure"
          }
        }
        """.data(using: .utf8)!

        let gamesInfoJSON = """
        {
          "amiibos": {
            "0x0181010100b40502": {
              "gamesSwitch": [
                {
                  "gameID": ["01006F8002326000"],
                  "gameName": "Animal Crossing: New Horizons",
                  "amiiboUsage": [
                    { "Usage": "Invite Isabelle to Photopia" },
                    { "Usage": "Invite Isabelle to Photopia" }
                  ]
                }
              ]
            },
            "0x0100000000040002": {
              "gamesSwitch": [
                {
                  "gameID": ["01007EF00011E000"],
                  "gameName": "Breath of the Wild",
                  "amiiboUsage": [
                    { "Usage": "Drop weapons and materials" }
                  ]
                }
              ]
            }
          }
        }
        """.data(using: .utf8)!

        let catalog = try AmiiboCatalog.parse(amiiboData: amiiboJSON, gamesInfoData: gamesInfoJSON)
        XCTAssertEqual(catalog.entries.count, 2, "Malformed and non-0x02 entries must be filtered out")

        let acnh = AmiiboCatalog.compatibleEntries(in: catalog, forTitleID: "01006f8002326000")
        XCTAssertEqual(acnh.map(\.id), ["0181010100b40502"])
        XCTAssertEqual(acnh.first?.amiiboSeries, "Animal Crossing")
        XCTAssertEqual(acnh.first?.gameSeries, "Animal Crossing")
        XCTAssertEqual(acnh.first?.type, "Card")
        XCTAssertEqual(acnh.first?.usageSummary(forTitleID: "01006F8002326000"), "Invite Isabelle to Photopia")
    }

    func testCatalogCacheRespectsTTLFallsBackOfflineAndNeverCachesFailures() async throws {
        struct StubTransport: AmiiboCatalogTransport {
            let responses: [URL: Result<Data, Error>]
            func fetch(url: URL) async throws -> Data {
                guard let result = responses[url] else { throw AmiiboCatalogError.emptyResponse }
                return try result.get()
            }
        }

        let cacheDir = tempRoot.appendingPathComponent("cache", isDirectory: true)
        let failing = StubTransport(responses: [
            AmiiboCatalog.amiiboJSONURL: .failure(AmiiboCatalogError.httpStatus(503)),
            AmiiboCatalog.gamesInfoJSONURL: .failure(AmiiboCatalogError.httpStatus(503)),
        ])

        do {
            _ = try await AmiiboCatalog.load(cacheDirectory: cacheDir, transport: failing)
            XCTFail("Expected failure with empty cache")
        } catch {
            XCTAssertNil(AmiiboCatalog.readCache(in: cacheDir), "Failed loads must never leave cache files")
        }

        let emptyAmiibo = #"{"amiibos":{}}"#.data(using: .utf8)!
        let emptyTransport = StubTransport(responses: [
            AmiiboCatalog.amiiboJSONURL: .success(emptyAmiibo),
            AmiiboCatalog.gamesInfoJSONURL: .success(#"{"amiibos":{}}"#.data(using: .utf8)!),
        ])
        do {
            _ = try await AmiiboCatalog.load(cacheDirectory: cacheDir, transport: emptyTransport)
            XCTFail("Expected emptyCatalog error")
        } catch {
            XCTAssertNil(AmiiboCatalog.readCache(in: cacheDir), "Empty catalogs must never be cached")
        }

        let validAmiibo = #"{"amiibos":{"0x0181010100b40502":{"name":"Isabelle - Winter"}}}"#.data(using: .utf8)!
        let validGames = #"{"amiibos":{}}"#.data(using: .utf8)!
        let live = StubTransport(responses: [
            AmiiboCatalog.amiiboJSONURL: .success(validAmiibo),
            AmiiboCatalog.gamesInfoJSONURL: .success(validGames),
        ])
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try await AmiiboCatalog.load(cacheDirectory: cacheDir, transport: live, now: t0)
        XCTAssertEqual(first.source, .network)
        XCTAssertEqual(first.catalog.entries.count, 1)

        // Within 7-day TTL, even a failing transport returns fresh cache without error.
        let withinTTL = try await AmiiboCatalog.load(
            cacheDirectory: cacheDir,
            transport: failing,
            now: t0.addingTimeInterval(3 * 24 * 3600)
        )
        XCTAssertEqual(withinTTL.source, .freshCache)
        XCTAssertNil(withinTTL.refreshError)

        // After 7-day TTL when offline, gracefully falls back to stale cache with refresh error info.
        let expired = try await AmiiboCatalog.load(
            cacheDirectory: cacheDir,
            transport: failing,
            now: t0.addingTimeInterval(8 * 24 * 3600)
        )
        XCTAssertEqual(expired.source, .staleCache)
        XCTAssertNotNil(expired.refreshError)
        XCTAssertEqual(expired.catalog.entries.count, 1)
    }

    // MARK: - Local File Store & Validation

    func testLocalStoreGenerateImportRejectAndRemove() throws {
        let support = tempRoot.appendingPathComponent("support", isDirectory: true)
        let files = AmiiboFiles(titleID: "01006f8002326000", support: support)
        XCTAssertEqual(
            files.folder.path,
            support.appendingPathComponent("nxnative/01006F8002326000/amiibo").path
        )

        let entry = AmiiboEntry(
            id: "0181010100b40502",
            name: "Isabelle - Winter",
            amiiboSeries: "Animal Crossing",
            gameSeries: "Animal Crossing",
            type: "Card"
        )
        let written = try files.writeGenerated(entry: entry)
        XCTAssertEqual(written.fileName, "Isabelle_Winter_00b405.bin")
        XCTAssertEqual(files.listLocal().map(\.fileName), ["Isabelle_Winter_00b405.bin"])

        // Invalid external file must be rejected.
        let badURL = tempRoot.appendingPathComponent("corrupt.bin")
        try Data(repeating: 0x11, count: 540).write(to: badURL)
        XCTAssertThrowsError(try files.importBinFiles(from: [badURL]))

        // Valid external file must import cleanly.
        let goodURL = tempRoot.appendingPathComponent("CustomLink.bin")
        try AmiiboNTAG215.generate(idHex: "0100000000040002").write(to: goodURL)
        let imported = try files.importBinFiles(from: [goodURL, badURL])
        XCTAssertEqual(imported.imported.map(\.fileName), ["CustomLink.bin"])
        XCTAssertEqual(imported.rejected, ["corrupt.bin"])
        XCTAssertEqual(files.listLocal().count, 2)

        // Path traversal removal must be rejected.
        XCTAssertThrowsError(try files.removeLocal(fileName: "../escape.bin"))
        try files.removeLocal(fileName: "CustomLink.bin")
        XCTAssertEqual(files.listLocal().map(\.fileName), ["Isabelle_Winter_00b405.bin"])
    }

    // MARK: - Device Sync Path Mapping & Dual Target Sync

    func testDeviceSyncMatchesStandaloneAndSharedShellAndPushesToBoth() throws {
        let tid = "01006F8002326000"
        let apps = [
            InstalledApp(bundle: "com.apple.mobilesafari", name: "Safari"),
            InstalledApp(bundle: "io.github.lumysia.nx2apple-online.shell.TEAM123", name: "NX2Apple"),
            InstalledApp(bundle: "org.nxnative.01006f8002326000.TEAM123", name: "Animal Crossing"),
        ]

        let targets = AmiiboDeviceSync.matchTargets(in: apps, titleID: tid)
        XCTAssertEqual(targets.map(\.kind), [.standalone, .sharedShell])
        XCTAssertEqual(
            targets[0].destinationPath(titleID: tid, fileName: "Isabelle_Winter_00b405.bin"),
            "Documents/amiibo/Isabelle_Winter_00b405.bin"
        )
        XCTAssertEqual(
            targets[1].destinationPath(titleID: tid, fileName: "Isabelle_Winter_00b405.bin"),
            "Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin"
        )

        let files = AmiiboFiles(titleID: tid, support: tempRoot)
        let entry = AmiiboEntry(id: "0181010100b40502", name: "Isabelle - Winter", amiiboSeries: "", gameSeries: "", type: "")
        _ = try files.writeGenerated(entry: entry)

        var recordedCommands: [[String]] = []
        let fakeDevicectl = DeviceControl { args in
            recordedCommands.append(args)
            if args.starts(with: ["device", "info", "apps"]), let outIdx = args.firstIndex(of: "--json-output"), outIdx + 1 < args.count {
                let json = """
                {
                  "result": {
                    "apps": [
                      { "bundleIdentifier": "org.nxnative.01006f8002326000.TEAM123", "name": "ACNH" },
                      { "bundleIdentifier": "io.github.lumysia.nx2apple-online.shell.TEAM123", "name": "NX2Apple" }
                    ]
                  }
                }
                """
                try? json.data(using: .utf8)?.write(to: URL(fileURLWithPath: args[outIdx + 1]))
                return (true, "")
            }
            return (true, "copied")
        }

        let outcome = try AmiiboDeviceSync.pushToDevice(
            files: files,
            device: "00008150-TEST",
            devicectl: fakeDevicectl,
            scratch: tempRoot
        )
        XCTAssertEqual(outcome.pushedFiles, 1)
        XCTAssertEqual(outcome.targets.count, 2)
        XCTAssertTrue(outcome.failedTargets.isEmpty)

        let copyCommands = recordedCommands.filter { $0.starts(with: ["device", "copy", "to"]) }
        XCTAssertEqual(copyCommands.count, 2)
        XCTAssertTrue(copyCommands[0].contains("Documents/amiibo/Isabelle_Winter_00b405.bin"))
        XCTAssertTrue(copyCommands[0].contains("org.nxnative.01006f8002326000.TEAM123"))
        XCTAssertTrue(copyCommands[1].contains("Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin"))
        XCTAssertTrue(copyCommands[1].contains("io.github.lumysia.nx2apple-online.shell.TEAM123"))
        XCTAssertFalse(copyCommands.flatMap { $0 }.contains("--remove-existing-content"))
    }

    func testShellInstallerBestEffortSyncLogsFailureWithoutThrowing() throws {
        struct RecordingRunner: ProcessRunner {
            let status: Int32
            let recorder: LockedRecorder
            func capture(_ launch: ProcessLaunch) -> ProcessResult {
                recorder.record(launch.arguments)
                return ProcessResult(started: true, status: status, out: status == 0 ? "ok\n" : "refused\n", err: "")
            }
            func stream(_ launch: ProcessLaunch, line: @escaping (String) -> Void) -> Bool {
                recorder.record(launch.arguments)
                line(status == 0 ? "ok" : "refused")
                return status == 0
            }
            func streamLines(_ launch: ProcessLaunch, started: @escaping (RunningProcess) -> Void, line: @escaping (String) -> Void) -> ProcessResult {
                recorder.record(launch.arguments)
                line(status == 0 ? "ok" : "refused")
                return ProcessResult(started: true, status: status, out: status == 0 ? "ok\n" : "refused\n", err: "")
            }
            func start(_ launch: ProcessLaunch, onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) throws -> RunningProcess {
                throw NSError(domain: "RecordingRunner", code: 1)
            }
        }

        final class LockedRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _commands: [[String]] = []
            private var _logs: [String] = []
            var commands: [[String]] { lock.withLock { _commands } }
            var logs: [String] { lock.withLock { _logs } }
            func record(_ cmd: [String]) { lock.withLock { _commands.append(cmd) } }
            func log(_ line: String) { lock.withLock { _logs.append(line) } }
        }

        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let support = fakeHome.appendingPathComponent("Library/Application Support", isDirectory: true)
        let tid = "01006F8002326000"

        // When no local Amiibo files exist, syncLocalAmiiboIfPresent must be a no-op.
        let emptyRecorder = LockedRecorder()
        var installer = ShellInstaller(
            xcrun: "/usr/bin/xcrun",
            repo: tempRoot.path,
            python: "/usr/bin/python3",
            root: tempRoot.path,
            device: "DEV-1",
            team: "TEAM"
        )
        installer.home = fakeHome.path
        installer.runner = RecordingRunner(status: 0, recorder: emptyRecorder)
        installer.log = { emptyRecorder.log($0) }
        installer.syncLocalAmiiboIfPresent(titleID: tid, bundleID: "io.github.lumysia.nx2apple-online.shell")
        XCTAssertTrue(emptyRecorder.commands.isEmpty)

        // When local Amiibo files exist, failures are logged without blocking the caller.
        let files = AmiiboFiles(titleID: tid, support: support)
        _ = try files.writeGenerated(entry: AmiiboEntry(id: "0181010100b40502", name: "Isabelle - Winter", amiiboSeries: "", gameSeries: "", type: ""))

        let failingRecorder = LockedRecorder()
        installer.runner = RecordingRunner(status: 1, recorder: failingRecorder)
        installer.log = { failingRecorder.log($0) }
        installer.syncLocalAmiiboIfPresent(titleID: tid, bundleID: "io.github.lumysia.nx2apple-online.shell")
        XCTAssertEqual(failingRecorder.commands.count, 1)
        XCTAssertTrue(failingRecorder.commands[0].contains("Documents/games/01006F8002326000/amiibo/Isabelle_Winter_00b405.bin"))
        XCTAssertTrue(failingRecorder.logs.joined().contains("amiibo: skipped Isabelle_Winter_00b405.bin"))
    }
}
