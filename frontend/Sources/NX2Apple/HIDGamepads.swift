import PadDiagram
import Foundation
import GameController
import IOKit.hid
import NXCore

extension Notification.Name {
    static let hidPadsChanged = Notification.Name("NX2Apple.hidPadsChanged")
    static let hidPadInput = Notification.Name("NX2Apple.hidPadInput")
}

/// A narrow, non-exclusive raw-HID fallback for physical gamepads that GameController does not list.
/// On macOS 27 an 8BitDo Ultimate 2C over Bluetooth pairs, is seen by IOKit and never shows up in
/// `GCController.controllers()` (moonlight-stream/moonlight-qt#2017, the same regression Moonlight
/// works around with SDL_JOYSTICK_MFI=0), so the launcher and console showed no controller. Matching is
/// restricted before any device is opened: gamepads only (usage page 1, usage 5), never a virtual device
/// (Steam's virtual pads keep `SteamLinkGamepads`), never a GC synthetic device, and a device that
/// `GCController.supportsHIDDevice` claims is left alone unless a re-check confirms GameController
/// still lists no pad of this name (the call is a hint, not a claim: seedds/nxnative#965). A Joy-Con
/// half is also left alone when GameController already lists the merged Joy-Con (L/R): the names do not
/// substring-match, so without that rule the halves showed up again as Xbox-labelled HID pads. Games have
/// their own controller reader, so this supplies launcher and console input only.
final class HIDGamepads {
    static let shared = HIDGamepads()

    struct Input {
        var id: String
        var state: HIDPadState
    }

    /// Nintendo Switch Pro Controller in NS mode (USB or Bluetooth): "Pro Controller".
    static let proVendor = 0x057E
    static let proProduct = 0x2009

    /// Dynamic per-axis stick calibration for Switch Pro controllers (handles third-party pads whose rest center or travel differs from 2048/1500).
    struct ProStickCalibration: Equatable {
        var center: Int = 2048
        var minSpan: Int = 1100
        var maxSpan: Int = 1100
        var initialized = false

        mutating func normalize(_ raw: Int) -> Float {
            let clamped = max(0, min(4095, raw))
            if !initialized {
                if clamped >= 1024 && clamped <= 3072 {
                    center = clamped
                }
                initialized = true
            }
            let delta = clamped - center
            if delta < 0 {
                let mag = -delta
                if mag > minSpan { minSpan = min(2048, mag) }
            } else if delta > 0 {
                if delta > maxSpan { maxSpan = min(2048, delta) }
            }
            let span = Double(delta < 0 ? minSpan : maxSpan)
            return HIDGamepads.proAxis(clamped, center: center, span: span)
        }
    }

    struct ProStickSet: Equatable {
        var lx = ProStickCalibration()
        var ly = ProStickCalibration()
        var rx = ProStickCalibration()
        var ry = ProStickCalibration()
    }

    /// Decodes a Switch Pro Controller input report 0x30 (USB 64 bytes, Bluetooth 49 bytes, report ID first)
    /// into the launcher's pad state: face buttons by the labels printed on them (A is the right button,
    /// matching how GameController names a Nintendo-layout controller), L/R, +/−, the D-pad hat (0 up,
    /// clockwise, 8 neutral) and both 12-bit sticks (rest 2048, y grows up as the launcher reads it).
    static func proState(fromReport report: UnsafePointer<UInt8>, length: Int) -> HIDPadState? {
        guard length >= 12, report[0] == 0x30 else { return nil }
        var state = proButtonsAndHat(fromReport: report)
        let (lx, ly, rx, ry) = proRawSticks(fromReport: report)
        state.lx = proAxis(lx); state.ly = proAxis(ly)
        state.rx = proAxis(rx); state.ry = proAxis(ry)
        return state
    }

    /// Decodes a Switch Pro Controller input report 0x30 using dynamic per-device stick calibration.
    static func proState(fromReport report: UnsafePointer<UInt8>, length: Int, calibration: inout ProStickSet) -> HIDPadState? {
        guard length >= 12, report[0] == 0x30 else { return nil }
        var state = proButtonsAndHat(fromReport: report)
        let (lx, ly, rx, ry) = proRawSticks(fromReport: report)
        state.lx = calibration.lx.normalize(lx); state.ly = calibration.ly.normalize(ly)
        state.rx = calibration.rx.normalize(rx); state.ry = calibration.ry.normalize(ry)
        return state
    }

