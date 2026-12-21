import AppKit
import ApplicationServices

let commandNotification = Notification.Name("\(switcherBundleID).command")
let myBundleID = switcherBundleID

// MARK: - Command-line modes

let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--send"), i + 1 < arguments.count {
    // `HeliumProfileSwitcher --send next|previous|jump 2|switch "Profile 1"|quit|...`
    // Lets BetterTouchTool, Shortcuts or scripts drive the running switcher.
    let command = arguments[(i + 1)...].joined(separator: " ")
    DistributedNotificationCenter.default().postNotificationName(commandNotification, object: command,
                                                                 userInfo: nil, deliverImmediately: true)
    exit(0)
}

func otherInstancesRunning() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: switcherBundleID)
        .filter { $0.processIdentifier != getpid() && !$0.isTerminated }.isEmpty
}

if arguments.contains("--quit") {
    // Used by install.sh/uninstall.sh: ask a running switcher to quit (it puts every tucked-away
    // window back first) and wait until it is gone. Exit status 1 if it is still running.
    if otherInstancesRunning() {
        DistributedNotificationCenter.default().postNotificationName(commandNotification, object: "quit",
                                                                     userInfo: nil, deliverImmediately: true)
        let deadline = Date().addingTimeInterval(10)
        while otherInstancesRunning() && Date() < deadline { usleep(100_000) }
    }
    exit(otherInstancesRunning() ? 1 : 0)
}

// MARK: - Single instance + hand-off to launchd

func otherInstances() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: myBundleID)
        .filter { $0.processIdentifier != getpid() && !$0.isTerminated }
}

