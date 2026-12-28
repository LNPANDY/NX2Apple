import Foundation
import NXCore
import NXLauncher

/// Finding the game on the device itself, so the Saves sheet needs neither the launcher's install record nor the signed app
/// it cached (#250): a game exported as an IPA and signed by another tool (LCSign, Sideloadly, AltStore) has a data container
/// the Mac can read all the same, under whatever bundle ID that tool gave it.
enum SaveDiscovery {
    static func listCommand(device: String, json: String) -> [String] { InstalledApps.listArguments(device: device, json: json) }

    /// `result.apps` of the listing (NXCore, shared with the shared app's data send). nil for JSON that cannot be read.
    static func parseApps(_ data: Data) -> [InstalledApp]? { InstalledApps.parse(data) }

    /// The apps on the device. A failure is the device's (not connected, locked, timed out), never "no apps".
    static func apps(device: String, devicectl: DeviceControl, scratch: URL = FileManager.default.temporaryDirectory) throws -> [InstalledApp] {
        let json = scratch.appendingPathComponent("nxnative-apps-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: json) }
        let r = devicectl.run(listCommand(device: device, json: json.path))
        guard r.ok, let data = try? Data(contentsOf: json) else { throw SaveTransfer.failure(r.output) }
        guard let apps = parseApps(data) else { throw SaveTransfer.Failure.device("devicectl") }
        return apps
    }

    /// The installed app that is this game, best match first: the bundle ID this launcher recorded, the launcher's own
    /// (`org.nxnative.<title ID>`), any bundle ID with the title ID in it (a team suffix like `org.nxnative.<title ID>.<team>`, a re-signer's prefix), then the
    /// app's display name against the game's name or its title ID. Of equal matches the first by bundle ID wins, so the
    /// answer does not change between refreshes.
    static func match(_ apps: [InstalledApp], titleID: String, name: String, recordedBundle: String?) -> InstalledApp? {
        let id = titleID.lowercased(), wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        func rank(_ app: InstalledApp) -> Int? {
            let bundle = app.bundle.lowercased(), shown = app.name.trimmingCharacters(in: .whitespaces).lowercased()
            if let recordedBundle, !recordedBundle.isEmpty, app.bundle == recordedBundle { return 0 }
            if !id.isEmpty, bundle == "org.nxnative." + id { return 1 }
            if !id.isEmpty, bundle.contains(id) { return 2 }
            if !wanted.isEmpty, shown == wanted { return 3 }
            if !id.isEmpty, shown.contains(id) { return 3 }
            return nil
        }
        return apps.compactMap { app in rank(app).map { (rank: $0, app: app) } }
            .min { ($0.rank, $0.app.bundle) < ($1.rank, $1.app.bundle) }?.app
    }

    /// The game's app on one device and what its save holds. nil when the device has no app that is this game. `template`
    /// carries the Mac side and the title ID (its device and bundle are replaced).
    static func find(template: SaveTransfer, name: String, recordedBundle: String?, device: String) throws -> (transfer: SaveTransfer, contents: SaveTransfer.Contents)? {
        let installed = try apps(device: device, devicectl: template.devicectl, scratch: template.scratch)
        guard let app = match(installed, titleID: template.titleID, name: name, recordedBundle: recordedBundle) else { return nil }
        var transfer = SaveTransfer(
            titleID: template.titleID,
            macSave: template.macSave,
            legacySave: template.legacySave,
            device: device,
            bundle: app.bundle,
            devicectl: template.devicectl,
            userSlot: template.userSlot
        )
        transfer.scratch = template.scratch
        transfer.now = template.now
        return (transfer, try transfer.readDevice())
    }
}

/// PLAN-03: Per-device row cache and serial background query model for multiple Apple devices.
///
/// - One `refresh()` calls `listDevices()` once, immediately marks offline devices `.offline` and online devices `.queued`,
///   then runs `SaveDiscovery.find` sequentially on a single serial worker queue.
/// - Timeouts count from dequeue time and wait for the command to exit before starting the next device.
/// - Writes preempt queued reads; switching player/folder, unplugging, uninstalling, or closing invalidates stale results.
/// - Preserves legacy `selected / deviceState / found / deviceSave / select(_:)` API for existing tests and Gallery.
final class SavesModel: ObservableObject {
    enum DeviceState: Equatable {
        case noDevices                     // no paired iPhone or iPad
        case notConnected                  // the chosen device is paired but not connected: nothing is asked of it
        case notInstalled                  // connected, and this game is not on it
        case reading
        case ready(SaveTransfer.Contents)
        case failed(String)                // devicectl's last line
        case timedOut
    }

