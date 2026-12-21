import ApplicationServices
import AppKit

/// Bundle id, LaunchAgent label and notification prefix. install.sh uses the same value.
let switcherBundleID = "io.github.imvincz.HeliumProfileSwitcher"

// Private but long-stable API (used by AeroSpace, Rectangle, yabai, Hammerspoon):
// maps an AX window element to its WindowServer CGWindowID.
@_silgen_name("_AXUIElementGetWindow")
@discardableResult
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

enum AX {
    static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let v = value else { return nil }
        return v as? T
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let v = value,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func elements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success,
              let arr = value as? [AnyObject] else { return [] }
        return arr.compactMap { item in
            CFGetTypeID(item) == AXUIElementGetTypeID() ? (item as! AXUIElement) : nil
        }
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) }
    static func bool(_ el: AXUIElement, _ name: String) -> Bool? {
        let n: NSNumber? = attr(el, name)
        return n?.boolValue
    }

    static func windowID(_ el: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(el, &id) == .success, id != 0 else { return nil }
        return id
    }

    static func position(_ el: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    static func size(_ el: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    /// Frame in AX/CoreGraphics global coordinates (origin top-left of the primary display, y down).
    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = position(el), let s = size(el) else { return nil }
        return CGRect(origin: p, size: s)
    }

    @discardableResult
    static func setPosition(_ el: AXUIElement, _ p: CGPoint) -> Bool {
        var p = p
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        return AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v) == .success
    }

    @discardableResult
    static func setSize(_ el: AXUIElement, _ s: CGSize) -> Bool {
        var s = s
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v) == .success
    }

    /// Size, position, size: the second size call fixes the case where the first one was
    /// clamped because the window was still at its old position (e.g. near a screen edge
    /// or on a smaller display).
    static func setFrame(_ el: AXUIElement, _ f: CGRect) {
        setSize(el, f.size)
        setPosition(el, f.origin)
        setSize(el, f.size)
        if let cur = frame(el), cur.origin != f.origin { setPosition(el, f.origin) }
    }

    @discardableResult
    static func setBool(_ el: AXUIElement, _ name: String, _ value: Bool) -> Bool {
        AXUIElementSetAttributeValue(el, name as CFString, (value ? kCFBooleanTrue : kCFBooleanFalse)!) == .success
    }

    @discardableResult
    static func perform(_ el: AXUIElement, _ action: String) -> Bool {
        AXUIElementPerformAction(el, action as CFString) == .success
    }

    static func attributeNames(_ el: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(el, &names) == .success, let n = names as? [String] else { return [] }
        return n
    }

    static func describe(_ value: CFTypeRef?) -> String {
        guard let v = value else { return "nil" }
        let tid = CFGetTypeID(v)
        if tid == AXUIElementGetTypeID() {
            let el = v as! AXUIElement
            return "<AXUIElement role=\(string(el, kAXRoleAttribute) ?? "?") title=\(string(el, kAXTitleAttribute) ?? "")>"
        }
        if tid == AXValueGetTypeID() {
            let av = v as! AXValue
            switch AXValueGetType(av) {
            case .cgPoint: var p = CGPoint.zero; AXValueGetValue(av, .cgPoint, &p); return "\(p)"
            case .cgSize: var s = CGSize.zero; AXValueGetValue(av, .cgSize, &s); return "\(s)"
            case .cgRect: var r = CGRect.zero; AXValueGetValue(av, .cgRect, &r); return "\(r)"
            case .cfRange: var r = CFRange(); AXValueGetValue(av, .cfRange, &r); return "range(\(r.location),\(r.length))"
            default: return "\(av)"
            }
        }
        if let arr = v as? [AnyObject] { return "[\(arr.count) items]" }
        return String(describing: v)
    }
}

/// Coordinate helpers. AX and CGWindowList use a top-left origin on the primary display
/// with y growing downward; AppKit (NSScreen) uses bottom-left with y growing upward.
enum Geo {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    static func toAX(_ r: NSRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func toAppKit(_ r: CGRect) -> NSRect {
        NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// Screen frames in AX coordinates.
    static var screens: [CGRect] { NSScreen.screens.map { toAX($0.frame) } }

    static func screen(containing r: CGRect) -> CGRect? {
        let all = screens
        return all.max(by: { $0.intersection(r).area < $1.intersection(r).area })
            .flatMap { $0.intersection(r).area > 0 ? $0 : nil }
    }

    static func visibleArea(_ r: CGRect) -> CGFloat {
        screens.reduce(0) { $0 + $1.intersection(r).area }
    }
}

extension CGRect {
    var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}
