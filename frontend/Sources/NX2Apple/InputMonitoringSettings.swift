import AppKit
import CoreGraphics

/// macOS Input Monitoring permission check and System Settings deep link for per-keyboard player mode (`DM_KBD_PLAYER=each`).
enum InputMonitoringSettings {
    private static let paneURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!

    static var granted: Bool {
        CGPreflightListenEventAccess()
    }

    @MainActor static func open() {
        if NSWorkspace.shared.open(paneURL) { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}
