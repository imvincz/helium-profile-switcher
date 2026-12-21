import Foundation
import CoreGraphics

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let support = home.appendingPathComponent("Library/Application Support/HeliumProfileSwitcher")
    static let config = support.appendingPathComponent("config.json")
    static let state = support.appendingPathComponent("state.json")
    static let debugDump = support.appendingPathComponent("debug-dump.txt")
    static let status = support.appendingPathComponent("status.json")
    static let log = home.appendingPathComponent("Library/Logs/HeliumProfileSwitcher.log")
    static let heliumUserData = home.appendingPathComponent("Library/Application Support/net.imput.helium")
    static let launchAgent = home.appendingPathComponent("Library/LaunchAgents/\(LoginItem.label).plist")
}

struct Config {
    var nextProfile = "ctrl+option+right"
    var previousProfile = "ctrl+option+left"
    /// Modifiers for "jump to profile N" (N = 1...9, in Helium's profile order). "" disables.
    var jumpToProfileModifiers = "ctrl+option"
    /// When the last visible Helium window is closed: false brings back the most recently used
    /// tucked-away profile in the same spot; true closes the tucked-away windows too (Helium then
    /// quits, and their tabs are only kept if the profile restores its last session).
    var closeHiddenWithLast = false
    var foldNewWindows = true
    var showName = true
    var pillSeconds = 0.9
    /// Enables test-only commands (dump/status/postkey/close/zoom...) over distributed notifications.
    var debugCommands = false

    static let template = """
    {
      "_help": "Hotkeys act only while Helium is the frontmost app. Modifiers: ctrl, option (alt), cmd, shift. Keys: left, right, up, down, a-z, 0-9, f1-f12, space, tab, [ ] , . / ; ' - = `. Set a hotkey to \\"\\" to disable it. Changes apply as soon as the file is saved.",
      "nextProfile": "ctrl+option+right",
      "previousProfile": "ctrl+option+left",
      "jumpToProfileModifiers": "ctrl+option",
      "closeHiddenWithLast": false,
      "foldNewWindows": true,
      "showName": true,
      "pillSeconds": 0.9,
      "debugCommands": false
    }

    """

    static func load() -> Config {
        var c = Config()
        if !FileManager.default.fileExists(atPath: Paths.config.path) {
            try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
            try? template.write(to: Paths.config, atomically: true, encoding: .utf8)
        }
        guard let data = try? Data(contentsOf: Paths.config),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            Log.write("config.json is missing or not valid JSON; using defaults")
            return c
        }
        if let v = obj["nextProfile"] as? String { c.nextProfile = v }
        if let v = obj["previousProfile"] as? String { c.previousProfile = v }
        if let v = obj["jumpToProfileModifiers"] as? String { c.jumpToProfileModifiers = v }
        if let v = obj["closeHiddenWithLast"] as? Bool { c.closeHiddenWithLast = v }
        if let v = obj["foldNewWindows"] as? Bool { c.foldNewWindows = v }
        if let v = obj["showName"] as? Bool { c.showName = v }
        if let v = obj["pillSeconds"] as? Double { c.pillSeconds = max(0.2, min(v, 5)) }
        if let v = obj["debugCommands"] as? Bool { c.debugCommands = v }
        return c
    }
}

enum Log {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) [\(getpid())] \(message)\n"
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: Paths.log.path),
           let size = attrs[.size] as? Int, size > 2_000_000 {
            try? fm.removeItem(at: Paths.log.appendingPathExtension("1"))
            try? fm.moveItem(at: Paths.log, to: Paths.log.appendingPathExtension("1"))
        }
        if let h = try? FileHandle(forWritingTo: Paths.log) {
            h.seekToEndOfFile()
            h.write(line.data(using: .utf8)!)
            try? h.close()
        } else {
            try? line.write(to: Paths.log, atomically: false, encoding: .utf8)
        }
    }
}

struct Profile: Equatable {
    let dir: String   // "Default", "Profile 1", ...
    let name: String  // as shown in Helium's profile menu
}

/// Reads Helium's profile list from `Local State` (the same source the Windows version uses).
enum Profiles {
    static func load() -> [Profile] {
        let url = Paths.heliumUserData.appendingPathComponent("Local State")
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let profile = root["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any] else { return [] }
        var order = (profile["profiles_order"] as? [String]) ?? []
        for dir in cache.keys.sorted() where !order.contains(dir) { order.append(dir) }
        return order.compactMap { dir in
            guard let info = cache[dir] as? [String: Any] else { return nil }
            return Profile(dir: dir, name: (info["name"] as? String) ?? dir)
        }
    }
}

/// What survives a restart of the switcher (including a crash or SIGKILL).
struct PersistedState: Codable {
    struct Parked: Codable {
        var windowID: UInt32
        var profile: String
        var realFrame: CGRect
    }
    var heliumPID: Int32?
    var activeProfile: String?
    var windowProfiles: [String: String] = [:]   // CGWindowID -> profile dir
    var parked: [Parked] = []
    var lastVisibleFrame: CGRect?

    static func load() -> PersistedState {
        guard let data = try? Data(contentsOf: Paths.state),
              let s = try? JSONDecoder().decode(PersistedState.self, from: data) else { return PersistedState() }
        return s
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: Paths.state, options: .atomic) }
    }
}