    private static func proButtonsAndHat(fromReport report: UnsafePointer<UInt8>) -> HIDPadState {
        let b3 = report[3], b4 = report[4], b5 = report[5]
        var state = HIDPadState()
        state.y = b3 & 0x01 != 0   // Y (left)
        state.x = b3 & 0x02 != 0   // X (top)
        state.b = b3 & 0x04 != 0   // B (bottom)
        state.a = b3 & 0x08 != 0   // A (right)
        state.r = b3 & 0x40 != 0
        state.back = b4 & 0x01 != 0    // −
        state.start = b4 & 0x02 != 0   // +
        state.l = b5 & 0x40 != 0
        // The D-pad is four bits in report 0x30 (Down 1, Up 2, Right 4, Left 8); the launcher reads a hat.
        switch (b5 & 0x0F) {
        case 0x02: state.hat = 0   // up
        case 0x06: state.hat = 1   // up-right
        case 0x04: state.hat = 2   // right
        case 0x05: state.hat = 3   // down-right
        case 0x01: state.hat = 4   // down
        case 0x09: state.hat = 5   // down-left
        case 0x08: state.hat = 6   // left
        case 0x0A: state.hat = 7   // up-left
        default: state.hat = -1    // neutral or opposing directions
        }
        return state
    }

    private static func proRawSticks(fromReport report: UnsafePointer<UInt8>) -> (lx: Int, ly: Int, rx: Int, ry: Int) {
        let lx = Int(report[6]) | (Int(report[7]) & 0x0F) << 8
        let ly = Int(report[7]) >> 4 | Int(report[8]) << 4
        let rx = Int(report[9]) | (Int(report[10]) & 0x0F) << 8
        let ry = Int(report[10]) >> 4 | Int(report[11]) << 4
        return (lx, ly, rx, ry)
    }

    /// A 12-bit Pro Controller stick value as −1…1, with a 15 % dead zone and the remaining travel rescaled.
    static func proAxis(_ raw: Int, center: Int = 2048, span: Double = 1500) -> Float {
        let safeSpan = max(256, span)
        let n = Float(max(-1, min(1, Double(raw - center) / safeSpan)))
        let dead: Float = 0.15
        let m = abs(n)
        return m <= dead ? 0 : (n < 0 ? -1 : 1) * (m - dead) / (1 - dead)
    }

    /// Whether GameController's controller is one this reader is already actively driving from raw HID (the Switch Pro
    /// Controller in NS mode), so its GameController profile does not fire duplicate events.
    func covers(_ pad: GCController) -> Bool {
        guard pad.productCategory == "Switch Pro Controller" else { return false }
        let name = pad.vendorName ?? "Pro Controller"
        return devices.values.contains { $0.pro && $0.values > 0 && $0.name == name }
    }

    /// Called when GameController receives real input from a Switch Pro Controller: releases any idle raw-HID Pro device
    /// of the same name so working GameController pads are never blocked, while deferring if raw HID is already active.
    func yieldProControllerIfActive(named productName: String) -> Bool {
        let targetName = productName.isEmpty ? "Pro Controller" : productName
        if devices.values.contains(where: { $0.pro && $0.values > 0 && $0.name == targetName }) {
            return false
        }
        gcActiveProNames.insert(targetName)
        var removed: [String] = []
        for (id, device) in devices where device.pro && device.name == targetName {
            close(device)
            devices.removeValue(forKey: id)
            entries = entries.filter { $0.value != id }
            status[id] = (status[id] ?? device.name) + ": released, GameController delivers input"
            removed.append(id)
        }
        if !removed.isEmpty {
            for id in removed {
                NotificationCenter.default.post(name: .hidPadsChanged, object: self, userInfo: ["removed": id])
            }
            NotificationCenter.default.post(name: .hidPadsChanged, object: self)
        }
        return true
    }

    /// Whether a snapshot in the console inventory comes from the raw Switch Pro reader: it stays listed
    /// even though GameController also lists a "Pro Controller".
    func owns(snapshotID id: String) -> Bool { devices[id]?.pro == true }

    private struct Device {
        var hid: IOHIDDevice
        var name: String
        var state = HIDPadState()
        var values = 0
        /// A Switch Pro Controller in NS mode (057e:2009): read from its report 0x30, because macOS 27.3's
        /// GameController lists it as "Pro Controller" yet sends no button or stick input to apps.
        var pro = false
        var proBuffer: UnsafeMutablePointer<UInt8>?
        var proCalibration = ProStickSet()
    }

