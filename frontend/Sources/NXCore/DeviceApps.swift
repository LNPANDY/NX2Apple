import Foundation

/// An app installed on a device, as `devicectl device info apps` lists it.
package struct InstalledApp: Equatable {
    package let bundle: String
    package let name: String

    package init(bundle: String, name: String) { self.bundle = bundle; self.name = name }
}

/// The apps of a device (the Saves sheet's discovery and the shared app's data send both read them).
package enum InstalledApps {
    /// The arguments after `devicectl` (the Saves sheet's `DeviceControl` adds the tool).
    package static func listArguments(device: String, json: String) -> [String] {
        ["device", "info", "apps", "--device", device, "--include-default-apps", "--include-removable-apps", "--json-output", json]
    }

    /// `result.apps` of the listing. nil for JSON that cannot be read.
    package static func parse(_ data: Data) -> [InstalledApp]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any], let list = result["apps"] as? [[String: Any]] else { return nil }
        return list.compactMap { app in
            guard let bundle = app["bundleIdentifier"] as? String, !bundle.isEmpty else { return nil }
            return InstalledApp(bundle: bundle, name: app["name"] as? String ?? "")
        }
    }
}

extension ShellInstall {
    /// The shared app's bundle ID. A sideloading tool may append a team ID or put a prefix before it.
    package static let shellBundlePrefix = ShellLibrary.defaultBundleID

    /// Trims surrounding whitespace from a user-supplied custom export bundle ID.
    package static func normalizeCustomBundleID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates a reverse-domain iOS bundle identifier (at least two dot-separated alphanumeric/hyphen labels, <= 255 chars).
    package static func isValidBundleID(_ raw: String) -> Bool {
        let trimmed = normalizeCustomBundleID(raw)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 255 else { return false }
        let labels = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty,
                  let first = label.unicodeScalars.first,
                  let last = label.unicodeScalars.last,
                  isASCIIAlnum(first),
                  isASCIIAlnum(last) else {
                return false
            }
            for scalar in label.unicodeScalars {
                if !isASCIIAlnum(scalar) && scalar != "-" {
                    return false
                }
            }
        }
        return true
    }

    private static func isASCIIAlnum(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
    }

    /// True when `bundle` matches `candidate` either exactly or as a team-suffixed prefix (`<candidate>.<suffix>`).
    package static func bundleMatchesPrefix(_ bundle: String, prefix: String) -> Bool {
        let b = bundle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let p = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !b.isEmpty, !p.isEmpty else { return false }
        return b == p || b.hasPrefix(p + ".")
    }

    /// The copies of the shared app among a device's apps, by bundle ID so the order does not change between looks.
    /// Matches both the default `org.nxnative.shell` prefix and any valid custom bundle IDs in `extraBundleIDs`.
    package static func shellApps(in apps: [InstalledApp], extraBundleIDs: [String] = []) -> [InstalledApp] {
        let extras = extraBundleIDs.map(normalizeCustomBundleID).filter(isValidBundleID)
        var seen = Set<String>()
        var matched: [InstalledApp] = []
        for app in apps {
            let isDefault = app.bundle.hasPrefix(shellBundlePrefix)
            let isExtra = !isDefault && extras.contains { bundleMatchesPrefix(app.bundle, prefix: $0) }
            if (isDefault || isExtra), seen.insert(app.bundle).inserted {
                matched.append(app)
            }
        }
        return matched.sorted { $0.bundle < $1.bundle }
    }

    /// Why the game data could not be put into the app.
    package enum DataFailure: Equatable {
        /// The device lists no app with the shared app's bundle ID.
        case appNotFound
        /// The device's list of apps could not be read (locked, not connected). Nothing was tried on the app yet.
        case noAppList
        /// The device listed the app, but the copy into it failed. devicectl's words are in the outcome's `detail`. What we believe,
        /// not verified on a device: an app that another tool signed does not allow it (no `get-task-allow`) (#491).
        case refused
    }
}
