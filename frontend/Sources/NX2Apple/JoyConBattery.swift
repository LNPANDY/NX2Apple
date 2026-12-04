import Foundation
import IOKit.hid

extension Notification.Name {
    static let joyConBatteryChanged = Notification.Name("NX2Apple.joyConBatteryChanged")
}

/// Non-exclusive reader of Joy-Con (Switch 1) battery from standard input report `0x30`.
/// GameController's merged Joy-Con (L/R) leaves `batteryLevel` at its default 0 with `.discharging` and never
/// updates it. Each physical half (`0x057E:0x2006` / `0x2007`) already streams report `0x30` on macOS; byte 2's
/// high nibble is the battery step (0 / 2 / 4 / 6 / 8) and bit 0 of the low nibble is charging (dekuNukem).
/// `LiveConsoleDriver` must not import IOKit, so this type sits next to `HIDGamepads` and only publishes readings.
final class JoyConBattery {
    static let shared = JoyConBattery()

    struct Reading: Equatable {
        var level: Double
        var charging: Bool
    }

    enum Side: String { case left, right }

    private struct Device {
        var hid: IOHIDDevice
        var side: Side
        var buffer: UnsafeMutablePointer<UInt8>
    }

    private var manager: IOHIDManager?
    private var devices: [String: Device] = [:]
    private var left: Reading?
    private var right: Reading?
    private let lock = NSLock()

    init(observeSystem: Bool = true) {
        guard observeSystem else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        self.manager = manager
        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey as String: 0x057E, kIOHIDProductIDKey as String: 0x2006],
            [kIOHIDVendorIDKey as String: 0x057E, kIOHIDProductIDKey as String: 0x2007],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, hid in
            guard let context, result == kIOReturnSuccess else { return }
            Unmanaged<JoyConBattery>.fromOpaque(context).takeUnretainedValue().found(hid)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, hid in
            guard let context else { return }
            Unmanaged<JoyConBattery>.fromOpaque(context).takeUnretainedValue().removed(hid)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        for device in devices.values {
            close(device)
            device.buffer.deallocate()
        }
        if let manager {
            IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    /// The lower of the two halves when both have reported; otherwise the one that has. Nil until the first report.
    var paired: Reading? {
        lock.lock(); defer { lock.unlock() }
        switch (left, right) {
        case let (l?, r?):
            return Reading(level: min(l.level, r.level), charging: l.charging || r.charging)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    func reading(side: Side) -> Reading? {
        lock.lock(); defer { lock.unlock() }
        return side == .left ? left : right
    }

    /// Product names macOS uses for the halves and the merge.
    func reading(forProductName name: String) -> Reading? {
        let n = name.lowercased().replacingOccurrences(of: "-", with: "")
        if n.contains("joycon") && n.contains("l/r") { return paired }
        if n.contains("joycon") && n.contains("(l)") { return reading(side: .left) }
        if n.contains("joycon") && n.contains("(r)") { return reading(side: .right) }
        return nil
    }

    /// Byte 2 of report `0x30` → a level in 0...1 and whether the half is charging.
    static func reading(fromBatteryByte byte: UInt8) -> Reading {
        let step = (byte >> 4) & 0x0F
        let level: Double
        switch step {
        case 8: level = 1
        case 6: level = 0.75
        case 4: level = 0.5
        case 2: level = 0.25
        case 0: level = 0
        default: level = min(1, Double(step) / 8)
        }
        return Reading(level: level, charging: (byte & 0x01) != 0)
    }

    static func side(productID: Int) -> Side? {
        switch productID {
        case 0x2006: return .left
        case 0x2007: return .right
        default: return nil
        }
    }

    private func id(_ hid: IOHIDDevice) -> String {
        "jc-batt-" + String(UInt(bitPattern: Unmanaged.passUnretained(hid).toOpaque()), radix: 16)
    }

    private func found(_ hid: IOHIDDevice) {
        let id = id(hid)
        guard devices[id] == nil else { return }
        let pid = (IOHIDDeviceGetProperty(hid, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
        guard let side = Self.side(productID: pid) else { return }
        guard IOHIDDeviceOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        buffer.initialize(repeating: 0, count: 64)
        devices[id] = Device(hid: hid, side: side, buffer: buffer)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(hid, buffer, 64, { context, result, _, _, _, report, length in
            guard result == kIOReturnSuccess, let context, length >= 3 else { return }
            let bytes = UnsafeBufferPointer(start: report, count: length)
            guard bytes[0] == 0x30 else { return }
            Unmanaged<JoyConBattery>.fromOpaque(context).takeUnretainedValue()
                .handleReport(buffer: report, batteryByte: bytes[2])
        }, context)
        IOHIDDeviceScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    }

    /// Match the callback's report pointer to the device that owns that buffer, then store the reading.
    private func handleReport(buffer: UnsafePointer<UInt8>, batteryByte: UInt8) {
        let reading = Self.reading(fromBatteryByte: batteryByte)
        lock.lock()
        var side: Side?
        for device in devices.values where device.buffer == UnsafeMutablePointer(mutating: buffer) {
            side = device.side
            break
        }
        guard let side else { lock.unlock(); return }
        let previous = side == .left ? left : right
        if side == .left { left = reading } else { right = reading }
        let changed = previous != reading
        lock.unlock()
        guard changed else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .joyConBatteryChanged, object: self)
        }
    }

    private func close(_ device: Device) {
        IOHIDDeviceRegisterInputReportCallback(device.hid, device.buffer, 64, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device.hid, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDDeviceClose(device.hid, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    private func removed(_ hid: IOHIDDevice) {
        let id = id(hid)
        guard let device = devices.removeValue(forKey: id) else { return }
        close(device)
        device.buffer.deallocate()
        lock.lock()
        if device.side == .left { left = nil } else { right = nil }
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .joyConBatteryChanged, object: self)
        }
    }
}
