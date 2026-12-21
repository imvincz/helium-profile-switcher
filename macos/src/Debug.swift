import AppKit
import ApplicationServices

/// Diagnostics, written to `debug-dump.txt` in the support folder. Used to investigate
/// what Helium exposes per window, and by the test harness to read back frames.
enum Debug {
    static func dump(deep: Bool) -> String {
        var out = "AX trusted: \(AXIsProcessTrusted())\n"
        out += "screens (AX coords): \(Geo.screens)\n"
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: Helium.bundleID) {
            let pid = app.processIdentifier
            out += "\n== Helium pid \(pid) active=\(app.isActive)\n"
            let axApp = AXUIElementCreateApplication(pid)
            for w in AX.elements(axApp, kAXWindowsAttribute) {
                out += "\n-- window id=\(AX.windowID(w).map(String.init) ?? "?")\n"
                for name in AX.attributeNames(w) {
                    var v: CFTypeRef?
                    AXUIElementCopyAttributeValue(w, name as CFString, &v)
                    out += "   \(name) = \(AX.describe(v))\n"
                }
                if deep {
                    var count = 0
                    walk(w, depth: 0, maxDepth: 12, count: &count, out: &out)
                }
            }
            if let menuBar = AX.element(axApp, kAXMenuBarAttribute) {
                for top in AX.elements(menuBar, kAXChildrenAttribute) {
                    let title = AX.string(top, kAXTitleAttribute) ?? ""
                    guard title == "Window" || title == "Profiles" || title == "People" else { continue }
                    out += "\n== menu \(title)\n"
                    for menu in AX.elements(top, kAXChildrenAttribute) {
                        for item in AX.elements(menu, kAXChildrenAttribute) {
                            let t = AX.string(item, kAXTitleAttribute) ?? ""
                            let mark = AX.string(item, kAXMenuItemMarkCharAttribute) ?? ""
                            out += "   [\(mark)] \(t)\n"
                        }
                    }
                }
            }
            let list = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
            out += "\n== CGWindowList for pid \(pid)\n"
            for info in list where (info[kCGWindowOwnerPID as String] as? Int32) == pid {
                let layer = info[kCGWindowLayer as String] as? Int ?? -1
                guard layer == 0 else { continue }
                out += "   \(info)\n"
            }
        }
        return out
    }

    private static func walk(_ el: AXUIElement, depth: Int, maxDepth: Int, count: inout Int, out: inout String) {
        guard depth <= maxDepth, count < 400 else { return }
        count += 1
        let role = AX.string(el, kAXRoleAttribute) ?? "?"
        let sub = AX.string(el, kAXSubroleAttribute) ?? ""
        let title = AX.string(el, kAXTitleAttribute) ?? ""
        let desc = AX.string(el, kAXDescriptionAttribute) ?? ""
        let help = AX.string(el, kAXHelpAttribute) ?? ""
        let ident = AX.string(el, kAXIdentifierAttribute) ?? ""
        var value = ""
        if let v: String = AX.attr(el, kAXValueAttribute) { value = String(v.prefix(80)) }
        out += String(repeating: "  ", count: depth + 1)
            + "\(role)/\(sub) title=\"\(title)\" desc=\"\(desc)\" help=\"\(help)\" id=\"\(ident)\" value=\"\(value)\"\n"
        if role == "AXWebArea" { return } // never walk into page content
        for child in AX.elements(el, kAXChildrenAttribute) {
            walk(child, depth: depth + 1, maxDepth: maxDepth, count: &count, out: &out)
        }
    }
}
