import AppKit
import Foundation
import HeyDiveCore

public struct OverlayStroke {
    public var points: [CGPoint]
    public let color: NSColor
    public let lineWidth: CGFloat
    public let isHighlighter: Bool

    public init(points: [CGPoint], color: NSColor, lineWidth: CGFloat, isHighlighter: Bool) {
        self.points = points
        self.color = color
        self.lineWidth = lineWidth
        self.isHighlighter = isHighlighter
    }
}

public enum OverlayShapeKind {
    case box(rect: CGRect, filled: Bool)
    case line(from: CGPoint, to: CGPoint, arrowHead: Bool)
    case arc(center: CGPoint, radius: CGFloat, startDegrees: CGFloat, endDegrees: CGFloat)
    case polyline(points: [CGPoint], closed: Bool)
    case ripple(center: CGPoint, radius: CGFloat)
}

public struct OverlayShape {
    public let kind: OverlayShapeKind
    public let color: NSColor
    public let lineWidth: CGFloat
    public let createdAt: TimeInterval

    public init(kind: OverlayShapeKind, color: NSColor, lineWidth: CGFloat, createdAt: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.kind = kind
        self.color = color
        self.lineWidth = lineWidth
        self.createdAt = createdAt
    }
}

public struct OverlayTextCard {
    public let anchorKey: String
    public let point: CGPoint
    public var text: String
    public let color: NSColor
    public let fontSize: CGFloat
}

public final class AnnotationCanvasView: NSView {
    public var bgStrokes: [OverlayStroke] = []
    public var penStrokes: [OverlayStroke] = []
    public var shapes: [OverlayShape] = []
    public var cards: [OverlayTextCard] = []

    public override var isFlipped: Bool { true }

    public func clearAll() {
        bgStrokes.removeAll()
        penStrokes.removeAll()
        shapes.removeAll()
        cards.removeAll()
        needsDisplay = true
    }

    public func addShape(_ shape: OverlayShape) {
        if shapes.count >= 64 { shapes.removeFirst() }
        shapes.append(shape)
        needsDisplay = true
    }