    /// PLAN-03 + R2-03A: Independent query and cache state per Apple device.
    struct AppleRowState: Identifiable, Equatable {
        enum Status: Equatable {
            case idle
            case queued
            case reading
            case ready(SaveTransfer.Contents)
            case offline
            case notInstalled
            case failed(String)
            case timedOut
        }

        var id: String { device.id }
        var device: AppleDevice
        var status: Status
        var cachedContents: SaveTransfer.Contents?
        var transfer: SaveTransfer?
        var updatedAt: Date?
        var batchGeneration: UInt64
        var rowGeneration: UInt64
        var isStaleCache: Bool

        init(
            device: AppleDevice,
            status: Status,
            cachedContents: SaveTransfer.Contents? = nil,
            transfer: SaveTransfer? = nil,
            updatedAt: Date? = nil,
            batchGeneration: UInt64 = 0,
            rowGeneration: UInt64 = 0,
            isStaleCache: Bool = false
        ) {
            self.device = device
            self.status = status
            self.cachedContents = cachedContents
            self.transfer = transfer
            self.updatedAt = updatedAt
            self.batchGeneration = batchGeneration
            self.rowGeneration = rowGeneration
            self.isStaleCache = isStaleCache
        }

        static func == (lhs: AppleRowState, rhs: AppleRowState) -> Bool {
            lhs.device == rhs.device
                && lhs.status == rhs.status
                && lhs.cachedContents == rhs.cachedContents
                && lhs.transfer?.device == rhs.transfer?.device
                && lhs.transfer?.bundle == rhs.transfer?.bundle
                && lhs.transfer?.macSave == rhs.transfer?.macSave
                && lhs.transfer?.userSlot == rhs.transfer?.userSlot
                && lhs.updatedAt == rhs.updatedAt
                && lhs.batchGeneration == rhs.batchGeneration
                && lhs.rowGeneration == rhs.rowGeneration
                && lhs.isStaleCache == rhs.isStaleCache
        }
    }

    private(set) var template: SaveTransfer  // the Mac side, and the title ID
    let name: String
    let recordedBundle: String?
    let recordedDevice: String
    let installTarget: String              // the device Builds installs to
    let listDevices: () -> [AppleDevice]
    var timeout: TimeInterval
    var rememberChoice: (String) -> Void
    private var remembered: String

    @Published private(set) var devices: [AppleDevice] = []
    @Published private(set) var appleRows: [AppleRowState] = []
    @Published private(set) var selected = ""
    @Published private(set) var deviceState = DeviceState.reading
    @Published private(set) var macSave = SaveTransfer.Contents()
    @Published private(set) var macLocation: SaveTransfer.MacLocation
    @Published private(set) var found: SaveTransfer?   // the game's app on the selected device, once it is ready
    @Published private(set) var isRefreshingBatch = false
    @Published private(set) var isPriorityWriting = false

    private let serialWorkerQueue = DispatchQueue(label: "org.nxnative.savesdiscovery.serial", qos: .userInitiated)
    private let stateLock = NSLock()
    private var activeBatchGeneration: UInt64 = 0
    private var rowGenerationCounter: UInt64 = 0
    private var writePriorityActive = false
    private var interruptedDeviceIDsForWrite: [String] = []
    private var started = false
    private var cacheKeyContext: String

    init(template: SaveTransfer, name: String, recordedBundle: String?, recordedDevice: String, installTarget: String,
         remembered: String = "", rememberChoice: @escaping (String) -> Void = { _ in },
         listDevices: @escaping () -> [AppleDevice], timeout: TimeInterval = 30) {
        self.template = template; self.name = name; self.recordedBundle = recordedBundle; self.recordedDevice = recordedDevice
        self.installTarget = installTarget; self.remembered = remembered; self.rememberChoice = rememberChoice
        self.listDevices = listDevices; self.timeout = timeout
        self.macLocation = template.macLocation()
        self.macSave = template.readMac()
        self.cacheKeyContext = Self.makeContextKey(template: template, recordedBundle: recordedBundle)
    }