    private var manager: IOHIDManager?
    private var devices: [String: Device] = [:]
    private var status: [String: String] = [:]
    private var waiting: [String: DispatchWorkItem] = [:]
    private var gcActiveProNames: Set<String> = []
    /// I/O Registry entry of each device seen, mapped to its id: IOHIDManager hands one entry over once per
    /// matching dictionary (a Bluetooth Pro Controller matches both the gamepad usage and its vendor/product).
    private var entries: [UInt64: String] = [:]
    private var managerResult: IOReturn = kIOReturnSuccess
    private var observers: [NSObjectProtocol] = []

    init(observeSystem: Bool = true) {
        guard observeSystem else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        self.manager = manager
        // Matching is already restricted before we enumerate devices or receive any values. The Switch Pro
        // Controller is matched by its vendor and product too: over USB its primary usage is Joystick (4),
        // not GamePad (5).
        let matches: [[String: Int]] = [
            [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 5],
            [kIOHIDVendorIDKey as String: Self.proVendor, kIOHIDProductIDKey as String: Self.proProduct],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, hid in
            guard let context, result == kIOReturnSuccess else { return }
            Unmanaged<HIDGamepads>.fromOpaque(context).takeUnretainedValue().found(hid)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, hid in
            guard let context else { return }
            Unmanaged<HIDGamepads>.fromOpaque(context).takeUnretainedValue().removed(hid)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        managerResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        // A Joy-Con pair can appear in GameController after HID already claimed the halves: drop them then.
        observers = [
            NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
                self?.dropCoveredDevices()
            }
        ]
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        for device in devices.values { close(device) }
        for item in waiting.values { item.cancel() }
        if let manager {
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    var snapshots: [ConsolePadSnapshot] {
        devices.keys.sorted().compactMap { id in
            devices[id].map { device in
                let name = device.name.isEmpty ? "Game controller" : device.name
                func number(_ key: String) -> Int? {
                    (IOHIDDeviceGetProperty(device.hid, key as CFString) as? NSNumber)?.intValue
                }
                let model = PadModel.match(vendor: number(kIOHIDVendorIDKey), product: number(kIOHIDProductIDKey), name: name)
                let hid = JoyConBattery.shared.reading(forProductName: name)
                return ConsolePadSnapshot(id: id, name: name, category: Self.category(forProductName: name),
                                          playerIndex: nil, battery: hid?.level, charging: hid?.charging ?? false,
                                          canIdentify: false, features: PadFeatures(model))
            }
        }
    }

    /// Only bounded device metadata and counts, never button histories, serials or environment variables.
    var diagnostics: [String] {
        ["HID fallback manager: \(manager == nil ? "not started" : String(format: "0x%08x", managerResult))",
         "HID fallback active: \(devices.count)"] + status.keys.sorted().compactMap { id in
            status[id].map { "\($0), input values: \(devices[id]?.values ?? 0)" }
        }
    }

    /// Product category for the console list: keep a Joy-Con name so it is not labelled Xbox; a Switch Pro
    /// Controller keeps GameController's category (Nintendo glyphs and kind); other HID pads (8BitDo and
    /// similar) keep the Xbox layout that the launcher already maps.
    static func category(forProductName name: String) -> String {
        let n = name.lowercased().replacingOccurrences(of: "-", with: "")
        if n.contains("joycon") { return name }
        if n.contains("pro controller") { return "Switch Pro Controller" }
        return "Xbox"
    }

    /// Whether GameController already covers this HID product: the same name, or a Joy-Con half under a listed pair.
    static func coveredByGameController(productName: String, controllers: [(vendor: String?, category: String)]) -> Bool {
        guard !productName.isEmpty else { return false }
        if controllers.contains(where: { ($0.vendor ?? "").contains(productName) || productName.contains($0.vendor ?? "\u{0}") }) {
            return true
        }
        let n = productName.lowercased().replacingOccurrences(of: "-", with: "")
        guard n.contains("joycon"), !n.contains("l/r"), n.contains("(l)") || n.contains("(r)") else { return false }
        return controllers.contains {
            ConsolePadSnapshot.isPairedJoyCon($0.category) || ConsolePadSnapshot.isPairedJoyCon($0.vendor)
        }
    }

    private func id(_ hid: IOHIDDevice) -> String {
        "hid-" + String(UInt(bitPattern: Unmanaged.passUnretained(hid).toOpaque()), radix: 16)
    }

    private func entryID(_ hid: IOHIDDevice) -> UInt64 {
        var entry: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(hid), &entry)
        return entry
    }

    private func name(_ hid: IOHIDDevice) -> String {
        (IOHIDDeviceGetProperty(hid, kIOHIDProductKey as CFString) as? String) ?? ""
    }

    private func gameControllerListing() -> [(vendor: String?, category: String)] {
        GCController.controllers().map { (vendor: $0.vendorName, category: $0.productCategory) }
    }

    private func found(_ hid: IOHIDDevice) {
        let id = id(hid)
        let entry = entryID(hid)
        guard status[id] == nil, entries[entry] == nil else { return }
        func number(_ key: String) -> Int { (IOHIDDeviceGetProperty(hid, key as CFString) as? NSNumber)?.intValue ?? 0 }
        let name = name(hid)
        let vendor = number(kIOHIDVendorIDKey), product = number(kIOHIDProductIDKey)
        let prefix = "\(String(format: "%04x:%04x", vendor, product)) \(name.isEmpty ? "(unnamed)" : name)"
        guard number(kIOHIDVirtualHIDevice) == 0, number("GCSyntheticDevice") == 0 else {
            status[id] = prefix + ": skipped, virtual device"
            return
        }
        // Switch Pro Controller in NS mode: GameController lists it as "Pro Controller" but on macOS 27.3
        // sends no input to apps, and its Nintendo report descriptor does not describe its report 0x30
        // layout, so read that report directly instead of its elements.
        if vendor == Self.proVendor, product == Self.proProduct {
            if gcActiveProNames.contains(name.isEmpty ? "Pro Controller" : name) {
                status[id] = prefix + ": skipped, GameController delivers input"
                return
            }
            entries[entry] = id
            claim(hid, id: id, prefix: prefix, pro: true)
            return
        }
        let elements = IOHIDDeviceCopyMatchingElements(hid, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? []
        let buttons = Set(elements.filter { IOHIDElementGetType($0) == kIOHIDElementTypeInput_Button &&
            IOHIDElementGetUsagePage($0) == 9 && IOHIDElementGetLogicalMin($0) == 0 && IOHIDElementGetLogicalMax($0) == 1
        }.map { Int(IOHIDElementGetUsage($0)) })
        let axes = Set(elements.filter { IOHIDElementGetUsagePage($0) == 1 &&
            [kIOHIDElementTypeInput_Axis, kIOHIDElementTypeInput_Misc].contains(IOHIDElementGetType($0)) &&
            !IOHIDElementIsRelative($0) && IOHIDElementGetLogicalMax($0) > IOHIDElementGetLogicalMin($0)
        }.map { Int(IOHIDElementGetUsage($0)) }.filter { [0x30, 0x31, 0x32, 0x33, 0x34, 0x35].contains($0) })
        let hats = elements.filter { IOHIDElementGetUsagePage($0) == 1 && Int(IOHIDElementGetUsage($0)) == 0x39 &&
            IOHIDElementGetLogicalMax($0) > IOHIDElementGetLogicalMin($0) }
        guard buttons.count >= 6, axes.count >= 2, !hats.isEmpty || axes.count >= 4 else {
            status[id] = prefix + ": skipped, not a readable gamepad layout (buttons \(buttons.count), axes \(axes.count), hat \(hats.count))"
            return
        }
        entries[entry] = id
        if GCController.supportsHIDDevice(hid) {
            // The call is a hint: wait out GameController's hotplug notification, then take the device
            // only if GameController still lists no pad of this name.
            status[id] = prefix + ": waiting for GameController's decision"
            let item = DispatchWorkItem { [weak self] in
                self?.claim(hid, id: id, prefix: prefix)
            }
            waiting[id] = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
            return
        }
        claim(hid, id: id, prefix: prefix)
    }

    private func claim(_ hid: IOHIDDevice, id: String, prefix: String, pro: Bool = false) {
        guard devices[id] == nil, let manager else { entries = entries.filter { $0.value != id }; return }
        waiting.removeValue(forKey: id)
        if !pro {
            guard !Self.coveredByGameController(productName: name(hid), controllers: gameControllerListing()) else {
                status[id] = prefix + ": skipped, GameController lists a pad of this name"
                entries = entries.filter { $0.value != id }
                return
            }
        }
        let result = IOHIDDeviceOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            status[id] = prefix + String(format: ": open failed 0x%08x", result)
            entries = entries.filter { $0.value != id }
            return
        }
        status[id] = prefix + (pro ? ": raw HID, Switch Pro Controller report 0x30" : ": raw HID, GameController does not list it")
        if pro {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
            devices[id] = Device(hid: hid, name: name(hid), pro: true, proBuffer: buffer)
            IOHIDDeviceRegisterInputReportCallback(hid, buffer, 64, { context, result, sender, _, reportID, report, length in
                guard let context, let sender, result == kIOReturnSuccess, reportID == 0x30 else { return }
                let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
                Unmanaged<HIDGamepads>.fromOpaque(context).takeUnretainedValue().readPro(hid: device, report: report, length: length)
            }, Unmanaged.passUnretained(self).toOpaque())
        } else {
            devices[id] = Device(hid: hid, name: name(hid))
            IOHIDDeviceRegisterInputValueCallback(hid, { context, result, _, value in
                guard let context, result == kIOReturnSuccess else { return }
                Unmanaged<HIDGamepads>.fromOpaque(context).takeUnretainedValue().read(value)
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        IOHIDDeviceScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        if pro { enableProStandardInputReport(hid) }
        NotificationCenter.default.post(name: .hidPadsChanged, object: self)
    }

    /// Best-effort subcommand 0x03 0x30 to switch Pro-compatible controllers into standard full input report mode.
    private func enableProStandardInputReport(_ hid: IOHIDDevice) {
        var packet: [UInt8] = [
            0x01, 0x00,
            0x00, 0x01, 0x40, 0x40,
            0x00, 0x01, 0x40, 0x40,
            0x03, 0x30,
        ]
        _ = packet.withUnsafeMutableBufferPointer { buf in
            IOHIDDeviceSetReport(hid, kIOHIDReportTypeOutput, CFIndex(0x01), buf.baseAddress!, buf.count)
        }
    }

    /// A Switch Pro Controller report 0x30: decode it and publish the new state when anything changed.
    private func readPro(hid: IOHIDDevice, report: UnsafePointer<UInt8>, length: Int) {
        let key = devices.first { $0.value.pro && ($0.value.hid as AnyObject) === (hid as AnyObject) }?.key ?? id(hid)
        guard var device = devices[key], device.pro,
              let state = Self.proState(fromReport: report, length: length, calibration: &device.proCalibration) else { return }
        devices[key] = device
        guard state != device.state else { return }
        device.state = state
        device.values += 1
        devices[key] = device
        NotificationCenter.default.post(name: .hidPadInput, object: self, userInfo: ["input": Input(id: key, state: state)])
    }

    /// Drop HID entries that GameController has since taken over (a merged Joy-Con pair after the halves).
    func dropCoveredDevices() {
        let listing = gameControllerListing()
        var removed: [String] = []
        for (id, device) in devices where !device.pro && Self.coveredByGameController(productName: device.name, controllers: listing) {
            close(device)
            devices.removeValue(forKey: id)
            entries = entries.filter { $0.value != id }
            status[id] = (status[id] ?? device.name) + ": released, GameController now covers it"
            removed.append(id)
        }
        guard !removed.isEmpty else { return }
        for id in removed {
            NotificationCenter.default.post(name: .hidPadsChanged, object: self, userInfo: ["removed": id])
        }
        NotificationCenter.default.post(name: .hidPadsChanged, object: self)
    }

    private func read(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let hid = IOHIDElementGetDevice(element)
        let id = id(hid)
        guard var device = devices[id] else { return }
        let changed = device.state.update(page: Int(IOHIDElementGetUsagePage(element)), usage: Int(IOHIDElementGetUsage(element)),
                                          value: IOHIDValueGetIntegerValue(value), min: IOHIDElementGetLogicalMin(element),
                                          max: IOHIDElementGetLogicalMax(element))
        guard changed else { return }
        device.values += 1
        devices[id] = device
        NotificationCenter.default.post(name: .hidPadInput, object: self, userInfo: ["input": Input(id: id, state: device.state)])
    }

    private func close(_ device: Device) {
        IOHIDDeviceUnscheduleFromRunLoop(device.hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        if let buffer = device.proBuffer {
            IOHIDDeviceRegisterInputReportCallback(device.hid, buffer, 64, nil, nil)
        }
        IOHIDDeviceRegisterInputValueCallback(device.hid, nil, nil)
        IOHIDDeviceClose(device.hid, IOOptionBits(kIOHIDOptionsTypeNone))
        device.proBuffer?.deallocate()
    }

    private func removed(_ hid: IOHIDDevice) {
        let entry = entryID(hid)
        let id = entries[entry] ?? id(hid)
        entries.removeValue(forKey: entry)
        waiting.removeValue(forKey: id)?.cancel()
        status.removeValue(forKey: id)
        guard let device = devices.removeValue(forKey: id) else { return }
        close(device)
        NotificationCenter.default.post(name: .hidPadsChanged, object: self, userInfo: ["removed": id])
    }
}
