import AppKit
import NXCore

/// Installed only while preparing or waiting for confirmation. Do not use a default Return
/// shortcut here: a key repeat would cross the loading boundary and launch on key down.
final class LaunchReadyInput {
    private let active: () -> Bool
    init(active: @escaping () -> Bool = { NSApp.isActive }) { self.active = active }

    private weak var pad: LauncherGamepad?
    private var monitor: Any?
    private var gate = LaunchConfirmation()
    private var readyTime = TimeInterval.infinity
    private var confirmed: (() -> Void)?

    func start(pad: LauncherGamepad?, primaryFocused: @escaping () -> Bool, confirmed: @escaping () -> Void) {
        stop()
        self.pad = pad
        self.confirmed = confirmed
        let window = NSApp?.keyWindow
        if pad?.confirmHeld == true { _ = gate.change(.pad, down: true) }
        pad?.confirmReset = { [weak self] in
            guard let self else { return }
            // A disconnect or focus loss is never a confirming release.
            self.gate = LaunchConfirmation()
            if self.readyTime.isFinite { self.gate.ready() }
        }
        pad?.confirmEdge = { [weak self] down, time in
            guard let self else { return false }
            if down && time >= self.readyTime && !primaryFocused() { return false }
            self.edge(.pad, down: down, time: time)
            return true
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self, weak window] event in
            guard let self, [36, 76].contains(event.keyCode), event.window === window, NSApp.modalWindow == nil else { return event }
            if !event.isARepeat { self.edge(.keyboard, down: event.type == .keyDown, time: event.timestamp) }
            return nil
        }
    }

    func ready() {
        readyTime = ProcessInfo.processInfo.systemUptime
        gate.ready()
    }

    private func edge(_ button: LaunchConfirmation.Button, down: Bool, time: TimeInterval) {
        if down && time < readyTime {
            gate.cancel()
            _ = gate.change(button, down: true)
            if readyTime.isFinite { gate.ready() }
        } else if gate.change(button, down: down) {
            finish()
        }
    }

    func click() { if gate.click() { finish() } }

    private func finish() {
        guard pad?.confirmHeld != true, active() else { gate.ready(); return }
        let action = confirmed
        stop()
        action?()
    }

    func stop() {
        pad?.confirmEdge = nil
        pad?.confirmReset = nil
        pad = nil
        gate = LaunchConfirmation()
        readyTime = .infinity
        confirmed = nil
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }
}
