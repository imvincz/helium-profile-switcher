import AppKit
import ApplicationServices

enum Helium {
    static let bundleID = "net.imput.helium"
    /// Helium titles browser windows "<page title> - Helium - <profile name>" whenever more than
    /// one profile exists. The profile name is always the last component, so a page cannot spoof
    /// it by putting the marker in its own title.
    static let titleMarker = " - Helium - "
    static var appURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }
    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }
}

final class Window {
    let id: CGWindowID
    let element: AXUIElement
    var profile: String?
    var lastFocus = 0
    let firstSeen = Date()
    init(id: CGWindowID, element: AXUIElement) { self.id = id; self.element = element }
}

/// Keeps exactly one profile's windows on screen. Windows of other profiles are "parked": moved
/// so that only one point of them stays inside a screen corner (AeroSpace's approach; macOS has
/// no per-window hide, and minimizing animates into the Dock). Their real frame is remembered
/// and persisted so a restarted switcher can restore or re-adopt them.
final class Switcher {
    var config: Config
    var onChange: () -> Void = {}
    private let pill = NamePill()

    private(set) var profiles: [Profile] = []
    private(set) var activeProfile: String?
    private var windows: [CGWindowID: Window] = [:]
    private var parked: [CGWindowID: CGRect] = [:]          // window -> real (unparked) frame
    private var persistedProfiles: [CGWindowID: String] = [:]
    private var lastVisibleFrame: CGRect?

    private var pid: pid_t?
    private var axApp: AXUIElement?
    private var observer: AXObserver?
    private var heliumLaunchedAt: Date?
    private var pendingLaunch: (profile: String, deadline: Date)?
    private var lastDestroyAt = Date.distantPast
    private var quietUntil = Date.distantPast
    private var driftChecks = Set<CGWindowID>()
    private var knownFrames: [CGWindowID: CGRect] = [:]     // last on-screen frame of each window
    private var profileUsedAt: [String: Date] = [:]         // when each profile was last switched to
    private var focusCounter = 0
    private var busy = false
    private var queued: (() -> Void)?
    private var attachGeneration = 0

    init(config: Config) {
        self.config = config
        let s = PersistedState.load()
        activeProfile = s.activeProfile
        lastVisibleFrame = s.lastVisibleFrame
        profiles = Profiles.load()
    }

    var isAttached: Bool { axApp != nil }
    var heliumPID: pid_t? { pid }

    func profileName(_ dir: String?) -> String? {
        guard let dir else { return nil }
        return profiles.first { $0.dir == dir }?.name
    }

    func reloadProfiles() { profiles = Profiles.load() }

    // MARK: - Helium lifecycle

    func attachIfRunning() {
        if let app = Helium.running { attach(app, freshLaunch: false) }
    }

    func heliumLaunched(_ app: NSRunningApplication) {
        heliumLaunchedAt = Date()
        attach(app, freshLaunch: true)
    }

    func heliumTerminated() {
        Log.write("Helium terminated; forgetting its windows")
        detach()
        parked.removeAll()
        windows.removeAll()
        persistedProfiles.removeAll()
        save()
    }