if !otherInstances().isEmpty {
    // An instance that is just handing off to launchd exits within moments; a real one does not.
    let deadline = Date().addingTimeInterval(3)
    while !otherInstances().isEmpty && Date() < deadline { usleep(100_000) }
    if !otherInstances().isEmpty { exit(0) }
}
try? FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
let firstRun = !FileManager.default.fileExists(atPath: Paths.config.path)
if firstRun {
    _ = Config.load() // writes the default config.json
    LoginItem.enable()
}
if LoginItem.handOffToLaunchd() { exit(0) }

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var config = Config.load()
    lazy var switcher = Switcher(config: config)
    let tap = HotkeyTap()
    var statusItem: NSStatusItem!
    var trustTimer: Timer?
    var configWatcher: DispatchSourceFileSystemObject?
    var configStamp: Date?
    var signalSources: [DispatchSourceSignal] = []
    var heliumFrontmost = false

    func applicationDidFinishLaunching(_ note: Notification) {
        Log.write("started (launchd: \(LoginItem.runningUnderLaunchd), trusted: \(AXIsProcessTrusted()))")
        CrashRestore.install()
        installTerminationSignals()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "person.2.circle", accessibilityDescription: "Helium Profiles")
        statusItem.button?.image?.isTemplate = true
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        tap.configure(config)
        tap.isHeliumFrontmost = { [weak self] in self?.heliumFrontmost ?? false }
        tap.onAction = { [weak self] action in
            guard let self else { return }
            switch action {
            case .next: self.switcher.switchRelative(1)
            case .previous: self.switcher.switchRelative(-1)
            case .jump(let n): self.switcher.jump(n)
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.heliumFrontmost = app?.bundleIdentifier == Helium.bundleID
        }
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Helium.bundleID, AXIsProcessTrusted() else { return }
            // `open -n` spawns short-lived Helium instances that only forward their command line
            // to the running browser; ignore those.
            if let current = self?.switcher.heliumPID, current != app.processIdentifier,
               NSRunningApplication(processIdentifier: current)?.isTerminated == false { return }
            self?.switcher.heliumLaunched(app)
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Helium.bundleID, app.processIdentifier == self?.switcher.heliumPID else { return }
            self?.switcher.heliumTerminated()
        }
        heliumFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Helium.bundleID
        ws.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.switcher.spaceChanged()
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.switcher.screensChanged() }
        }

        DistributedNotificationCenter.default().addObserver(forName: commandNotification, object: nil, queue: .main) { [weak self] n in
            self?.handleCommand(n.object as? String ?? "")
        }

        watchConfig()
        startWhenTrusted()
    }

    func startWhenTrusted() {
        if AXIsProcessTrusted() {
            trustTimer?.invalidate()
            trustTimer = nil
            if !tap.start() { Log.write("event tap could not be created") }
            switcher.attachIfRunning()
            return
        }
        // Adds the app to System Settings > Privacy & Security > Accessibility and shows the prompt.
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        Log.write("waiting for Accessibility permission")
        trustTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            if AXIsProcessTrusted() { self?.startWhenTrusted() }
        }
    }

    // MARK: Termination: always give parked windows back.

    func installTerminationSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                Log.write("signal \(sig): restoring windows and exiting")
                self?.switcher.restoreAll()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        switcher.restoreAll()
        Log.write("quit")
    }

    // MARK: Config

    func watchConfig() {
        let fd = open(Paths.support.path, O_EVTONLY)
        guard fd >= 0 else { return }
        configStamp = modificationDate(Paths.config)
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let stamp = self.modificationDate(Paths.config)
            guard stamp != self.configStamp else { return }
            self.configStamp = stamp
            self.config = Config.load()
            self.switcher.config = self.config
            self.tap.configure(self.config)
            Log.write("config reloaded")
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        configWatcher = src
    }

    func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        switcher.reloadProfiles()
        let header = NSMenuItem(title: "Helium Profiles", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        for (i, p) in switcher.profiles.enumerated() {
            let item = NSMenuItem(title: p.name, action: #selector(pickProfile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.dir
            item.state = p.dir == switcher.activeProfile ? .on : .off
            if i < 9, let combo = tap.combo(for: .jump(i + 1)) {
                item.keyEquivalent = "\(i + 1)"
                item.keyEquivalentModifierMask = combo.modifierMask
            }
            menu.addItem(item)
        }
        if switcher.profiles.isEmpty {
            let none = NSMenuItem(title: "No profiles found", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        menu.addItem(.separator())
        if !AXIsProcessTrusted() {
            let grant = NSMenuItem(title: "Grant Accessibility Access…", action: #selector(openAccessibility), keyEquivalent: "")
            grant.target = self
            menu.addItem(grant)
        }
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(login)
        let edit = NSMenuItem(title: "Edit Config…", action: #selector(editConfig), keyEquivalent: ",")
        edit.target = self
        menu.addItem(edit)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Helium Profile Switcher", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc func pickProfile(_ sender: NSMenuItem) {
        guard let dir = sender.representedObject as? String else { return }
        switcher.switchTo(dir, reason: "menu")
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc func toggleLogin() {
        if LoginItem.isEnabled { LoginItem.disable() } else { LoginItem.enable() }
    }

    @objc func editConfig() {
        _ = Config.load() // writes the template if missing
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open([Paths.config], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func quit() { NSApp.terminate(nil) }

    // MARK: Commands (--send)

    func handleCommand(_ command: String) {
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        guard let verb = parts.first else { return }
        let arg = parts.count > 1 ? parts[1] : ""
        switch verb {
        case "next": switcher.switchRelative(1)
        case "previous", "prev": switcher.switchRelative(-1)
        case "jump": if let n = Int(arg) { switcher.jump(n) }
        case "switch": switcher.switchTo(arg, reason: "command")
        case "quit": NSApp.terminate(nil)
        default:
            guard config.debugCommands else { Log.write("ignored command \"\(command)\" (debugCommands is off)"); return }
            debugCommand(verb, arg)
        }
    }

    func debugCommand(_ verb: String, _ arg: String) {
        let nums = arg.split(separator: " ").compactMap { Double($0) }
        let id = nums.first.map { CGWindowID($0) }
        switch verb {
        case "dump", "dumpdeep":
            try? Debug.dump(deep: verb == "dumpdeep").write(to: Paths.debugDump, atomically: true, encoding: .utf8)
        case "status":
            var s = switcher.statusJSON()
            s["tapActive"] = tap.isActive
            s["trusted"] = AXIsProcessTrusted()
            s["launchd"] = LoginItem.runningUnderLaunchd
            s["pid"] = getpid()
            let menu = NSMenu()
            menuNeedsUpdate(menu)
            s["menu"] = menu.items.map { $0.isSeparatorItem ? "---" : "\($0.state == .on ? "✓ " : "")\($0.title)" }
            let own = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
                .filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() && ($0[kCGWindowLayer as String] as? Int ?? 0) > 0 }
            s["ownWindows"] = own.map { ["layer": $0[kCGWindowLayer as String] ?? 0, "alpha": $0[kCGWindowAlpha as String] ?? 0,
                                        "bounds": $0[kCGWindowBounds as String] ?? [:]] }
            if let data = try? JSONSerialization.data(withJSONObject: s, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: Paths.status, options: .atomic)
            }
        case "postkey":
            if let combo = KeyCombo.parse(arg) { HotkeyTap.post(combo) }
        case "activate-helium":
            if let pid = Helium.running?.processIdentifier {
                AX.setBool(AXUIElementCreateApplication(pid), kAXFrontmostAttribute, true)
            }
        case "focus":
            if let id, let w = switcher.window(id), let pid = Helium.running?.processIdentifier {
                let app = AXUIElementCreateApplication(pid)
                AX.setBool(w, kAXMainAttribute, true)
                AX.perform(w, kAXRaiseAction)
                AX.setBool(app, kAXFrontmostAttribute, true)
            }
        case "close":
            if let id, let w = switcher.window(id), let b = AX.element(w, kAXCloseButtonAttribute) { AX.perform(b, kAXPressAction) }
        case "zoom":
            // The green button's press is full screen; its secondary action is the classic zoom.
            if let id, let w = switcher.window(id), let b = AX.element(w, kAXFullScreenButtonAttribute) ?? AX.element(w, kAXZoomButtonAttribute) {
                var names: CFArray?
                AXUIElementCopyActionNames(b, &names)
                let actions = (names as? [String]) ?? []
                Log.write("zoom button actions: \(actions)")
                if let zoom = actions.first(where: { $0.lowercased().contains("zoom") }) { AX.perform(b, zoom) }
            }
        case "fullscreen":
            if let id, let w = switcher.window(id) { AX.setBool(w, "AXFullScreen", nums.count > 1 && nums[1] != 0) }
        case "setframe":
            if let id, nums.count == 5, let w = switcher.window(id) {
                AX.setFrame(w, CGRect(x: nums[1], y: nums[2], width: nums[3], height: nums[4]))
            }
        case "crash":
            fatalError("test crash requested")
        default:
            Log.write("unknown command \(verb)")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
