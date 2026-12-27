import AppKit
import Foundation

/// Shared dark obsidian frosted-glass container for all floating HeyDive panels.
/// Uses `NSVisualEffectView.maskImage` (stretchable 9-slice rounded alpha mask) so macOS WindowServer
/// clips the underlying `CABackdropLayer` blur and window shadow cleanly with ZERO rectangular white corner bleed.
public final class FrostedGlassView: NSVisualEffectView {
    public var cornerRadius: CGFloat {
        didSet {
            maskImage = Self.makeRoundedMask(cornerRadius: cornerRadius)
            needsDisplay = true
        }
    }

    private let tintOverlay = GlassTintBorderView()

    public init(frame: NSRect, cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: frame)
        self.material = .hudWindow
        self.blendingMode = .behindWindow
        self.state = .active
        self.appearance = NSAppearance(named: .vibrantDark)
        self.maskImage = Self.makeRoundedMask(cornerRadius: cornerRadius)

        tintOverlay.frame = NSRect(origin: .zero, size: frame.size)
        tintOverlay.autoresizingMask = [.width, .height]
        tintOverlay.cornerRadius = cornerRadius
        super.addSubview(tintOverlay)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        tintOverlay.frame = NSRect(origin: .zero, size: newSize)
    }

    private static func makeRoundedMask(cornerRadius r: CGFloat) -> NSImage {
        let radius = max(2, r)
        let side = radius * 2 + 4
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill()
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

private final class GlassTintBorderView: NSView {
    var cornerRadius: CGFloat = 18

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius)
        // Rich obsidian dark tint so text stays high-contrast even over pure white desktop windows
        NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.11, alpha: 0.68).setFill()
        path.fill()

        // Anti-aliased inner specular hairline border (never clipped/jagged at corners)
        let borderRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(
            roundedRect: borderRect,
            xRadius: max(1, cornerRadius - 0.5),
            yRadius: max(1, cornerRadius - 0.5)
        )
        borderPath.lineWidth = 1.0
        NSColor.white.withAlphaComponent(0.20).setStroke()
        borderPath.stroke()
    }
}