    private func attach(_ app: NSRunningApplication, freshLaunch: Bool, attempt: Int = 0) {
        guard AXIsProcessTrusted() else { return }
        detach()
        attachGeneration += 1
        let generation = attachGeneration
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        var obs: AXObserver?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var ok = AXObserverCreate(pid, axObserverCallback, &obs) == .success && obs != nil
        if ok, let obs {
            ok = AXObserverAddNotification(obs, axApp, kAXWindowCreatedNotification as CFString, refcon) == .success
            ok = ok && AXObserverAddNotification(obs, axApp, kAXFocusedWindowChangedNotification as CFString, refcon) == .success
        }
        guard ok, let obs else {
            // Right after launch Helium may not answer AX yet.
            if attempt < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, generation == self.attachGeneration, !app.isTerminated else { return }
                    self.attach(app, freshLaunch: freshLaunch, attempt: attempt + 1)
                }
            } else {
                Log.write("could not attach an AX observer to Helium pid \(pid)")
            }
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        self.pid = pid
        self.axApp = axApp
        self.observer = obs
        Log.write("attached to Helium pid \(pid) (fresh launch: \(freshLaunch))")
        adopt()
    }

    private func detach() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        axApp = nil
        pid = nil
    }

    // MARK: - Window registry

    @discardableResult
    private func register(_ el: AXUIElement) -> Window? {
        guard let id = AX.windowID(el) else { return nil }
        if let w = windows[id] { return w }
        guard AX.string(el, kAXRoleAttribute) == kAXWindowRole as String else { return nil }
        let w = Window(id: id, element: el)
        windows[id] = w
        if let observer {
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            AXObserverAddNotification(observer, el, kAXUIElementDestroyedNotification as CFString, refcon)
            AXObserverAddNotification(observer, el, kAXMovedNotification as CFString, refcon)
            AXObserverAddNotification(observer, el, kAXResizedNotification as CFString, refcon)
        }
        w.profile = identify(w)
        if let f = AX.frame(el), !isOffscreen(f) { knownFrames[id] = f }
        return w
    }

    /// Which profile owns a window. Helium exposes no profile attribute in AX, AppleScript or
    /// CGWindowList, but the AX title ends in " - Helium - <profile name>". The answer is cached
    /// per CGWindowID (a window never changes profile) and persisted in state.json.
    private func identify(_ w: Window) -> String? {
        if let p = w.profile ?? persistedProfiles[w.id] { return p }
        guard AX.string(w.element, kAXSubroleAttribute) == kAXStandardWindowSubrole as String,
              let title = AX.string(w.element, kAXTitleAttribute),
              let r = title.range(of: Helium.titleMarker, options: .backwards) else { return nil }
        let name = String(title[r.upperBound...])
        var matches = profiles.filter { $0.name == name }
        if matches.isEmpty { reloadProfiles(); matches = profiles.filter { $0.name == name } }
        if matches.count == 1 { return matches[0].dir }
        // Two profiles with the same name: fall back to the window we just launched ourselves.
        if matches.count > 1, let pl = pendingLaunch, pl.deadline > Date(),
           matches.contains(where: { $0.dir == pl.profile }) { return pl.profile }
        return nil
    }

    private func isAlive(_ w: Window) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(w.element, kAXRoleAttribute as CFString, &v) != .invalidUIElement
    }

    private func refreshWindows() {
        guard let axApp else { return }
        for el in AX.elements(axApp, kAXWindowsAttribute) { register(el) }
        for (id, w) in windows where !isAlive(w) {
            windows[id] = nil
            parked[id] = nil
        }
    }

    private func isMinimized(_ w: Window) -> Bool { AX.bool(w.element, kAXMinimizedAttribute) ?? false }
    private func isFullScreen(_ w: Window) -> Bool { AX.bool(w.element, "AXFullScreen") ?? false }

    /// A window is "off-screen" when (almost) none of it is inside any display: that is either
    /// one we parked, or one Helium restored at a parked position after a restart.
    private func isOffscreen(_ frame: CGRect) -> Bool { Geo.visibleArea(frame) < max(400, frame.area * 0.02) }

    private func visibleWindows(of profile: String?, excluding: Window? = nil) -> [Window] {
        windows.values.filter { w in
            w !== excluding && w.profile != nil && (profile == nil || w.profile == profile)
                && parked[w.id] == nil && !isMinimized(w)
                && !(AX.frame(w.element).map(isOffscreen) ?? true)
        }
    }

    private func mostRecent(_ ws: [Window]) -> Window? { ws.max { $0.lastFocus < $1.lastFocus } }

    private var defaultFrame: CGRect {
        let vf = Geo.toAX(NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800))
        return vf.insetBy(dx: vf.width * 0.06, dy: vf.height * 0.06)
    }

    /// A frame that is actually visible on the current displays (a display may have gone away).
    private func onScreen(_ f: CGRect) -> CGRect {
        Geo.visibleArea(f) >= f.area * 0.3 ? f : (lastVisibleFrame.flatMap { Geo.visibleArea($0) > 0 ? $0 : nil } ?? defaultFrame)
    }

    // MARK: - Parking

    /// Top-left point that leaves a 1x1 pt sliver of the window inside a bottom corner of
    /// `screen`, picking the corner whose overflow does not land on another display.
    private func parkOrigin(size: CGSize, screen: CGRect) -> CGPoint {
        let others = Geo.screens.filter { $0 != screen }
        let candidates = [
            CGPoint(x: screen.maxX - 1, y: screen.maxY - 1),               // bottom-right
            CGPoint(x: screen.minX - size.width + 1, y: screen.maxY - 1),  // bottom-left
        ]
        func overlap(_ p: CGPoint) -> CGFloat {
            let r = CGRect(origin: p, size: size)
            return others.reduce(0) { $0 + $1.intersection(r).area }
        }
        return candidates.min { overlap($0) < overlap($1) }!
    }

    private func parkScreen(reference: CGRect?) -> CGRect {
        if let r = reference, let s = Geo.screen(containing: r) { return s }
        return Geo.toAX(NSScreen.main?.frame ?? .zero)
    }

    private func park(_ w: Window, realFrame: CGRect, screen: CGRect) {
        parked[w.id] = realFrame
        AX.setPosition(w.element, parkOrigin(size: realFrame.size, screen: screen))
    }

    // MARK: - Switching

    func switchRelative(_ delta: Int) {
        reloadProfiles()
        guard !profiles.isEmpty else { return }
        let current = profiles.firstIndex { $0.dir == currentProfileGuess() } ?? 0
        let next = ((current + delta) % profiles.count + profiles.count) % profiles.count
        switchTo(profiles[next].dir)
    }

    func jump(_ n: Int) {
        reloadProfiles()
        guard n >= 1, n <= profiles.count else { NSSound.beep(); return }
        switchTo(profiles[n - 1].dir)
    }

    private func currentProfileGuess() -> String? {
        if let axApp, let f = AX.element(axApp, kAXFocusedWindowAttribute), let w = register(f),
           let p = w.profile, parked[w.id] == nil { return p }
        return activeProfile
    }

    /// Show `target`'s window in place of the current one. `requested` pins which window of the
    /// target profile to show (a newly created one, or one the user focused via Cmd+` etc.).
    func switchTo(_ target: String, requested: Window? = nil, at frame: CGRect? = nil, reason: String = "hotkey") {
        if busy { queued = { [weak self] in self?.switchTo(target, requested: requested, at: frame, reason: reason) }; return }
        guard axApp != nil, let app = Helium.running, app.processIdentifier == pid else {
            launch(target)
            return
        }
        refreshWindows()
        let targetWindows = windows.values.filter { $0.profile == target }
        if targetWindows.isEmpty { launch(target); return }

        let reference = mostRecent(visibleWindows(of: activeProfile, excluding: requested).filter { $0.profile != target })
            ?? mostRecent(visibleWindows(of: nil, excluding: requested).filter { $0.profile != target })
        let primary = requested
            ?? mostRecent(targetWindows.filter { parked[$0.id] == nil && !isMinimized($0) })
            ?? mostRecent(targetWindows)!

        if let reference, isFullScreen(reference), !isFullScreen(primary) {
            // A native full-screen window lives in its own Space and cannot be repositioned:
            // leave full screen, swap at the restored frame, then make the target full screen.
            // Stays busy until both Space animations are over, and stays quiet a moment longer:
            // during them macOS hands focus to whatever window is topmost on the desktop.
            busy = true
            quiet(4)
            AX.setBool(reference.element, "AXFullScreen", false)
            waitUntil({ [weak self] in self.map { !$0.isFullScreen(reference) } ?? true }, timeout: 3) { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard let self else { return }
                    self.perform(target, primary: primary, reference: reference, frame: frame, reason: reason)
                    AX.setBool(primary.element, "AXFullScreen", true)
                    self.waitUntil({ [weak self] in self.map { $0.isFullScreen(primary) } ?? true }, timeout: 3) { [weak self] in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            guard let self else { return }
                            self.quiet(1.5)
                            self.focus(primary)
                            self.finish()
                            self.reparkDrifted(after: 0.3)
                        }
                    }
                }
            }
            return
        }
        busy = true
        perform(target, primary: primary, reference: reference, frame: frame, reason: reason)
        finish()
    }

    private func finish() {
        busy = false
        if let q = queued { queued = nil; q() }
    }

    private func perform(_ target: String, primary: Window, reference: Window?, frame: CGRect?, reason: String) {
        let refFrame = frame ?? reference.flatMap { AX.frame($0.element) }
        let screen = parkScreen(reference: refFrame ?? parked[primary.id] ?? AX.frame(primary.element))

        // 1. Bring the target profile's windows in; the primary takes the current window's exact frame.
        for w in windows.values where w.profile == target {
            if w === primary {
                if isMinimized(w) { AX.setBool(w.element, kAXMinimizedAttribute, false) }
                if !isFullScreen(w) {
                    let f = refFrame ?? parked[w.id].map(onScreen) ?? AX.frame(w.element).map(onScreen) ?? defaultFrame
                    AX.setFrame(w.element, f)
                }
            } else if let real = parked[w.id] {
                AX.setFrame(w.element, onScreen(real))
            }
            parked[w.id] = nil
        }
        // 2. Focus it before parking the old one, so the desktop never shows through.
        focus(primary)
        // 3. Park every other profile's on-screen windows. Minimized windows stay in the Dock and
        //    full-screen ones stay in their own Space: neither is on this screen.
        for w in windows.values where w.profile != nil && w.profile != target && parked[w.id] == nil {
            guard !isMinimized(w), !isFullScreen(w), let f = AX.frame(w.element) else { continue }
            park(w, realFrame: isOffscreen(f) ? (refFrame ?? onScreen(f)) : f, screen: screen)
        }
        let previous = activeProfile
        activeProfile = target
        profileUsedAt[target] = Date()
        let shownFrame = AX.frame(primary.element)
        if let f = shownFrame, !isOffscreen(f) { lastVisibleFrame = f }
        Log.write("switch \(previous ?? "-") -> \(target) [\(reason)] window \(primary.id) frame \(shownFrame.map { "\($0)" } ?? "?")")
        save()
        if config.showName, let name = profileName(target) {
            pill.show(name, over: shownFrame, seconds: config.pillSeconds)
        }
    }

    private func focus(_ w: Window) {
        AX.setBool(w.element, kAXMainAttribute, true)
        AX.perform(w.element, kAXRaiseAction)
        if let axApp {
            AXUIElementSetAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, w.element)
            if Helium.running?.isActive != true { AX.setBool(axApp, kAXFrontmostAttribute, true) }
        }
        focusCounter += 1
        w.lastFocus = focusCounter
    }

    private func waitUntil(_ cond: @escaping () -> Bool, timeout: TimeInterval, then: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if cond() || Date() > deadline { then(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
        }
        poll()
    }

    /// Opens a window for `profile`. LaunchServices (not a child process) so Helium is never
    /// attributed to the switcher; with Helium running, the new instance hands the command line
    /// to the existing browser process and exits, which then opens the profile's window.
    func launch(_ profile: String) {
        guard let url = Helium.appURL else { Log.write("Helium.app not found"); return }
        pendingLaunch = (profile, Date().addingTimeInterval(15))
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = ["--profile-directory=\(profile)"]
        cfg.activates = true
        Log.write("launching a window for \(profile)")
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, error in
            if let error { Log.write("launch failed: \(error.localizedDescription)") }
        }
    }

    // MARK: - AX events

    fileprivate func handle(_ notification: String, _ el: AXUIElement) {
        switch notification {
        case kAXWindowCreatedNotification: windowCreated(el)
        case kAXFocusedWindowChangedNotification: focusChanged(el)
        case kAXUIElementDestroyedNotification: windowDestroyed(el)
        case kAXMovedNotification, kAXResizedNotification: windowMoved(el)
        default: break
        }
    }

    private func windowCreated(_ el: AXUIElement) {
        guard let w = register(el) else { return }
        if w.profile != nil { newWindow(w) } else { identifyLater(w, attempt: 0) }
    }

    /// Titles are sometimes set a moment after the window appears.
    private func identifyLater(_ w: Window, attempt: Int) {
        let delays = [0.1, 0.2, 0.3, 0.5, 1.0, 1.5]
        guard attempt < delays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            guard let self, self.windows[w.id] === w, self.isAlive(w) else { return }
            if let p = self.identify(w) { w.profile = p; self.newWindow(w) }
            else { self.identifyLater(w, attempt: attempt + 1) }
        }
    }

    private func newWindow(_ w: Window) {
        guard let p = w.profile else { return }
        let explicit = pendingLaunch.map { $0.profile == p && $0.deadline > Date() } ?? false
        if explicit { pendingLaunch = nil }
        save()
        let restoring = heliumLaunchedAt.map { Date().timeIntervalSince($0) < 4 } ?? false
        if restoring && !explicit {
            // Session restore right after Helium started: keep one profile, park the rest.
            if activeProfile == nil || visibleWindows(of: activeProfile).isEmpty && !windows.values.contains(where: { $0.profile == activeProfile && $0 !== w }) {
                activeProfile = p
            }
            enforce()
            return
        }
        if p == activeProfile || activeProfile == nil {
            activeProfile = p
            if let f = AX.frame(w.element), isOffscreen(f) {
                AX.setFrame(w.element, mostRecent(visibleWindows(of: p, excluding: w)).flatMap { AX.frame($0.element) } ?? onScreen(f))
            }
            save()
            return
        }
        if config.foldNewWindows || explicit {
            switchTo(p, requested: w, reason: explicit ? "launched window" : "new window")
        }
    }

    private func focusChanged(_ el: AXUIElement) {
        guard let w = register(el) else { return }
        focusCounter += 1
        w.lastFocus = focusCounter
        guard !busy, let p = w.profile, p != activeProfile || parked[w.id] != nil else { return }
        if Date().timeIntervalSince(w.firstSeen) < 1.5 { return } // new windows are handled by newWindow()
        // Decide a moment later: if focus fell onto a parked window only because the user closed
        // the window in front of it, that is not a request to switch profiles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.resolveFocus(w) }
    }

    private func resolveFocus(_ w: Window) {
        guard !busy, windows[w.id] === w, let p = w.profile, let axApp,
              let focused = AX.element(axApp, kAXFocusedWindowAttribute), AX.windowID(focused) == w.id,
              p != activeProfile || parked[w.id] != nil else { return }
        if Date() < quietUntil {
            // A Space change (or our own full-screen hand-off) put focus here, not the user.
            if let keep = mostRecent(visibleWindows(of: activeProfile).filter { !isFullScreen($0) }) { focus(keep) }
            return
        }
        if Date().timeIntervalSince(lastDestroyAt) < 1.2 {
            // Focus fell here because the user closed a window: keep the active profile if it
            // still has a window; otherwise lastVisibleWindowClosed() decides what comes back.
            if let keep = mostRecent(visibleWindows(of: activeProfile)) { focus(keep) }
            return
        }
        switchTo(p, requested: w, reason: "focused")
    }

    /// Ignore focus moves for a while (Space changes, full-screen transitions).
    func quiet(_ seconds: TimeInterval) {
        quietUntil = max(quietUntil, Date().addingTimeInterval(seconds))
    }

    /// Keeps the invariant when something other than us moves a window: another profile's window
    /// that lands on screen (it left full screen, the Window menu centred it, a display changed)
    /// goes back to its corner.
    private func windowMoved(_ el: AXUIElement) {
        if let id = AX.windowID(el), parked[id] == nil, let f = AX.frame(el), !isOffscreen(f) { knownFrames[id] = f }
        guard !busy, let id = AX.windowID(el), let w = windows[id], let p = w.profile, p != activeProfile,
              !driftChecks.contains(id) else { return }
        driftChecks.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.driftChecks.remove(id)
            guard !self.busy, self.windows[id] === w, w.profile != self.activeProfile,
                  !self.isMinimized(w), !self.isFullScreen(w), let f = AX.frame(w.element), !self.isOffscreen(f) else { return }
            let ref = self.mostRecent(self.visibleWindows(of: self.activeProfile)).flatMap { AX.frame($0.element) }
            Log.write("window \(id) (\(p)) came back on screen; parking it again")
            self.park(w, realFrame: self.parked[id] ?? f, screen: self.parkScreen(reference: ref ?? f))
            self.save()
        }
    }

    private func windowDestroyed(_ el: AXUIElement) {
        guard let (id, w) = windows.first(where: { CFEqual($0.value.element, el) }) else { return }
        windows[id] = nil
        let wasParked = parked.removeValue(forKey: id) != nil
        let closedFrame = knownFrames.removeValue(forKey: id)
        save()
        guard !wasParked, w.profile != nil else { return }
        lastDestroyAt = Date()
        if !parked.isEmpty {
            // Wait a moment: when Helium itself quits, all its windows go at once, and touching the
            // tucked-away ones first would change the session Helium saves.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.lastVisibleWindowClosed(frame: closedFrame)
            }
        }
    }

    /// The user closed the last visible window while other profiles are tucked away. By default the
    /// most recently used of those profiles comes back in the same spot, so Helium never sits there
    /// with only invisible windows. With closeHiddenWithLast, the tucked-away windows are closed
    /// instead (Helium then quits); that is off by default because it can lose tabs.
    private func lastVisibleWindowClosed(frame: CGRect?) {
        guard let axApp, let app = Helium.running, app.processIdentifier == pid, !parked.isEmpty else { return }
        refreshWindows()
        // Any standard window that is not parked (incognito, profile picker, minimized ones...)
        // means Helium is not sitting there invisibly.
        let others = AX.elements(axApp, kAXWindowsAttribute).filter { el in
            guard AX.string(el, kAXSubroleAttribute) == kAXStandardWindowSubrole as String,
                  let id = AX.windowID(el) else { return false }
            return parked[id] == nil
        }
        guard others.isEmpty, !busy else { return }
        if config.closeHiddenWithLast {
            Log.write("last visible window closed; closing \(parked.count) tucked-away window(s)")
            for id in Array(parked.keys) {
                guard let w = windows[id], let close = AX.element(w.element, kAXCloseButtonAttribute) else { continue }
                AX.perform(close, kAXPressAction)
            }
            return
        }
        let candidates = parked.keys.compactMap { windows[$0] }.filter { $0.profile != nil }
        guard let back = candidates.max(by: { a, b in
            let ta = profileUsedAt[a.profile!] ?? .distantPast, tb = profileUsedAt[b.profile!] ?? .distantPast
            return ta != tb ? ta < tb : a.lastFocus < b.lastFocus
        }), let profile = back.profile else { return }
        let target = mostRecent(candidates.filter { $0.profile == profile }) ?? back
        Log.write("last visible window closed; bringing back \(profile)")
        switchTo(profile, requested: target, at: frame ?? lastVisibleFrame.map(onScreen), reason: "last window closed")
    }

    // MARK: - Adoption, enforcement, restore

    /// Called whenever we (re)attach to Helium: on switcher start, after a crash/SIGKILL restart,
    /// and when Helium launches. Re-adopts windows that are still parked according to state.json.
    private func adopt() {
        reloadProfiles()
        let state = PersistedState.load()
        let samePID = state.heliumPID == pid
        if samePID {
            persistedProfiles = Dictionary(uniqueKeysWithValues: state.windowProfiles.compactMap { k, v in
                UInt32(k).map { (CGWindowID($0), v) } })
        }
        refreshWindows()
        var readopted = 0
        if samePID {
            for p in state.parked {
                guard let w = windows[CGWindowID(p.windowID)], let f = AX.frame(w.element) else { continue }
                if w.profile == nil { w.profile = p.profile }
                if isOffscreen(f) { parked[w.id] = p.realFrame; readopted += 1 }
            }
        }
        if let axApp, let f = AX.element(axApp, kAXFocusedWindowAttribute), let w = register(f) {
            focusCounter += 1
            w.lastFocus = focusCounter
            if let p = w.profile, parked[w.id] == nil, let fr = AX.frame(w.element), !isOffscreen(fr) { activeProfile = p }
        }
        if activeProfile == nil || !windows.values.contains(where: { $0.profile == activeProfile }) {
            activeProfile = mostRecent(visibleWindows(of: nil))?.profile ?? windows.values.first(where: { $0.profile != nil })?.profile ?? activeProfile
        }
        Log.write("adopted \(windows.count) window(s), re-adopted \(readopted) parked, active=\(activeProfile ?? "-")")
        enforce()
    }

    /// Make the invariant true: only the active profile's windows are on screen.
    private func enforce() {
        guard let active = activeProfile else { save(); return }
        let ref = mostRecent(visibleWindows(of: active)).flatMap { AX.frame($0.element) }
        let refFrame = ref ?? lastVisibleFrame.map(onScreen) ?? defaultFrame
        let screen = parkScreen(reference: refFrame)
        var placedPrimary = ref != nil
        for w in windows.values.sorted(by: { $0.lastFocus > $1.lastFocus }) where w.profile != nil && parked[w.id] == nil {
            guard !isMinimized(w), !isFullScreen(w), let f = AX.frame(w.element) else { continue }
            if w.profile == active {
                if isOffscreen(f) {
                    // e.g. Helium restored this window where it was parked before it quit.
                    AX.setFrame(w.element, placedPrimary ? onScreen(f) : refFrame)
                    placedPrimary = true
                }
            } else {
                park(w, realFrame: isOffscreen(f) ? refFrame : f, screen: screen)
            }
        }
        save()
    }

    /// macOS pulls off-screen windows back inside the screen during Space transitions (entering
    /// or leaving full screen, switching desktops). Sweep parked windows back into their corner.
    func reparkDrifted(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.busy, self.axApp != nil else { return }
            let ref = self.mostRecent(self.visibleWindows(of: self.activeProfile)).flatMap { AX.frame($0.element) }
            var moved = 0
            for (id, real) in self.parked {
                guard let w = self.windows[id], !self.isMinimized(w), !self.isFullScreen(w),
                      let f = AX.frame(w.element), !self.isOffscreen(f) else { continue }
                self.park(w, realFrame: real, screen: self.parkScreen(reference: ref ?? f))
                moved += 1
            }
            if moved > 0 { Log.write("re-parked \(moved) window(s) macOS had moved on screen"); self.save() }
        }
    }

    /// The AX window list only covers the current Space, so windows on another desktop are only
    /// seen once the user goes there: register and enforce again after every Space change.
    func spaceChanged() {
        quiet(1.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, !self.busy, self.axApp != nil else { return }
            self.refreshWindows()
            self.enforce()
            self.reparkDrifted(after: 0)
        }
    }

    /// Displays changed: re-park so no parked window ends up visible or on a missing display.
    func screensChanged() {
        guard axApp != nil else { return }
        refreshWindows()
        let ref = mostRecent(visibleWindows(of: activeProfile)).flatMap { AX.frame($0.element) }
        let screen = parkScreen(reference: ref)
        for (id, real) in parked { if let w = windows[id] { park(w, realFrame: real, screen: screen) } }
        save()
    }

    /// Put every parked window back at its real frame (Quit, SIGTERM, crash handler fallback).
    func restoreAll() {
        for (id, real) in parked {
            if let w = windows[id] { AX.setFrame(w.element, onScreen(real)) }
        }
        if !parked.isEmpty { Log.write("restored \(parked.count) parked window(s)") }
        parked.removeAll()
        save()
    }

    private func save() {
        var s = PersistedState()
        s.heliumPID = pid
        s.activeProfile = activeProfile
        s.lastVisibleFrame = lastVisibleFrame
        for (id, w) in windows { if let p = w.profile { s.windowProfiles[String(id)] = p } }
        s.parked = parked.map { id, f in .init(windowID: id, profile: windows[id]?.profile ?? "", realFrame: f) }
        s.save()
        CrashRestore.update(parked.compactMap { id, f in windows[id].map { ($0.element, onScreen(f)) } })
        onChange()
    }

    // MARK: - Debug / test support

    func statusJSON() -> [String: Any] {
        refreshWindows()
        let focused = axApp.flatMap { AX.element($0, kAXFocusedWindowAttribute) }.flatMap(AX.windowID)
        let list: [[String: Any]] = windows.values.sorted { $0.id < $1.id }.map { w in
            let f = AX.frame(w.element) ?? .zero
            return [
                "id": w.id, "profile": w.profile ?? NSNull(), "title": AX.string(w.element, kAXTitleAttribute) ?? "",
                "frame": [f.minX, f.minY, f.width, f.height], "parked": parked[w.id] != nil,
                "realFrame": parked[w.id].map { [$0.minX, $0.minY, $0.width, $0.height] } ?? NSNull(),
                "focused": focused == w.id, "minimized": isMinimized(w), "fullScreen": isFullScreen(w),
                "offscreen": isOffscreen(f),
            ]
        }
        return ["active": activeProfile ?? NSNull(), "heliumPID": pid ?? NSNull(), "windows": list,
                "heliumFrontmost": Helium.running?.isActive ?? false, "busy": busy]
    }

    func window(_ id: CGWindowID) -> AXUIElement? {
        refreshWindows()
        return windows[id]?.element
    }
}

private func axObserverCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString,
                                _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<Switcher>.fromOpaque(refcon).takeUnretainedValue().handle(notification as String, element)
}

/// Last-resort restore for fatal signals. Everything the handler touches is prepared in advance
/// (elements and AXValues), so the handler itself only sends the AX messages and re-raises.
enum CrashRestore {
    private static var entries: [(AXUIElement, AXValue, AXValue)] = []
    fileprivate static let positionKey = kAXPositionAttribute as CFString
    fileprivate static let sizeKey = kAXSizeAttribute as CFString

    static func update(_ items: [(AXUIElement, CGRect)]) {
        entries = items.compactMap { el, f in
            var p = f.origin, s = f.size
            guard let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &s) else { return nil }
            return (el, pv, sv)
        }
    }

    static func install() {
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE] {
            signal(sig, crashSignalHandler)
        }
    }

    fileprivate static func run() {
        for (el, pos, size) in entries {
            AXUIElementSetAttributeValue(el, sizeKey, size)
            AXUIElementSetAttributeValue(el, positionKey, pos)
        }
    }
}

private func crashSignalHandler(_ sig: Int32) {
    CrashRestore.run()
    signal(sig, SIG_DFL)
    raise(sig)
}