    private static func makeContextKey(template: SaveTransfer, recordedBundle: String?) -> String {
        "\(template.titleID.uppercased())|\(template.userSlot)|\(template.macSave.standardizedFileURL.path)|\(recordedBundle ?? "")"
    }

    private func currentGenerationLocked() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeBatchGeneration
    }

    private func bumpGenerationLocked() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeBatchGeneration &+= 1
        return activeBatchGeneration
    }

    private func nextRowGenerationLocked() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        rowGenerationCounter &+= 1
        return rowGenerationCounter
    }

    /// Invalidates old caches and in-flight queries when switching player, folder, or template (PLAN-03).
    func updateTemplate(_ newTemplate: SaveTransfer) {
        let newContextKey = Self.makeContextKey(template: newTemplate, recordedBundle: recordedBundle)
        let contextChanged = (newContextKey != cacheKeyContext)
        template = newTemplate
        cacheKeyContext = newContextKey
        macSave = newTemplate.readMac()
        macLocation = newTemplate.macLocation()

        if contextChanged {
            _ = bumpGenerationLocked()
            isRefreshingBatch = false
            resetActiveRowsToRetryable(markReadyAsStale: true, recordInterrupted: false)
            for idx in appleRows.indices {
                let row = appleRows[idx]
                if let existing = row.transfer {
                    var copy = SaveTransfer(
                        titleID: existing.titleID,
                        macSave: newTemplate.macSave,
                        legacySave: newTemplate.legacySave,
                        device: existing.device,
                        bundle: existing.bundle,
                        devicectl: existing.devicectl,
                        userSlot: newTemplate.userSlot
                    )
                    copy.scratch = existing.scratch
                    copy.now = existing.now
                    appleRows[idx].transfer = copy
                }
            }
            if let existing = found {
                var updated = SaveTransfer(
                    titleID: existing.titleID,
                    macSave: newTemplate.macSave,
                    legacySave: newTemplate.legacySave,
                    device: existing.device,
                    bundle: existing.bundle,
                    devicectl: existing.devicectl,
                    userSlot: newTemplate.userSlot
                )
                updated.scratch = existing.scratch
                updated.now = existing.now
                found = updated
            }
            syncSelectedSummaryFromRows()
        }
    }

    /// R2-03A: Moves all `.queued` or `.reading` rows to retryable state so no row stays stuck in `.reading`.
    private func resetActiveRowsToRetryable(markReadyAsStale: Bool, recordInterrupted: Bool) {
        var interrupted: [String] = []
        for idx in appleRows.indices {
            switch appleRows[idx].status {
            case .queued, .reading:
                if recordInterrupted {
                    interrupted.append(appleRows[idx].device.id)
                }
                if let cached = appleRows[idx].cachedContents {
                    appleRows[idx].status = .ready(cached)
                    appleRows[idx].isStaleCache = true
                } else {
                    appleRows[idx].status = .idle
                    appleRows[idx].isStaleCache = false
                }
                appleRows[idx].transfer = nil
            case .ready:
                if markReadyAsStale {
                    appleRows[idx].isStaleCache = true
                }
            case .idle, .offline, .notInstalled, .failed, .timedOut:
                break
            }
        }
        if recordInterrupted {
            for id in interrupted where !interruptedDeviceIDsForWrite.contains(id) {
                interruptedDeviceIDsForWrite.append(id)
            }
        }
    }

    func refreshMacOnly() {
        macSave = template.readMac()
        macLocation = template.macLocation()
    }

    /// Cancels in-flight queries and clears runtime state when the sheet closes.
    func invalidate() {
        _ = bumpGenerationLocked()
        isRefreshingBatch = false
        resetActiveRowsToRetryable(markReadyAsStale: false, recordInterrupted: false)
        syncSelectedSummaryFromRows()
    }

    /// R3-03 + R3-06: Captures read-only confirmation snapshots on the same serial worker queue (no main-thread I/O or concurrent `devicectl`).
    func enqueueSerialRead<T: Sendable>(
        operation: @escaping @Sendable () -> T,
        completion: @escaping @MainActor (T) -> Void
    ) {
        serialWorkerQueue.async {
            let outcome = operation()
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    /// PLAN-03 + R2-03A: Writes preempt queued reads by canceling pending batches and resetting running rows,
    /// running on the same `serialWorkerQueue` after the active `devicectl` exits,
    /// then automatically resuming reads for the target and any interrupted devices (max concurrency 1).
    func enqueuePriorityWrite<T: Sendable>(
        deviceID: String,
        operation: @escaping @Sendable () -> T,
        completion: @escaping @MainActor (T) -> Void
    ) {
        beginWritePriority()
        serialWorkerQueue.async { [weak self] in
            let outcome = operation()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.endWritePriority()
                completion(outcome)
                self.resumeRefreshAfterWrite(targetDeviceID: deviceID)
            }
        }
    }

    func beginWritePriority() {
        stateLock.lock()
        writePriorityActive = true
        activeBatchGeneration &+= 1
        stateLock.unlock()
        isRefreshingBatch = false
        isPriorityWriting = true
        resetActiveRowsToRetryable(markReadyAsStale: false, recordInterrupted: true)
        syncSelectedSummaryFromRows()
    }

    func endWritePriority() {
        stateLock.lock()
        writePriorityActive = false
        stateLock.unlock()
        isPriorityWriting = false
    }

    /// Refreshes the target device first after a write completes, then resumes reads interrupted by write priority (R2-03A).
    func resumeRefreshAfterWrite(targetDeviceID: String) {
        macSave = template.readMac()
        macLocation = template.macLocation()
        var targets: [String] = [targetDeviceID]
        for id in interruptedDeviceIDsForWrite where !targets.contains(id) {
            targets.append(id)
        }
        interruptedDeviceIDsForWrite.removeAll()
        startBatch(relist: false, prioritizeDeviceID: targetDeviceID, onlyDeviceIDs: Set(targets))
    }

    func row(for deviceID: String) -> AppleRowState? {
        appleRows.first { $0.device.id == deviceID }
    }

    func hasDuplicateName(_ name: String) -> Bool {
        appleRows.filter { $0.device.name == name }.count > 1
    }

    var isReading: Bool {
        if isPriorityWriting { return true }
        if deviceState == .reading { return true }
        return isRefreshingBatch || appleRows.contains {
            if case .queued = $0.status { return true }
            if case .reading = $0.status { return true }
            return false
        }
    }

    var canRefresh: Bool { !isReading }
    var deviceSave: SaveTransfer.Contents? { if case .ready(let c) = deviceState { return c }; return nil }
    var selectedDevice: AppleDevice? { devices.first { $0.id == selected } }
    var showsSelector: Bool { devices.count > 1 }

    static func defaultDevice(in list: [AppleDevice], remembered: String, recorded: String, installTarget: String) -> String? {
        let preferred = [remembered, recorded, installTarget].filter { !$0.isEmpty }
        if let id = preferred.first(where: { id in list.contains { $0.id == id && $0.reachable } }) { return id }
        if let first = list.first(where: \.reachable) { return first.id }
        return preferred.first { id in list.contains { $0.id == id } } ?? list.first?.id
    }

    /// The state gallery: the sheet in `state` with one stand-in device, nothing is asked (DesignGallery).
    func showForGallery(_ state: DeviceState) {
        started = true
        isRefreshingBatch = false
        if state != .noDevices {
            let dev = AppleDevice(id: "gallery-iphone", name: "iPhone", model: "iPhone17,1", os: "26.1", reachable: state != .notConnected)
            devices = [dev]
            selected = dev.id
            let rowStatus: AppleRowState.Status = {
                switch state {
                case .notConnected: return .offline
                case .notInstalled: return .notInstalled
                case .reading: return .reading
                case .ready(let c): return .ready(c)
                case .failed(let s): return .failed(s)
                case .timedOut: return .timedOut
                case .noDevices: return .offline
                }
            }()
            appleRows = [AppleRowState(device: dev, status: rowStatus, cachedContents: nil, transfer: nil, updatedAt: Date())]
        } else {
            devices = []
            appleRows = []
            selected = ""
        }
        deviceState = state
    }

    /// Full refresh: calls `listDevices` once, marks offline immediately, queues online devices, and queries sequentially.
    func refresh() {
        guard canRefresh else { return }
        startBatch(relist: true, prioritizeDeviceID: nil)
    }

    /// The sheet opened: the first query.
    func begin() {
        guard !started else { return }
        started = true
        startBatch(relist: true, prioritizeDeviceID: nil)
    }

    /// Compatibility helper that moves the selected device to the front of the queue and refreshes.
    func select(_ id: String) {
        guard id != selected || !isReading else { return }
        selected = id
        remembered = id
        rememberChoice(id)
        syncSelectedSummaryFromRows()
        if let row = row(for: id), case .ready = row.status, !row.isStaleCache {
            return
        }
        startBatch(relist: false, prioritizeDeviceID: id)
    }

    /// Refreshes a single device against the local save after a write completes (PLAN-03 + R2-03A).
    func refreshDeviceAfterWrite(_ deviceID: String) {
        resumeRefreshAfterWrite(targetDeviceID: deviceID)
    }

    private func syncSelectedSummaryFromRows() {
        if devices.isEmpty || selected.isEmpty {
            deviceState = isRefreshingBatch ? .reading : .noDevices
            found = nil
            return
        }
        guard let row = appleRows.first(where: { $0.device.id == selected }) else {
            deviceState = isRefreshingBatch ? .reading : .noDevices
            found = nil
            return
        }
        switch row.status {
        case .idle:
            deviceState = row.device.reachable ? .ready(row.cachedContents ?? SaveTransfer.Contents()) : .notConnected
            found = nil
        case .queued, .reading:
            deviceState = .reading
            found = nil
        case .offline:
            deviceState = .notConnected
            found = nil
        case .notInstalled:
            deviceState = .notInstalled
            found = nil
        case .ready(let c):
            deviceState = .ready(c)
            found = row.isStaleCache ? nil : row.transfer
        case .failed(let s):
            deviceState = .failed(s)
            found = nil
        case .timedOut:
            deviceState = .timedOut
            found = nil
        }
    }

    private func startBatch(relist: Bool, prioritizeDeviceID: String?, onlyDeviceIDs: Set<String>? = nil) {
        let batchGen = bumpGenerationLocked()
        macSave = template.readMac()
        macLocation = template.macLocation()
        isRefreshingBatch = true
        if onlyDeviceIDs == nil {
            deviceState = .reading
            found = nil
        }

        let previousRowsByID = Dictionary(uniqueKeysWithValues: appleRows.map { ($0.device.id, $0) })
        let knownDevices = devices
        let currentSelected = selected
        let templateSnapshot = template
        let gameName = name
        let bundleHint = recordedBundle
        let rememberedID = remembered
        let recordedID = recordedDevice
        let installID = installTarget
        let listDevicesFn = listDevices
        let perDeviceTimeout = timeout

        serialWorkerQueue.async { [weak self] in
            guard let self else { return }
            guard self.currentGenerationLocked() == batchGen else { return }

            let list = relist ? listDevicesFn() : knownDevices
            guard self.currentGenerationLocked() == batchGen else { return }

            let chosenID = (list.contains { $0.id == currentSelected }
                ? currentSelected
                : SavesModel.defaultDevice(in: list, remembered: rememberedID, recorded: recordedID, installTarget: installID)) ?? ""

            // Build initial batch rows: offline marked .offline (keeping stale cache), online marked .queued
            let initialRows: [AppleRowState] = list.map { dev in
                let prev = previousRowsByID[dev.id]
                let prevContents: SaveTransfer.Contents? = {
                    if let prev {
                        if case .ready(let c) = prev.status { return c }
                        return prev.cachedContents
                    }
                    return nil
                }()
                if let onlyDeviceIDs, !onlyDeviceIDs.contains(dev.id), let prev {
                    var kept = prev
                    kept.device = dev
                    // R2-03A: Non-target rows must never remain stuck in .reading / .queued.
                    if case .reading = kept.status {
                        kept.status = prevContents.map { .ready($0) } ?? .idle
                        kept.isStaleCache = prevContents != nil
                    } else if case .queued = kept.status {
                        kept.status = prevContents.map { .ready($0) } ?? .idle
                        kept.isStaleCache = prevContents != nil
                    }
                    return kept
                }
                if !dev.reachable {
                    return AppleRowState(
                        device: dev,
                        status: .offline,
                        cachedContents: prevContents,
                        transfer: nil,
                        updatedAt: prev?.updatedAt,
                        batchGeneration: batchGen,
                        rowGeneration: prev?.rowGeneration ?? 0,
                        isStaleCache: prevContents != nil
                    )
                }
                return AppleRowState(
                    device: dev,
                    status: .queued,
                    cachedContents: prevContents,
                    transfer: nil,
                    updatedAt: prev?.updatedAt,
                    batchGeneration: batchGen,
                    rowGeneration: prev?.rowGeneration ?? 0,
                    isStaleCache: prevContents != nil
                )
            }

            // Order online devices with selected/prioritizeDeviceID first, preserving relative order for the rest
            var onlineIDs = initialRows.compactMap { row -> String? in
                guard case .queued = row.status else { return nil }
                return row.device.id
            }
            if let priority = prioritizeDeviceID ?? (chosenID.isEmpty ? nil : chosenID),
               let idx = onlineIDs.firstIndex(of: priority) {
                let first = onlineIDs.remove(at: idx)
                onlineIDs.insert(first, at: 0)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGenerationLocked() == batchGen else { return }
                self.devices = list
                self.selected = chosenID
                self.appleRows = initialRows
                if onlineIDs.isEmpty {
                    self.isRefreshingBatch = false
                }
                self.syncSelectedSummaryFromRows()
            }

            // Run SaveDiscovery.find strictly serially: timeout counts from dequeue time, advancing only after the call returns.
            for devID in onlineIDs {
                guard self.currentGenerationLocked() == batchGen else { break }
                let rowGen = self.nextRowGenerationLocked()

                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentGenerationLocked() == batchGen else { return }
                    if let idx = self.appleRows.firstIndex(where: { $0.device.id == devID }) {
                        self.appleRows[idx].status = .reading
                        self.appleRows[idx].batchGeneration = batchGen
                        self.appleRows[idx].rowGeneration = rowGen
                    }
                    self.syncSelectedSummaryFromRows()
                }

                // Arm a dequeue-time timeout hint while keeping the underlying worker strictly serial.
                let timeoutFiredLock = NSLock()
                var timedOutUI = false
                let timeoutWork = DispatchWorkItem { [weak self] in
                    guard let self, self.currentGenerationLocked() == batchGen else { return }
                    timeoutFiredLock.lock()
                    timedOutUI = true
                    timeoutFiredLock.unlock()
                    if let idx = self.appleRows.firstIndex(where: { $0.device.id == devID && $0.rowGeneration == rowGen }) {
                        if case .reading = self.appleRows[idx].status {
                            self.appleRows[idx].status = .timedOut
                            self.appleRows[idx].transfer = nil
                        }
                    }
                    let hasMorePending = self.appleRows.contains { row in
                        if case .queued = row.status { return true }
                        if case .reading = row.status { return true }
                        return false
                    }
                    if !hasMorePending {
                        self.isRefreshingBatch = false
                    }
                    self.syncSelectedSummaryFromRows()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + perDeviceTimeout, execute: timeoutWork)

                var outcomeStatus: AppleRowState.Status
                var outcomeTransfer: SaveTransfer?
                var outcomeContents: SaveTransfer.Contents?
                do {
                    if let hit = try SaveDiscovery.find(
                        template: templateSnapshot,
                        name: gameName,
                        recordedBundle: bundleHint,
                        device: devID
                    ) {
                        outcomeStatus = .ready(hit.contents)
                        outcomeTransfer = hit.transfer
                        outcomeContents = hit.contents
                    } else {
                        outcomeStatus = .notInstalled
                        outcomeTransfer = nil
                        outcomeContents = nil
                    }
                } catch SaveTransfer.Failure.timeout {
                    outcomeStatus = .timedOut
                } catch SaveTransfer.Failure.device(let line) {
                    outcomeStatus = .failed(line)
                } catch {
                    outcomeStatus = .failed(error.localizedDescription)
                }

                timeoutWork.cancel()

                timeoutFiredLock.lock()
                let didTimeOut = timedOutUI
                timeoutFiredLock.unlock()
                let finishedAt = Date()

                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentGenerationLocked() == batchGen else { return }
                    if let idx = self.appleRows.firstIndex(where: { $0.device.id == devID && $0.rowGeneration == rowGen }) {
                        if !didTimeOut {
                            self.appleRows[idx].status = outcomeStatus
                            self.appleRows[idx].transfer = outcomeTransfer
                            if let outcomeContents {
                                self.appleRows[idx].cachedContents = outcomeContents
                            } else if case .notInstalled = outcomeStatus {
                                self.appleRows[idx].cachedContents = nil
                            }
                            self.appleRows[idx].updatedAt = finishedAt
                            self.appleRows[idx].isStaleCache = false
                        }
                    }
                    self.syncSelectedSummaryFromRows()
                }
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGenerationLocked() == batchGen else { return }
                self.isRefreshingBatch = false
                self.syncSelectedSummaryFromRows()
            }
        }
    }
}
