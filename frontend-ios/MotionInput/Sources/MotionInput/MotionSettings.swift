/// Fallback rows for nxnative builds without motion in launcher.json. A supplied row always wins.
public struct MotionSetting: Sendable {
    public let env: String
    public let kind: String
    public let value: String
    public let options: [[String]]?
    public let off: String?
    public let note: String
    public let label: String

    private init(_ env: String, _ kind: String, _ value: String, _ label: String,
                 note: String = "", options: [[String]]? = nil, off: String? = nil) {
        self.env = env
        self.kind = kind
        self.value = value
        self.label = label
        self.note = note
        self.options = options
        self.off = off
    }

    public static func missing(from keys: Set<String>, mac: Bool) -> [Self] {
        var rows: [Self] = [
            .init("DM_MOTION", "toggle", "1", "Live motion"),
            .init("DM_MOTION_AXES", "choice", "x,y,z", "Axes",
                  note: "Axes and acceleration inversion affect GameController only.",
                  options: [["x,y,z", "Standard (X, Y, Z)"], ["x,-z,y", "X, −Z, Y"], ["x,z,-y", "X, Z, −Y"]]),
            .init("DM_MOTION_ACC_SIGN", "toggle", "1", "Invert acceleration", off: "1"),
            .init("DM_MOTION_GAIN", "range", "0.5", "Tilt correction")
        ]
        if mac { rows.append(.init("DM_MOTION_HID", "toggle", "1", "HID fallback")) }
        return rows.filter { !keys.contains($0.env) }
    }

    public var on: String? { env == "DM_MOTION_ACC_SIGN" ? "-1" : nil }
    public var minimum: Double? { kind == "range" ? 0 : nil }
    public var maximum: Double? { kind == "range" ? 1 : nil }
    public var step: Double? { kind == "range" ? 0.05 : nil }
    public var needs: String? { env == "DM_MOTION" ? nil : "DM_MOTION=1" }
}
