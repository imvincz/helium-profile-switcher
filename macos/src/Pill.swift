import AppKit

/// Brief, non-activating, click-through name pill shown over the window after a switch.
final class NamePill {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?
    private var generation = 0

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle, .transient]

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.masksToBounds = true

        label.font = .systemFont(ofSize: 17, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: blur.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: blur.centerYAnchor),
        ])
        p.contentView = blur
        return p
    }

    /// `windowFrame` is in AX coordinates (top-left origin).
    func show(_ text: String, over windowFrame: CGRect?, seconds: Double) {
        let p = panel ?? makePanel()
        panel = p
        label.stringValue = text
        let size = NSSize(width: max(120, label.intrinsicContentSize.width + 48), height: 40)
        let anchor = windowFrame.map(Geo.toAppKit) ?? NSScreen.main?.visibleFrame ?? .zero
        let origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY - size.height - 64)
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        p.contentView?.layer?.cornerRadius = size.height / 2
        hideWork?.cancel()
        generation += 1
        let gen = generation
        p.alphaValue = 1
        p.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                p.animator().alphaValue = 0
            }, completionHandler: {
                if self?.generation == gen { p.orderOut(nil) }
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}
