import AppKit
import QuartzCore

/// Lightweight mouse-through floating caption strip placed below the main capsule.
public final class LiveCaptionStripPanel: NSPanel {
    private let glassView = FrostedGlassView(frame: NSRect(x: 0, y: 0, width: 348, height: 46), cornerRadius: 14)
    private let roleDot = NSView()
    private let captionLabel = NSTextField(labelWithString: "")
    private var fadeWorkItem: DispatchWorkItem?

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 348, height: 46),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        alphaValue = 0.0

        glassView.autoresizingMask = [.width, .height]

        roleDot.frame = NSRect(x: 13, y: 19, width: 7, height: 7)
        roleDot.wantsLayer = true
        roleDot.layer?.cornerRadius = 3.5
        roleDot.layer?.backgroundColor = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0).cgColor
        glassView.addSubview(roleDot)

        captionLabel.frame = NSRect(x: 27, y: 6, width: 308, height: 34)
        captionLabel.font = .systemFont(ofSize: 12, weight: .medium)
        captionLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        captionLabel.lineBreakMode = .byTruncatingHead
        captionLabel.maximumNumberOfLines = 2
        captionLabel.cell?.wraps = true
        captionLabel.cell?.isScrollable = false
        captionLabel.alignment = .left
        glassView.addSubview(captionLabel)

        contentView = glassView
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public func updateCaption(role: String, text: String, anchorFrame: NSRect) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if role.lowercased() == "user" {
            roleDot.layer?.backgroundColor = NSColor(calibratedRed: 0.35, green: 0.78, blue: 0.98, alpha: 1.0).cgColor
            captionLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        } else {
            roleDot.layer?.backgroundColor = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0).cgColor
            captionLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        }
        captionLabel.stringValue = trimmed

        let stripW: CGFloat = 348
        let stripH: CGFloat = 46
        let x = anchorFrame.midX - stripW * 0.5
        let y = anchorFrame.minY - stripH - 8
        setFrame(NSRect(x: round(x), y: round(y), width: stripW, height: stripH), display: true)

        fadeWorkItem?.cancel()
        if !isVisible || alphaValue < 0.95 {
            orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.06
                animator().alphaValue = 1.0
            }
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                self.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                self?.orderOut(nil)
            })
        }
        fadeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: work)
    }

    public func hideImmediately() {
        fadeWorkItem?.cancel()
        fadeWorkItem = nil
        alphaValue = 0.0
        orderOut(nil)
        captionLabel.stringValue = ""
    }
}
