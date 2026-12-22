import AppKit

/// Keep composition in the client: IMKCandidates and key panels intercept
/// the digit and arrow events that select the reranked page.
@MainActor
final class InputPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    let items = NSView()
    private let padding: CGFloat = 12

    init(radius: CGFloat) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true

        let surface = InputSurface()
        surface.radius = radius
        surface.padding = padding
        surface.addSubview(items)
        contentView = surface
    }

    static func visibleFrame(at anchor: NSRect) -> NSRect {
        let caret = NSPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(caret) } ?? NSScreen.main
        return (screen?.visibleFrame ?? NSRect(origin: anchor.origin, size: NSSize(width: 800, height: 600)))
            .insetBy(dx: 4, dy: 4)
    }

    func present(size: NSSize, anchor: NSRect) {
        let bounds = Self.visibleFrame(at: anchor)
        let below = anchor.minY - size.height - 4
        let y = below < bounds.minY ? anchor.maxY + 4 : below
        let position = NSPoint(
            x: max(bounds.minX, min(anchor.minX, bounds.maxX - size.width)),
            y: max(bounds.minY, min(y, bounds.maxY - size.height))
        )
        // Setting isFloatingPanel resets level. Stay above floating editors.
        level = NSWindow.Level(Int(CGShieldingWindowLevel()))
        let frame = NSRect(origin: position, size: size).insetBy(dx: -padding, dy: -padding)
        setFrame(frame, display: false)
        items.frame = NSRect(origin: NSPoint(x: padding, y: padding), size: size)
        contentView?.needsDisplay = true
        orderFrontRegardless()
    }
}

/// The window stays transparent, including its corners. Drawing the shadow
/// and face from one path avoids a rectangular window-server shadow or a
/// behind-window blur spilling outside the rounded shape.
private final class InputSurface: NSView {
    var radius: CGFloat = 0
    var padding: CGFloat = 0
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        dirtyRect.fill(using: .clear)
        let face = bounds.insetBy(dx: padding, dy: padding)
        let path = NSBezierPath(roundedRect: face, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowBlurRadius = 6
        shadow.set()
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
