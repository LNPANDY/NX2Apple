import Foundation
import GameController
#if os(iOS)
import CoreMotion
#endif

public enum MotionSource: String, Sendable {
    case none, gameController, hid, device, off
}

/// A live settings preview. The game owns its own slots and may choose a different stream after launch.
public struct MotionPreview: Equatable, Sendable {
    public let enabled, hid, merge, padEligible: Bool
    public let phone: String

    public init(_ values: [String: String]) {
        enabled = values["DM_MOTION"] != "0"
        hid = values["DM_MOTION_HID"] != "0"
        merge = values["DM_PAD_MERGE"] == "1"
        padEligible = merge || (values["DM_PAD_PRESS_TO_JOIN"] != "1" && values["DM_KBD_PLAYER"] != "own")
        phone = values["DM_PHONE_MOTION"] ?? "auto"
    }

    public func source(controllerLive: Bool, hidLive: Bool, deviceLive: Bool) -> MotionSource {
        guard enabled else { return .off }
        if phone == "1" { return deviceLive ? .device : .none }
        if padEligible && controllerLive { return .gameController }
        if padEligible && hid && hidLive { return .hid }
        return phone == "auto" && deviceLive ? .device : .none
    }

    /// Poll while visible. Never replace another consumer's GCMotion handler or touch the button profile.
    @MainActor public func observe(_ update: (MotionSource) -> Void) async {
        guard enabled else { update(.off); return }
        var pads: [ObjectIdentifier: Gyro] = [:]
        defer { for pad in pads.values { pad.stop() } }
        #if os(iOS)
        let device = CMMotionManager()
        if phone != "0" && device.isDeviceMotionAvailable {
            device.deviceMotionUpdateInterval = 0.1
            device.startDeviceMotionUpdates()
        }
        defer { device.stopDeviceMotionUpdates() }
        #elseif os(macOS)
        let reports = hid && padEligible ? HIDMotionReports() : nil
        defer { reports?.stop() }
        #endif
        var previous: MotionSource?
        while !Task.isCancelled {
            let all = GCController.controllers().filter { pad in
                if pad.extendedGamepad != nil { return true }
                #if os(iOS)
                // DmGamepad.m also accepts individual Joy-Cons through their live profile.
                if ["Nintendo Switch Joy-Con (L)", "Nintendo Switch Joy-Con (R)"].contains(pad.productCategory) {
                    let input = pad.physicalInputProfile
                    return input.buttons[GCInputButtonA] != nil || input.buttons[GCInputButtonX] != nil ||
                        input.dpads[GCInputLeftThumbstick] != nil || input.dpads[GCInputDirectionPad] != nil
                }
                #endif
                return false
            }
            let selected = !padEligible || phone == "1" ? [] : Array(all.prefix(merge ? all.count : 1))
            let sensors = selected.compactMap(\.motion).filter(\.hasRotationRate)
            for (id, pad) in pads where !sensors.contains(where: { $0 === pad.sensor }) {
                pad.stop()
                pads[id] = nil
            }
            let now = ProcessInfo.processInfo.systemUptime
            var controllerLive = false, deviceLive = false, hidLive = false
            for sensor in sensors {
                let id = ObjectIdentifier(sensor)
                if pads[id] == nil { pads[id] = Gyro(sensor) }
                if pads[id]?.sample(now) == true { controllerLive = true }
            }
            #if os(iOS)
            if let sample = device.deviceMotion { deviceLive = now - sample.timestamp <= 0.3 }
            #elseif os(macOS)
            hidLive = reports?.live(selected: selected, all: all, now: now) == true
            #endif
            let current = source(controllerLive: controllerLive, hidLive: hidLive, deviceLive: deviceLive)
            if current != previous { update(current); previous = current }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// A capability flag or a constant reading alone is insufficient (motion_apple.h, #971).
public struct RotationActivity {
    private var previous: SIMD3<Double>?
    private var acceleration: SIMD3<Double>?
    private var changed: TimeInterval?
    public init() {}
    public mutating func sample(_ rate: SIMD3<Double>, acceleration: SIMD3<Double> = .zero, at time: TimeInterval) -> Bool {
        // motion_apple.h checks the converted rates. A NaN compares unequal even to itself.
        if Float(rate.x).isFinite && Float(rate.y).isFinite && Float(rate.z).isFinite {
            // After the gyro qualifies, fresh acceleration also proves the stream is still updating at zero rotation.
            if let previous, previous != rate || (changed != nil && self.acceleration != acceleration) { changed = time }
            previous = rate
            self.acceleration = acceleration
        }
        return changed.map { time - $0 <= 0.3 } ?? false
    }
}

@MainActor private final class Gyro {
    let sensor: GCMotion
    private let activated: Bool
    private var activity = RotationActivity()

    init(_ sensor: GCMotion) {
        self.sensor = sensor
        activated = sensor.sensorsRequireManualActivation && !sensor.sensorsActive && sensor.valueChangedHandler == nil
        if activated { sensor.sensorsActive = true }
    }

    func sample(_ time: TimeInterval) -> Bool {
        let rate = sensor.rotationRate
        let acc = sensor.hasGravityAndUserAcceleration ? sensor.userAcceleration : sensor.acceleration
        return activity.sample(.init(rate.x, rate.y, rate.z), acceleration: .init(acc.x, acc.y, acc.z), at: time)
    }

    func stop() {
        if activated && sensor.valueChangedHandler == nil { sensor.sensorsActive = false }
    }
}
