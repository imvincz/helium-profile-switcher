import AppKit
import CoreGraphics

struct KeyCombo: Hashable {
    let keyCode: Int64
    let flags: UInt64   // only ctrl/option/cmd/shift bits

    static let relevantMask: UInt64 = CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue

    static let keyCodes: [String: Int64] = {
        var m: [String: Int64] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
            "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
            "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "escape": 53, "esc": 53,
            "home": 115, "pageup": 116, "end": 119, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let fkeys: [Int64] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in fkeys.enumerated() { m["f\(i + 1)"] = code }
        return m
    }()

    static func parseModifiers(_ parts: [String]) -> UInt64? {
        var flags: UInt64 = 0
        for p in parts {
            switch p {
            case "ctrl", "control", "⌃": flags |= CGEventFlags.maskControl.rawValue
            case "opt", "option", "alt", "⌥": flags |= CGEventFlags.maskAlternate.rawValue
            case "cmd", "command", "⌘": flags |= CGEventFlags.maskCommand.rawValue
            case "shift", "⇧": flags |= CGEventFlags.maskShift.rawValue
            default: return nil
            }
        }
        return flags
    }

    /// "ctrl+option+right" -> combo. Returns nil for "" or anything unparseable.
    static func parse(_ text: String) -> KeyCombo? {
        let parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, let code = keyCodes[key],
              let flags = parseModifiers(Array(parts.dropLast())), flags != 0 else { return nil }
        return KeyCombo(keyCode: code, flags: flags)
    }

    /// For menu display.
    var modifierMask: NSEvent.ModifierFlags {
        var m: NSEvent.ModifierFlags = []
        if flags & CGEventFlags.maskControl.rawValue != 0 { m.insert(.control) }
        if flags & CGEventFlags.maskAlternate.rawValue != 0 { m.insert(.option) }
        if flags & CGEventFlags.maskCommand.rawValue != 0 { m.insert(.command) }
        if flags & CGEventFlags.maskShift.rawValue != 0 { m.insert(.shift) }
        return m
    }
}

enum HotkeyAction: Equatable {
    case next, previous, jump(Int)
}

/// A session-level CGEventTap that swallows only the configured combos, and only while
/// Helium is the frontmost app; every other key event passes through untouched.
final class HotkeyTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private(set) var bindings: [KeyCombo: HotkeyAction] = [:]
    private var swallowedKeyUps = Set<Int64>()
    var isHeliumFrontmost: () -> Bool = { false }
    var onAction: (HotkeyAction) -> Void = { _ in }
    var isActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func configure(_ config: Config) {
        var b: [KeyCombo: HotkeyAction] = [:]
        if let c = KeyCombo.parse(config.nextProfile) { b[c] = .next }
        else if !config.nextProfile.isEmpty { Log.write("config: cannot parse nextProfile \"\(config.nextProfile)\"") }
        if let c = KeyCombo.parse(config.previousProfile) { b[c] = .previous }
        else if !config.previousProfile.isEmpty { Log.write("config: cannot parse previousProfile \"\(config.previousProfile)\"") }
        let modParts = config.jumpToProfileModifiers.lowercased().split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if !modParts.isEmpty {
            if let flags = KeyCombo.parseModifiers(modParts), flags != 0 {
                for n in 1...9 { b[KeyCombo(keyCode: KeyCombo.keyCodes["\(n)"]!, flags: flags)] = .jump(n) }
            } else {
                Log.write("config: cannot parse jumpToProfileModifiers \"\(config.jumpToProfileModifiers)\"")
            }
        }
        bindings = b
    }

    func combo(for action: HotkeyAction) -> KeyCombo? { bindings.first(where: { $0.value == action })?.key }

    /// Returns false if the tap could not be created (no Accessibility permission yet).
    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask(mask), callback: hotkeyTapCallback,
                                        userInfo: refcon) else { return false }
        tap = t
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        Log.write("event tap installed")
        return true
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(event)
        case .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if swallowedKeyUps.remove(code) != nil { return nil }
            return Unmanaged.passUnretained(event)
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags.rawValue & KeyCombo.relevantMask
            guard let action = bindings[KeyCombo(keyCode: code, flags: flags)], isHeliumFrontmost() else {
                return Unmanaged.passUnretained(event)
            }
            swallowedKeyUps.insert(code)
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                // Never do the work inside the tap callback: a slow callback gets the tap disabled.
                DispatchQueue.main.async { self.onAction(action) }
            }
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Test helper: injects a combo at the HID level so it travels through the real tap.
    static func post(_ combo: KeyCombo) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(combo.keyCode), keyDown: down) else { continue }
            e.flags = CGEventFlags(rawValue: combo.flags)
            e.post(tap: .cghidEventTap)
        }
    }
}

private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                               refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotkeyTap>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
}