    public func showClickRipple(at point: CGPoint, color: NSColor = NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.98, alpha: 0.85)) {
        addShape(OverlayShape(kind: .ripple(center: point, radius: 18), color: color, lineWidth: 2.2))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            guard let self = self else { return }
            let cutoff = ProcessInfo.processInfo.systemUptime - 0.5
            self.shapes.removeAll {
                if case .ripple = $0.kind { return $0.createdAt <= cutoff }
                return false
            }
            self.needsDisplay = true
        }
    }

    public func upsertCard(point: CGPoint, text: String, color: NSColor, fontSize: CGFloat, append: Bool) {
        let key = "\(Int((point.x / 12.0).rounded())):\(Int((point.y / 12.0).rounded()))"
        if append, !cards.isEmpty {
            if let idx = cards.lastIndex(where: { $0.anchorKey == key }) {
                cards[idx].text += text
            } else {
                cards[cards.count - 1].text += text
            }
            needsDisplay = true
            return
        }
        if let idx = cards.firstIndex(where: { $0.anchorKey == key }) {
            cards[idx] = OverlayTextCard(anchorKey: key, point: point, text: text, color: color, fontSize: fontSize)
        } else {
            if cards.count >= 8 { cards.removeFirst() }
            cards.append(OverlayTextCard(anchorKey: key, point: point, text: text, color: color, fontSize: fontSize))
        }
        needsDisplay = true
    }

    public func erase(near pts: [CGPoint], radius: CGFloat) {
        let r = max(24.0, radius)
        let r2 = r * r
        let hits: ([CGPoint]) -> Bool = { strokePts in
            strokePts.contains { sp in
                pts.contains { ep in
                    let dx = sp.x - ep.x
                    let dy = sp.y - ep.y
                    return dx * dx + dy * dy <= r2
                }
            }
        }
        bgStrokes.removeAll { hits($0.points) }
        penStrokes.removeAll { hits($0.points) }
        cards.removeAll { card in
            pts.contains { ep in
                let dx = card.point.x - ep.x
                let dy = card.point.y - ep.y
                return dx * dx + dy * dy <= max(r2, 84 * 84)
            }
        }
        needsDisplay = true
    }

    private func smoothedPath(for pts: [CGPoint], lineWidth: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = lineWidth
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count == 1 {
            path.line(to: CGPoint(x: first.x + 0.5, y: first.y + 0.5))
            return path
        }
        if pts.count == 2 {
            path.line(to: pts[1])
            return path
        }
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5)
            path.curve(to: mid, controlPoint1: pts[i], controlPoint2: pts[i])
        }
        if let last = pts.last {
            path.line(to: last)
        }
        return path
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()

        // 1. Translucent highlighter backing strokes
        for s in bgStrokes where !s.points.isEmpty {
            let path = smoothedPath(for: s.points, lineWidth: s.lineWidth)
            s.color.withAlphaComponent(min(0.38, s.color.alphaComponent)).setStroke()
            path.stroke()
        }

        // 2. Geometric primitives (box, fill, line, arc, polyline, click ripple)
        for sh in shapes {
            let path = NSBezierPath()
            path.lineWidth = sh.lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            switch sh.kind {
            case let .box(rect, filled):
                let bp = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
                bp.lineWidth = sh.lineWidth
                if filled {
                    sh.color.withAlphaComponent(0.22).setFill()
                    bp.fill()
                }
                NSColor.black.withAlphaComponent(0.35).setStroke()
                let halo = bp.copy() as! NSBezierPath
                halo.lineWidth = sh.lineWidth + 2.2
                halo.stroke()
                sh.color.setStroke()
                bp.stroke()
            case let .line(from, to, arrowHead):
                path.move(to: from)
                path.line(to: to)
                if arrowHead {
                    let angle = atan2(to.y - from.y, to.x - from.x)
                    let len: CGFloat = max(10, sh.lineWidth * 3.0)
                    let p1 = CGPoint(x: to.x - len * cos(angle - .pi / 6), y: to.y - len * sin(angle - .pi / 6))
                    let p2 = CGPoint(x: to.x - len * cos(angle + .pi / 6), y: to.y - len * sin(angle + .pi / 6))
                    path.move(to: to)
                    path.line(to: p1)
                    path.move(to: to)
                    path.line(to: p2)
                }
                NSColor.black.withAlphaComponent(0.35).setStroke()
                let halo = path.copy() as! NSBezierPath
                halo.lineWidth = sh.lineWidth + 2.2
                halo.stroke()
                sh.color.setStroke()
                path.stroke()
            case let .arc(center, radius, startDeg, endDeg):
                path.appendArc(withCenter: center, radius: radius, startAngle: startDeg, endAngle: endDeg, clockwise: false)
                sh.color.setStroke()
                path.stroke()
            case let .polyline(pts, closed):
                guard let first = pts.first else { continue }
                path.move(to: first)
                for p in pts.dropFirst() { path.line(to: p) }
                if closed { path.close() }
                sh.color.setStroke()
                path.stroke()
            case let .ripple(center, radius):
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                let ring = NSBezierPath(ovalIn: rect)
                ring.lineWidth = sh.lineWidth
                sh.color.setStroke()
                ring.stroke()
            }
        }

        // 3. Freehand pen strokes with contrast halo
        for s in penStrokes where !s.points.isEmpty {
            let path = smoothedPath(for: s.points, lineWidth: s.lineWidth)
            NSColor.black.withAlphaComponent(0.38).setStroke()
            let halo = path.copy() as! NSBezierPath
            halo.lineWidth = s.lineWidth + 2.8
            halo.stroke()
            s.color.setStroke()
            path.stroke()
        }

        // 4. Frosted floating callout cards
        for c in cards {
            let clampedSize = max(14, min(32, c.fontSize * 0.92))
            let font = NSFont.systemFont(ofSize: clampedSize, weight: .semibold)
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byWordWrapping
            para.lineSpacing = 3
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white,
                .paragraphStyle: para
            ]
            let maxW: CGFloat = min(500, max(260, bounds.width * 0.36))
            let bound = (c.text as NSString).boundingRect(
                with: NSSize(width: maxW, height: 720),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            let padX: CGFloat = 15
            let padY: CGFloat = 10
            let w = ceil(bound.width) + padX * 2
            let h = ceil(bound.height) + padY * 2
            let x = max(14, min(bounds.width - w - 14, c.point.x))
            let y = max(38, min(bounds.height - h - 14, c.point.y))
            let cardRect = NSRect(x: x, y: y, width: w, height: h)

            let shadowPath = NSBezierPath(roundedRect: cardRect.offsetBy(dx: 0, dy: 3), xRadius: 14, yRadius: 14)
            NSColor.black.withAlphaComponent(0.32).setFill()
            shadowPath.fill()

            let bg = NSBezierPath(roundedRect: cardRect, xRadius: 14, yRadius: 14)
            NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.92).setFill()
            bg.fill()

            c.color.withAlphaComponent(0.92).setStroke()
            bg.lineWidth = 1.8
            bg.stroke()

            let textRect = NSRect(x: x + padX, y: y + padY, width: ceil(bound.width) + 2, height: ceil(bound.height) + 2)
            (c.text as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
        }

        ctx.restoreGState()
    }

    public static func parseColor(_ raw: String?) -> NSColor {
        let s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("#") {
            let hex = String(s.dropFirst())
            if hex.count == 6 || hex.count == 8, let val = UInt64(hex, radix: 16) {
                if hex.count == 6 {
                    return NSColor(
                        calibratedRed: CGFloat((val >> 16) & 0xFF) / 255.0,
                        green: CGFloat((val >> 8) & 0xFF) / 255.0,
                        blue: CGFloat(val & 0xFF) / 255.0,
                        alpha: 1.0
                    )
                }
                return NSColor(
                    calibratedRed: CGFloat((val >> 24) & 0xFF) / 255.0,
                    green: CGFloat((val >> 16) & 0xFF) / 255.0,
                    blue: CGFloat((val >> 8) & 0xFF) / 255.0,
                    alpha: CGFloat(val & 0xFF) / 255.0
                )
            }
        }
        switch s {
        case "red": return NSColor(calibratedRed: 0.98, green: 0.30, blue: 0.28, alpha: 1)
        case "orange": return NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.14, alpha: 1)
        case "yellow": return NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.16, alpha: 1)
        case "green": return NSColor(calibratedRed: 0.22, green: 0.84, blue: 0.40, alpha: 1)
        case "cyan": return NSColor(calibratedRed: 0.18, green: 0.86, blue: 0.96, alpha: 1)
        case "blue": return NSColor(calibratedRed: 0.24, green: 0.58, blue: 1.0, alpha: 1)
        case "purple", "magenta": return NSColor(calibratedRed: 0.76, green: 0.42, blue: 1.0, alpha: 1)
        case "pink": return NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.68, alpha: 1)
        case "white", "primary": return NSColor.white
        case "gray", "grey", "secondary": return NSColor(calibratedWhite: 0.72, alpha: 1)
        case "black": return NSColor(calibratedWhite: 0.12, alpha: 1)
        default: return NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.98, alpha: 1)
        }
    }
}

public final class ClickThroughOverlayPanel: NSPanel {
    public let canvas: AnnotationCanvasView

    /// - Parameter excludeFromCapture: When `true` (default), hides the overlay from `ScreenCaptureKit` so annotations never feed back recursively into the outbound video stream.
    public init(screen: NSScreen, excludeFromCapture: Bool = true) {
        let frame = screen.frame
        canvas = AnnotationCanvasView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.hidesOnDeactivate = false
        self.isFloatingPanel = true
        self.level = .screenSaver
        self.sharingType = excludeFromCapture ? .none : .readOnly
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.contentView = canvas
    }
}
