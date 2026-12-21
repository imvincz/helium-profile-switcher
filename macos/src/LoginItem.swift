import Foundation

/// Launch at login through a per-user LaunchAgent. KeepAlive(SuccessfulExit=false) makes launchd
/// restart the switcher after a crash or SIGKILL (it then re-adopts the parked windows from
/// state.json); a normal Quit exits with status 0, so launchd leaves it alone.
enum LoginItem {
    static let label = switcherBundleID
    static var uid: uid_t { getuid() }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: Paths.launchAgent.path) }

    /// True when this process was started by launchd as our LaunchAgent job.
    static var runningUnderLaunchd: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label }

    static func plist(executable: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [executable],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "ThrottleInterval": 5,
            "StandardOutPath": Paths.log.path,
            "StandardErrorPath": Paths.log.path,
        ]
    }

    static func enable() {
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        try? FileManager.default.createDirectory(at: Paths.launchAgent.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist(executable: exe),
                                                         format: .xml, options: 0) {
            try? data.write(to: Paths.launchAgent, options: .atomic)
        }
        Log.write("launch at login enabled")
    }

    /// Removes the agent file; the currently loaded job (possibly this process) keeps running
    /// until logout, so turning the option off never kills the switcher.
    static func disable() {
        try? FileManager.default.removeItem(at: Paths.launchAgent)
        Log.write("launch at login disabled")
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// When launched by Finder/`open` while the LaunchAgent exists, hand over to launchd so the
    /// running instance always has crash-restart. Returns true if this process should exit.
    static func handOffToLaunchd() -> Bool {
        guard isEnabled, !runningUnderLaunchd else { return false }
        let domain = "gui/\(uid)"
        let loaded = launchctl(["print", "\(domain)/\(label)"]) == 0
        let rc = loaded ? launchctl(["kickstart", "\(domain)/\(label)"])
                        : launchctl(["bootstrap", domain, Paths.launchAgent.path])
        Log.write("handing off to launchd (loaded=\(loaded)) rc=\(rc)")
        return rc == 0
    }
}
