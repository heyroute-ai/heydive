import AppKit
import Foundation
import HeyDiveCore

public struct OverlayStroke {
    public var points: [CGPoint]
    public let color: NSColor
    public let lineWidth: CGFloat
    public let isHighlighter: Bool
    public let createdAt: TimeInterval
    public let drawDuration: TimeInterval
    public var expiresAt: TimeInterval

    public init(
        points: [CGPoint],
        color: NSColor,
        lineWidth: CGFloat,
        isHighlighter: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.points = points
        self.color = color
        self.lineWidth = lineWidth
        self.isHighlighter = isHighlighter
        self.createdAt = now
        self.drawDuration = min(0.36, max(0.16, Double(points.count) * 0.011))
        self.expiresAt = now + 6.8
    }
}

public enum OverlayShapeKind {
    case box(rect: CGRect, filled: Bool)
    case line(from: CGPoint, to: CGPoint, arrowHead: Bool)
    case arc(center: CGPoint, radius: CGFloat, startDegrees: CGFloat, endDegrees: CGFloat)
    case polyline(points: [CGPoint], closed: Bool)
    case ripple(center: CGPoint, maxRadius: CGFloat)
}

public struct OverlayShape {
    public let kind: OverlayShapeKind
    public let color: NSColor
    public let lineWidth: CGFloat
    public let createdAt: TimeInterval
    public let drawDuration: TimeInterval
    public var expiresAt: TimeInterval

    public init(
        kind: OverlayShapeKind,
        color: NSColor,
        lineWidth: CGFloat,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.kind = kind
        self.color = color
        self.lineWidth = lineWidth
        self.createdAt = now
        switch kind {
        case .ripple:
            self.drawDuration = 0.56
            self.expiresAt = now + 0.56
        case .box:
            self.drawDuration = 0.22
            self.expiresAt = now + 6.8
        case .line, .arc, .polyline:
            self.drawDuration = 0.26
            self.expiresAt = now + 6.8
        }
    }

    public var isRipple: Bool {
        if case .ripple = kind { return true }
        return false
    }
}

public struct OverlayTextCard {
    public let id: UUID
    public var point: CGPoint
    public var text: String
    public var color: NSColor
    public var fontSize: CGFloat
    public let createdAt: TimeInterval
    public var updatedAt: TimeInterval
    public var expiresAt: TimeInterval
    public var isAcceleratingOut: Bool

    public static func readingTTL(for text: String) -> TimeInterval {
        let count = Double(text.count)
        return max(5.2, min(9.5, 3.6 + count * 0.13))
    }
}

public final class AnnotationCanvasView: NSView {
    public var bgStrokes: [OverlayStroke] = []
    public var penStrokes: [OverlayStroke] = []
    public var shapes: [OverlayShape] = []
    public var cards: [OverlayTextCard] = []

    private var animTimer: Timer?
    private var lastAnnotationMutationAt: TimeInterval = 0

    private let strokeFadeDuration: TimeInterval = 0.85
    private let cardFadeDuration: TimeInterval = 0.55
    private let newTurnGapThreshold: TimeInterval = 2.4
    private let maxActiveCards: Int = 2

    public override var isFlipped: Bool { true }

    deinit {
        animTimer?.invalidate()
    }

