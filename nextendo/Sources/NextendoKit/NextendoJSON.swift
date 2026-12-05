import Foundation

/// A JSON object of Nextendo's answers, read leniently: a number may come as a string and a string as a number, and a missing or
/// mistyped field reads as nil.
struct NextendoJSON {
    let fields: [String: Any]

    init(_ fields: [String: Any]) { self.fields = fields }

    init(data: Data) { self.init((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]) }

    func string(_ key: String) -> String? {
        switch fields[key] {
        case let s as String: return s.isEmpty ? nil : s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    func int(_ key: String) -> Int? {
        switch fields[key] {
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
    }

    func bool(_ key: String) -> Bool? { (fields[key] as? NSNumber)?.boolValue }

    /// A date given as seconds or milliseconds since 1970, or in ISO 8601.
    func date(_ key: String) -> Date? {
        switch fields[key] {
        case let n as NSNumber:
            let seconds = n.doubleValue
            return Date(timeIntervalSince1970: seconds > 100_000_000_000 ? seconds / 1000 : seconds)
        case let s as String:
            if let seconds = Double(s) { return NextendoJSON(["d": seconds]).date("d") }
            let iso = ISO8601DateFormatter()
            if let date = iso.date(from: s) { return date }
            iso.formatOptions.insert(.withFractionalSeconds)
            return iso.date(from: s)
        default: return nil
        }
    }

    func object(_ key: String) -> NextendoJSON? { (fields[key] as? [String: Any]).map(NextendoJSON.init) }

    func list(_ key: String) -> [NextendoJSON] { (fields[key] as? [[String: Any]] ?? []).map(NextendoJSON.init) }
}
