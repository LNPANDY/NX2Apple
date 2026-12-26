#if os(macOS)
import Foundation
import GameController
import IOKit.hid

/// Passive reports only. Match motion_pro_mac.h by model and require one reporting device and one GC pad.
enum PassivePad: CaseIterable {
    case pro, dualShock, ultimate

    var ids: [(Int, Int)] {
        switch self {
        case .pro: [(0x057e, 0x2009)]
        case .dualShock: [(0x054c, 0x05c4), (0x054c, 0x09cc)]
        case .ultimate: [(0x2dc8, 0x6012)]
        }
    }

    init?(_ pad: GCController) {
        switch pad.productCategory {
        case "Switch Pro Controller": self = .pro
        case "DualShock 4": self = .dualShock
        default:
            guard pad.vendorName == "8BitDo Ultimate 2 Wireless" else { return nil }
            self = .ultimate
        }
    }

    func complete(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        switch self {
        case .pro: bytes.count >= 49 && bytes[0] == 0x30
        case .dualShock: bytes.count >= 78 && bytes[0] == 0x11
        case .ultimate: bytes.count >= 34 && bytes[0] == 1
        }
    }
}

/// A full report counts for pairing even if its IMU is empty. Only a new sample counts for motion.
struct HIDStream {
    let model: PassivePad
    private var counter: UInt8?
    private var heard = -Double.infinity
    private var lastSample = -Double.infinity

    init(model: PassivePad) { self.model = model }

    @discardableResult mutating func receive(_ bytes: UnsafeBufferPointer<UInt8>, at now: TimeInterval) -> Bool {
        guard model.complete(bytes) else { return false }
        if now - heard > 0.3 { counter = nil }
        heard = now
        if model == .pro {
            guard counter != bytes[1] else { return false }
            counter = bytes[1]
        }
        guard bytes[model == .pro ? 13..<49 : 15..<27].contains(where: { $0 != 0 }) else { return false }
        lastSample = now
        return true
    }

    static func live(_ streams: some Sequence<Self>, model: PassivePad, controllers: Int, now: TimeInterval) -> Bool {
        guard controllers == 1 else { return false }
        let active = streams.filter { $0.model == model && now - $0.heard < 1 }
        return active.count == 1 && now - active[0].lastSample <= 0.3
    }
}

@MainActor final class HIDMotionReports {
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    private var streams: [ObjectIdentifier: HIDStream] = [:]

    init() {
        let matches = PassivePad.allCases.flatMap { model in
            model.ids.flatMap { vendor, product in
                let ids = [kIOHIDVendorIDKey: vendor, kIOHIDProductIDKey: product]
                return model == .ultimate ? [4, 5].map {
                    ids.merging([kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: $0]) { $1 }
                } : [ids]
            }
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, device in
            guard let context, result == kIOReturnSuccess else { return }
            MainActor.assumeIsolated {
                Unmanaged<HIDMotionReports>.fromOpaque(context).takeUnretainedValue().add(device)
            }
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<HIDMotionReports>.fromOpaque(context).takeUnretainedValue().streams[ObjectIdentifier(device)] = nil
            }
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, type, reportID, report, count in
            guard let context, let sender, result == kIOReturnSuccess, type == kIOHIDReportTypeInput,
                  count > 0, reportID == report[0] else { return }
            MainActor.assumeIsolated {
                let observer = Unmanaged<HIDMotionReports>.fromOpaque(context).takeUnretainedValue()
                let id = ObjectIdentifier(Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue())
                observer.streams[id]?.receive(.init(start: report, count: count), at: ProcessInfo.processInfo.systemUptime)
            }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerOpen(manager, 0)
    }

    private func add(_ device: IOHIDDevice) {
        func number(_ key: String) -> Int { (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue ?? 0 }
        guard number("GCSyntheticDevice") == 0, number(kIOHIDVirtualHIDevice) == 0 else { return }
        let ids = (number(kIOHIDVendorIDKey), number(kIOHIDProductIDKey))
        if let model = PassivePad.allCases.first(where: { $0.ids.contains { $0 == ids } }) {
            if model == .ultimate {
                guard number(kIOHIDPrimaryUsagePageKey) == 1, [4, 5].contains(number(kIOHIDPrimaryUsageKey)) else { return }
            }
            streams[ObjectIdentifier(device)] = HIDStream(model: model)
        }
    }

    func live(selected: [GCController], all: [GCController], now: TimeInterval) -> Bool {
        for model in selected.compactMap(PassivePad.init) {
            let count = all.filter { PassivePad($0) == model }.count
            if HIDStream.live(streams.values, model: model, controllers: count, now: now) { return true }
        }
        return false
    }

    func stop() {
        IOHIDManagerRegisterInputReportCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
    }
}
#endif