    public func clearAll() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !bgStrokes.isEmpty || !penStrokes.isEmpty || !shapes.isEmpty || !cards.isEmpty else {
            return
        }
        // Smooth rapid fade-out (0.22s) instead of jarring instant disappearance
        let rapid = now + 0.22
        for i in bgStrokes.indices { bgStrokes[i].expiresAt = min(bgStrokes[i].expiresAt, rapid) }
        for i in penStrokes.indices { penStrokes[i].expiresAt = min(penStrokes[i].expiresAt, rapid) }
        for i in shapes.indices where !shapes[i].isRipple { shapes[i].expiresAt = min(shapes[i].expiresAt, rapid) }
        for i in cards.indices {
            cards[i].expiresAt = min(cards[i].expiresAt, rapid)
            cards[i].isAcceleratingOut = true
        }
        ensureAnimationLoop()
        needsDisplay = true
    }

    public func clearImmediately() {
        bgStrokes.removeAll()
        penStrokes.removeAll()
        shapes.removeAll()
        cards.removeAll()
        stopAnimationLoop()
        needsDisplay = true
    }

    /// Smoothly retires stale annotations when the desktop UI underneath changes (click, scroll, shortcut, app launch).
    public func fadeOutForDesktopAction() {
        let now = ProcessInfo.processInfo.systemUptime
        let cutoffAge: TimeInterval = 0.35
        let fadeTarget = now + 0.50
        var touched = false

        for i in bgStrokes.indices where now - bgStrokes[i].createdAt > cutoffAge && bgStrokes[i].expiresAt > fadeTarget {
            bgStrokes[i].expiresAt = fadeTarget
            touched = true
        }
        for i in penStrokes.indices where now - penStrokes[i].createdAt > cutoffAge && penStrokes[i].expiresAt > fadeTarget {
            penStrokes[i].expiresAt = fadeTarget
            touched = true
        }
        for i in shapes.indices where !shapes[i].isRipple && now - shapes[i].createdAt > cutoffAge && shapes[i].expiresAt > fadeTarget {
            shapes[i].expiresAt = fadeTarget
            touched = true
        }
        for i in cards.indices where now - cards[i].updatedAt > cutoffAge && cards[i].expiresAt > fadeTarget {
            cards[i].expiresAt = fadeTarget
            cards[i].isAcceleratingOut = true
            touched = true
        }
        if touched {
            ensureAnimationLoop()
            needsDisplay = true
        }
    }

    private func beginDrawingTurn(now: TimeInterval) {
        if lastAnnotationMutationAt > 0 && (now - lastAnnotationMutationAt) > newTurnGapThreshold {
            // New visual guidance turn: gracefully fade out previous turn's ink & text so screen never piles up
            let retireAt = now + 0.48
            for i in bgStrokes.indices { bgStrokes[i].expiresAt = min(bgStrokes[i].expiresAt, retireAt) }
            for i in penStrokes.indices { penStrokes[i].expiresAt = min(penStrokes[i].expiresAt, retireAt) }
            for i in shapes.indices where !shapes[i].isRipple { shapes[i].expiresAt = min(shapes[i].expiresAt, retireAt) }
            for i in cards.indices {
                cards[i].expiresAt = min(cards[i].expiresAt, retireAt)
                cards[i].isAcceleratingOut = true
            }
        }
        lastAnnotationMutationAt = now
    }

    public func addStroke(_ stroke: OverlayStroke) {
        let now = stroke.createdAt
        beginDrawingTurn(now: now)
        if stroke.isHighlighter {
            if bgStrokes.count >= 32 { bgStrokes.removeFirst() }
            bgStrokes.append(stroke)
        } else {
            if penStrokes.count >= 48 { penStrokes.removeFirst() }
            penStrokes.append(stroke)
        }
        ensureAnimationLoop()
        needsDisplay = true
    }

    public func addShape(_ shape: OverlayShape) {
        let now = shape.createdAt
        if !shape.isRipple {
            beginDrawingTurn(now: now)
        }
        if shapes.count >= 48 { shapes.removeFirst() }
        shapes.append(shape)
        ensureAnimationLoop()
        needsDisplay = true
    }

    public func showClickRipple(at point: CGPoint, color: NSColor = NSColor(calibratedRed: 0.22, green: 0.82, blue: 0.98, alpha: 0.95)) {
        addShape(OverlayShape(kind: .ripple(center: point, maxRadius: 30), color: color, lineWidth: 2.4))
    }

    public func upsertCard(point: CGPoint, text: String, color: NSColor, fontSize: CGFloat, append: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        beginDrawingTurn(now: now)

        if append {
            if let idx = cards.lastIndex(where: { !$0.isAcceleratingOut && $0.expiresAt > now }) {
                cards[idx].text += text
                cards[idx].updatedAt = now
                cards[idx].expiresAt = now + OverlayTextCard.readingTTL(for: cards[idx].text)
                ensureAnimationLoop()
                needsDisplay = true
                return
            }
        }

        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return }

        // Deduplicate or morph nearby active card (within 165pt or identical text) so labels never stack on top of each other
        if let nearIdx = cards.lastIndex(where: { card in
            guard !card.isAcceleratingOut && card.expiresAt > now + 0.3 else { return false }
            if card.text == cleanText { return true }
            let dx = card.point.x - point.x
            let dy = card.point.y - point.y
            return (dx * dx + dy * dy) <= (165.0 * 165.0)
        }) {
            cards[nearIdx].point = point
            cards[nearIdx].text = cleanText
            cards[nearIdx].color = color
            cards[nearIdx].fontSize = fontSize
            cards[nearIdx].updatedAt = now
            cards[nearIdx].expiresAt = now + OverlayTextCard.readingTTL(for: cleanText)
            ensureAnimationLoop()
            needsDisplay = true
            return
        }

        // Enforce strict cap on simultaneous live cards (retire oldest smoothly when > maxActiveCards - 1)
        let activeIndices = cards.indices.filter { !cards[$0].isAcceleratingOut && cards[$0].expiresAt > now + 0.45 }
        if activeIndices.count >= maxActiveCards {
            let overflowCount = activeIndices.count - maxActiveCards + 1
            for idx in activeIndices.prefix(overflowCount) {
                cards[idx].expiresAt = min(cards[idx].expiresAt, now + 0.38)
                cards[idx].isAcceleratingOut = true
            }
        }

        let card = OverlayTextCard(
            id: UUID(),
            point: point,
            text: cleanText,
            color: color,
            fontSize: fontSize,
            createdAt: now,
            updatedAt: now,
            expiresAt: now + OverlayTextCard.readingTTL(for: cleanText),
            isAcceleratingOut: false
        )
        cards.append(card)
        ensureAnimationLoop()
        needsDisplay = true
    }

    public func erase(near pts: [CGPoint], radius: CGFloat) {
        let now = ProcessInfo.processInfo.systemUptime
        let r = max(28.0, radius)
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
        let fadeOut = now + 0.20
        for i in bgStrokes.indices where hits(bgStrokes[i].points) {
            bgStrokes[i].expiresAt = min(bgStrokes[i].expiresAt, fadeOut)
        }
        for i in penStrokes.indices where hits(penStrokes[i].points) {
            penStrokes[i].expiresAt = min(penStrokes[i].expiresAt, fadeOut)
        }
        for i in cards.indices {
            let c = cards[i]
            let hit = pts.contains { ep in
                let dx = c.point.x - ep.x
                let dy = c.point.y - ep.y
                return dx * dx + dy * dy <= max(r2, 110 * 110)
            }
            if hit {
                cards[i].expiresAt = min(cards[i].expiresAt, fadeOut)
                cards[i].isAcceleratingOut = true
            }
        }
        ensureAnimationLoop()
        needsDisplay = true
    }

    // MARK: - 60fps On-Demand Display Loop (Zero Idle CPU)

    private func ensureAnimationLoop() {
        guard animTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tickAnimation()
        }
        RunLoop.main.add(timer, forMode: .common)
        animTimer = timer
    }

    private func stopAnimationLoop() {
        animTimer?.invalidate()
        animTimer = nil
    }

    private func tickAnimation() {
        let now = ProcessInfo.processInfo.systemUptime
        bgStrokes.removeAll { now >= $0.expiresAt }
        penStrokes.removeAll { now >= $0.expiresAt }
        shapes.removeAll { now >= $0.expiresAt }
        cards.removeAll { now >= $0.expiresAt }

        needsDisplay = true

        if bgStrokes.isEmpty && penStrokes.isEmpty && shapes.isEmpty && cards.isEmpty {
            stopAnimationLoop()
        }
    }

    // MARK: - Easing & Geometry Helpers

    private func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let c = max(0, min(1, t))
        let inv = 1 - c
        return 1 - inv * inv * inv
    }

    private func easeOutBack(_ t: CGFloat) -> CGFloat {
        let c = max(0, min(1, t))
        let c1: CGFloat = 1.45
        let c3 = c1 + 1
        return 1 + c3 * pow(c - 1, 3) + c1 * pow(c - 1, 2)
    }

    private func fadeAlpha(now: TimeInterval, createdAt: TimeInterval, fadeIn: TimeInterval, expiresAt: TimeInterval, fadeOut: TimeInterval) -> CGFloat {
        let inFactor: CGFloat = fadeIn > 0 ? min(1.0, CGFloat((now - createdAt) / fadeIn)) : 1.0
        let remaining = expiresAt - now
        if remaining <= 0 { return 0 }
        let outFactor: CGFloat = remaining < fadeOut ? CGFloat(remaining / fadeOut) : 1.0
        return max(0, min(1, inFactor * (outFactor * outFactor * (3 - 2 * outFactor))))
    }

    private func progressivePoints(_ pts: [CGPoint], progress: CGFloat) -> [CGPoint] {
        guard pts.count >= 2 else { return pts }
        if progress >= 0.999 { return pts }
        var segLengths: [CGFloat] = []
        var totalLen: CGFloat = 0
        for i in 0..<(pts.count - 1) {
            let len = hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y)
            segLengths.append(len)
            totalLen += len
        }
        if totalLen < 0.5 { return pts }
        let targetLen = totalLen * max(0.02, progress)
        var out: [CGPoint] = [pts[0]]
        var acc: CGFloat = 0
        for i in 0..<segLengths.count {
            let seg = segLengths[i]
            if acc + seg <= targetLen {
                out.append(pts[i + 1])
                acc += seg
            } else {
                let frac = seg > 0.001 ? (targetLen - acc) / seg : 0
                let interp = CGPoint(
                    x: pts[i].x + (pts[i + 1].x - pts[i].x) * frac,
                    y: pts[i].y + (pts[i + 1].y - pts[i].y) * frac
                )
                out.append(interp)
                break
            }
        }
        return out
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

    private static func calloutFont(size: CGFloat, weight: NSFont.Weight = .medium) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: size) {
            return rounded
        }
        return base
    }

    // MARK: - Rendering

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = ProcessInfo.processInfo.systemUptime
        ctx.saveGState()

        // 1. Progressive translucent highlighter backing strokes
        for s in bgStrokes where !s.points.isEmpty {
            let alpha = fadeAlpha(now: now, createdAt: s.createdAt, fadeIn: 0.08, expiresAt: s.expiresAt, fadeOut: strokeFadeDuration)
            guard alpha > 0.005 else { continue }
            let rawP = CGFloat((now - s.createdAt) / max(0.01, s.drawDuration))
            let pts = progressivePoints(s.points, progress: easeOutCubic(rawP))
            let path = smoothedPath(for: pts, lineWidth: s.lineWidth)
            s.color.withAlphaComponent(min(0.34, s.color.alphaComponent) * alpha).setStroke()
            path.stroke()
        }

        // 2. Animated geometric primitives (box, fill, line/arrow, arc, polyline, dual-ring ripple)
        for sh in shapes {
            switch sh.kind {
            case let .ripple(center, maxRadius):
                let p = max(0, min(1, CGFloat((now - sh.createdAt) / max(0.01, sh.drawDuration))))
                let eased = easeOutCubic(p)
                let fade = 1 - p

                // Outer expanding wave
                let r1 = 6 + (maxRadius - 6) * eased
                let ring1 = NSBezierPath(ovalIn: CGRect(x: center.x - r1, y: center.y - r1, width: r1 * 2, height: r1 * 2))
                ring1.lineWidth = max(1.0, sh.lineWidth * (1 - p * 0.55))
                sh.color.withAlphaComponent(0.88 * fade).setStroke()
                ring1.stroke()

                // Secondary inner harmonic wave
                if p > 0.12 {
                    let p2 = easeOutCubic((p - 0.12) / 0.88)
                    let r2 = 4 + (maxRadius * 0.65) * p2
                    let ring2 = NSBezierPath(ovalIn: CGRect(x: center.x - r2, y: center.y - r2, width: r2 * 2, height: r2 * 2))
                    ring2.lineWidth = 1.4
                    sh.color.withAlphaComponent(0.50 * fade).setStroke()
                    ring2.stroke()
                }

                // Center tap spark
                if p < 0.45 {
                    let dotAlpha = (1 - p / 0.45) * 0.85
                    let dot = NSBezierPath(ovalIn: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7))
                    NSColor.white.withAlphaComponent(dotAlpha).setFill()
                    dot.fill()
                }

            case let .box(rect, filled):
                let alpha = fadeAlpha(now: now, createdAt: sh.createdAt, fadeIn: 0.12, expiresAt: sh.expiresAt, fadeOut: strokeFadeDuration)
                guard alpha > 0.005 else { continue }
                let p = easeOutBack(CGFloat((now - sh.createdAt) / max(0.01, sh.drawDuration)))
                let scale = 0.94 + 0.06 * p
                let cx = rect.midX
                let cy = rect.midY
                let sw = rect.width * scale
                let shH = rect.height * scale
                let animRect = CGRect(x: cx - sw * 0.5, y: cy - shH * 0.5, width: sw, height: shH)

                let radius = min(10, min(animRect.width, animRect.height) * 0.18)
                let bp = NSBezierPath(roundedRect: animRect, xRadius: max(4, radius), yRadius: max(4, radius))
                bp.lineWidth = sh.lineWidth

                ctx.saveGState()
                if filled {
                    sh.color.withAlphaComponent(0.16 * alpha).setFill()
                    bp.fill()
                }
                ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: sh.color.withAlphaComponent(0.42 * alpha).cgColor)
                NSColor.black.withAlphaComponent(0.28 * alpha).setStroke()
                let halo = bp.copy() as! NSBezierPath
                halo.lineWidth = sh.lineWidth + 1.8
                halo.stroke()
                sh.color.withAlphaComponent(0.95 * alpha).setStroke()
                bp.stroke()
                ctx.restoreGState()

            case let .line(from, to, arrowHead):
                let alpha = fadeAlpha(now: now, createdAt: sh.createdAt, fadeIn: 0.08, expiresAt: sh.expiresAt, fadeOut: strokeFadeDuration)
                guard alpha > 0.005 else { continue }
                let p = easeOutCubic(CGFloat((now - sh.createdAt) / max(0.01, sh.drawDuration)))
                let tip = CGPoint(x: from.x + (to.x - from.x) * p, y: from.y + (to.y - from.y) * p)

                let shaft = NSBezierPath()
                shaft.lineCapStyle = .round
                shaft.lineJoinStyle = .round
                shaft.lineWidth = sh.lineWidth
                shaft.move(to: from)
                shaft.line(to: tip)

                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.35 * alpha).cgColor)
                NSColor.black.withAlphaComponent(0.26 * alpha).setStroke()
                let halo = shaft.copy() as! NSBezierPath
                halo.lineWidth = sh.lineWidth + 1.8
                halo.stroke()
                sh.color.withAlphaComponent(0.96 * alpha).setStroke()
                shaft.stroke()

                if arrowHead && hypot(tip.x - from.x, tip.y - from.y) > 6 {
                    let angle = atan2(to.y - from.y, to.x - from.x)
                    let len: CGFloat = max(11, sh.lineWidth * 3.1)
                    let spread: CGFloat = .pi / 6.4
                    let p1 = CGPoint(x: tip.x - len * cos(angle - spread), y: tip.y - len * sin(angle - spread))
                    let p2 = CGPoint(x: tip.x - len * cos(angle + spread), y: tip.y - len * sin(angle + spread))
                    let head = NSBezierPath()
                    head.lineCapStyle = .round
                    head.lineJoinStyle = .round
                    head.lineWidth = sh.lineWidth
                    head.move(to: p1)
                    head.line(to: tip)
                    head.line(to: p2)
                    sh.color.withAlphaComponent(0.98 * alpha).setStroke()
                    head.stroke()
                }
                ctx.restoreGState()

            case let .arc(center, radius, startDeg, endDeg):
                let alpha = fadeAlpha(now: now, createdAt: sh.createdAt, fadeIn: 0.08, expiresAt: sh.expiresAt, fadeOut: strokeFadeDuration)
                guard alpha > 0.005 else { continue }
                let p = easeOutCubic(CGFloat((now - sh.createdAt) / max(0.01, sh.drawDuration)))
                let curEnd = startDeg + (endDeg - startDeg) * p
                let arcPath = NSBezierPath()
                arcPath.lineCapStyle = .round
                arcPath.lineWidth = sh.lineWidth
                arcPath.appendArc(withCenter: center, radius: radius, startAngle: startDeg, endAngle: curEnd, clockwise: false)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: sh.color.withAlphaComponent(0.40 * alpha).cgColor)
                sh.color.withAlphaComponent(0.95 * alpha).setStroke()
                arcPath.stroke()
                ctx.restoreGState()

            case let .polyline(pts, closed):
                let alpha = fadeAlpha(now: now, createdAt: sh.createdAt, fadeIn: 0.08, expiresAt: sh.expiresAt, fadeOut: strokeFadeDuration)
                guard alpha > 0.005 else { continue }
                let p = easeOutCubic(CGFloat((now - sh.createdAt) / max(0.01, sh.drawDuration)))
                let animPts = progressivePoints(pts, progress: p)
                guard let first = animPts.first else { continue }
                let path = NSBezierPath()
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = sh.lineWidth
                path.move(to: first)
                for pt in animPts.dropFirst() { path.line(to: pt) }
                if closed && p >= 0.98 { path.close() }
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.32 * alpha).cgColor)
                sh.color.withAlphaComponent(0.95 * alpha).setStroke()
                path.stroke()
                ctx.restoreGState()
            }
        }

        // 3. Progressive freehand pen strokes with soft ambient glow + contrast halo
        for s in penStrokes where !s.points.isEmpty {
            let alpha = fadeAlpha(now: now, createdAt: s.createdAt, fadeIn: 0.06, expiresAt: s.expiresAt, fadeOut: strokeFadeDuration)
            guard alpha > 0.005 else { continue }
            let rawP = CGFloat((now - s.createdAt) / max(0.01, s.drawDuration))
            let pts = progressivePoints(s.points, progress: easeOutCubic(rawP))
            let path = smoothedPath(for: pts, lineWidth: s.lineWidth)

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 7, color: s.color.withAlphaComponent(0.38 * alpha).cgColor)
            NSColor.black.withAlphaComponent(0.28 * alpha).setStroke()
            let halo = path.copy() as! NSBezierPath
            halo.lineWidth = s.lineWidth + 2.0
            halo.stroke()
            s.color.withAlphaComponent(0.96 * alpha).setStroke()
            path.stroke()
            ctx.restoreGState()
        }

        // 4. Non-overlapping frosted glass callout cards with rounded SF Pro / PingFang typography & spring motion
        var placedRects: [NSRect] = []
        for c in cards {
            let inDur: TimeInterval = 0.24
            let alpha = fadeAlpha(now: now, createdAt: c.createdAt, fadeIn: 0.16, expiresAt: c.expiresAt, fadeOut: cardFadeDuration)
            guard alpha > 0.01 else { continue }

            let enterT = min(1.0, CGFloat((now - c.createdAt) / inDur))
            let spring = easeOutBack(enterT)
            let rem = c.expiresAt - now
            let exitDrift: CGFloat = rem < cardFadeDuration ? -CGFloat(1.0 - rem / cardFadeDuration) * 6.0 : 0.0
            let enterOffset: CGFloat = (1.0 - easeOutCubic(enterT)) * 8.0
            let scale: CGFloat = 0.95 + 0.05 * min(1.05, spring)

            // Refined readable typography (13.5–16.5pt rounded medium, never oversized billboards)
            let fontPt = max(13.5, min(16.5, c.fontSize * 0.82))
            let font = Self.calloutFont(size: fontPt, weight: .medium)
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byWordWrapping
            para.lineSpacing = 4.0

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor(calibratedWhite: 0.98, alpha: alpha),
                .paragraphStyle: para,
                .kern: 0.15
            ]

            let maxW: CGFloat = min(380, max(220, bounds.width * 0.28))
            let bound = (c.text as NSString).boundingRect(
                with: NSSize(width: maxW, height: 360),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )

            let padLeft: CGFloat = 20
            let padRight: CGFloat = 14
            let padY: CGFloat = 9.5
            let w = ceil(bound.width) + padLeft + padRight
            let h = ceil(bound.height) + padY * 2

            // Safe margins: keep >= 68pt below top screen edge so callouts never collide with the top floating capsule
            let x = max(16, min(bounds.width - w - 16, c.point.x))
            var y = max(68, min(bounds.height - h - 20, c.point.y))

            // Automatic spatial collision avoidance against already-placed cards
            var candidate = NSRect(x: x, y: y, width: w, height: h)
            for existing in placedRects {
                let paddedExisting = existing.insetBy(dx: -8, dy: -8)
                if paddedExisting.intersects(candidate) {
                    let downY = existing.maxY + 10
                    let upY = existing.minY - h - 10
                    if downY + h <= bounds.height - 20 {
                        y = downY
                    } else if upY >= 68 {
                        y = upY
                    }
                    candidate = NSRect(x: x, y: y, width: w, height: h)
                }
            }
            placedRects.append(candidate)

            // Apply spring scale + vertical glide around card center
            let cx = candidate.midX
            let cy = candidate.midY + enterOffset + exitDrift
            let drawW = candidate.width * scale
            let drawH = candidate.height * scale
            let cardRect = NSRect(x: cx - drawW * 0.5, y: cy - drawH * 0.5, width: drawW, height: drawH)

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: 6),
                blur: 20,
                color: NSColor.black.withAlphaComponent(0.38 * alpha).cgColor
            )
            let bgPath = NSBezierPath(roundedRect: cardRect, xRadius: 12, yRadius: 12)
            NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 0.86 * alpha).setFill()
            bgPath.fill()
            ctx.restoreGState()

            // Subtle specular hairline border blended with accent tint
            let borderTint = c.color.blended(withFraction: 0.45, of: .white) ?? c.color
            borderTint.withAlphaComponent(0.34 * alpha).setStroke()
            bgPath.lineWidth = 1.0
            bgPath.stroke()

            // Crisp rounded left accent indicator bar
            let barH = max(12, cardRect.height - 16)
            let barRect = NSRect(x: cardRect.minX + 8.5, y: cardRect.midY - barH * 0.5, width: 3.5, height: barH)
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.75, yRadius: 1.75)
            c.color.withAlphaComponent(0.95 * alpha).setFill()
            barPath.fill()

            // Crisp text drawing
            let textRect = NSRect(
                x: cardRect.minX + padLeft * scale,
                y: cardRect.minY + padY * scale,
                width: ceil(bound.width) + 4,
                height: ceil(bound.height) + 4
            )
            (c.text as NSString).draw(
                with: textRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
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
        case "red": return NSColor(calibratedRed: 0.98, green: 0.34, blue: 0.32, alpha: 1)
        case "orange": return NSColor(calibratedRed: 1.0, green: 0.60, blue: 0.18, alpha: 1)
        case "yellow": return NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.22, alpha: 1)
        case "green": return NSColor(calibratedRed: 0.22, green: 0.86, blue: 0.48, alpha: 1)
        case "cyan": return NSColor(calibratedRed: 0.22, green: 0.84, blue: 0.98, alpha: 1)
        case "blue": return NSColor(calibratedRed: 0.30, green: 0.62, blue: 1.0, alpha: 1)
        case "purple", "magenta": return NSColor(calibratedRed: 0.76, green: 0.46, blue: 1.0, alpha: 1)
        case "pink": return NSColor(calibratedRed: 1.0, green: 0.46, blue: 0.70, alpha: 1)
        case "white", "primary": return NSColor.white
        case "gray", "grey", "secondary": return NSColor(calibratedWhite: 0.74, alpha: 1)
        case "black": return NSColor(calibratedWhite: 0.16, alpha: 1)
        default: return NSColor(calibratedRed: 0.22, green: 0.82, blue: 0.98, alpha: 1)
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
