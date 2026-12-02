import AppKit

enum StatusIcon {
    static let itemLength: CGFloat = 20
    static let activityColor = NSColor(srgbRed: 0.88, green: 0.36, blue: 0.97, alpha: 1)
    static let cursor: NSImage = {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.chat")
            ?? URL(fileURLWithPath: "/Applications/ChatGPT.app")
        let glyph = app.appendingPathComponent("Contents/Resources/computer-use.svg")
        let image = NSImage(contentsOf: glyph) ?? roundedCursor()
        image.size = NSSize(width: 16, height: 17.33)
        image.isTemplate = true
        return image
    }()

    private static func roundedCursor() -> NSImage {
        NSImage(size: NSSize(width: 12, height: 13), flipped: true) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0.8, y: 3))
            path.curve(to: NSPoint(x: 3, y: 1), controlPoint1: NSPoint(x: 0.3, y: 1.3), controlPoint2: NSPoint(x: 1.4, y: 0.4))
            path.line(to: NSPoint(x: 10.5, y: 3.7))
            path.curve(to: NSPoint(x: 10.6, y: 6.6), controlPoint1: NSPoint(x: 12, y: 4.2), controlPoint2: NSPoint(x: 12, y: 6))
            path.line(to: NSPoint(x: 8, y: 8))
            path.line(to: NSPoint(x: 6.5, y: 10.9))
            path.curve(to: NSPoint(x: 3.5, y: 10.8), controlPoint1: NSPoint(x: 5.8, y: 12.3), controlPoint2: NSPoint(x: 4, y: 12.2))
            path.close()
            NSColor.black.setFill()
            path.fill()
            return true
        }
    }
}

final class StatusActivityIndicator: NSView {
    private weak var button: NSStatusBarButton?
    private var paused = false

    func update(button: NSStatusBarButton?, active: Bool, paused: Bool) {
        self.button = button
        self.paused = paused
        isHidden = !active && !paused
        if let container = button?.window?.contentView, superview !== container {
            removeFromSuperview()
            frame = container.bounds
            autoresizingMask = [.width, .height]
            setAccessibilityElement(false)
            container.addSubview(self)
        }
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let button, let imageRect = button.cell?.imageRect(forBounds: button.bounds) else { return }
        let icon = convert(imageRect, from: button)
        let dot = NSRect(x: icon.maxX + 1, y: icon.midY - 3, width: 6, height: 6)
        // Use the native trailing margin; the cursor and status-item width stay fixed.
        (paused ? NSColor.systemOrange : StatusIcon.activityColor).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }
}
