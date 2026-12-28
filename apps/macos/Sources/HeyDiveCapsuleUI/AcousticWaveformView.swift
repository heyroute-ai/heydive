import AppKit
import QuartzCore

/// 4-bar rounded glowing acoustic waveform displayed on the left side of the capsule during active calls.
public final class AcousticWaveformView: NSView {
    private let barCount = 4
    private var barLayers: [CALayer] = []
    private var currentHeights: [CGFloat] = [0.22, 0.35, 0.28, 0.18]
    private var targetLevel: CGFloat = 0.08
    private var phase: Double = 0
    private var animationTimer: Timer?
    private var accentColor: NSColor = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1.0)
    private var isActive = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setupBars()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupBars() {
        barLayers.forEach { $0.removeFromSuperlayer() }
        barLayers.removeAll()
        for _ in 0..<barCount {
            let bar = CALayer()
            bar.backgroundColor = accentColor.cgColor
            bar.cornerRadius = 1.5
            bar.shadowColor = accentColor.cgColor
            bar.shadowOpacity = 0.45
            bar.shadowRadius = 3
            bar.shadowOffset = .zero
            layer?.addSublayer(bar)
            barLayers.append(bar)
        }
        layoutBars()
    }

    public override func layout() {
        super.layout()
        layoutBars()
    }

    private func layoutBars() {
        let width = bounds.width
        let height = bounds.height
        let barW: CGFloat = 3.0
        let gap: CGFloat = 3.0
        let totalW = CGFloat(barCount) * barW + CGFloat(barCount - 1) * gap
        let startX = max(0, (width - totalW) * 0.5)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, bar) in barLayers.enumerated() {
            let frac = max(0.18, min(1.0, currentHeights[idx]))
            let barH = max(4.0, (height - 2.0) * frac)
            let x = startX + CGFloat(idx) * (barW + gap)
            let y = (height - barH) * 0.5
            bar.frame = NSRect(x: x, y: y, width: barW, height: barH)
            bar.cornerRadius = barW * 0.5
        }
        CATransaction.commit()
    }

    public func setAccentColor(_ color: NSColor) {
        accentColor = color
        for bar in barLayers {
            bar.backgroundColor = color.cgColor
            bar.shadowColor = color.cgColor
        }
    }

    public func setLevel(_ level: Float) {
        let clamped = CGFloat(max(0.0, min(1.0, level)))
        targetLevel = max(0.10, clamped)
    }

    public func startAnimating() {
        guard !isActive else { return }
        isActive = true
        animationTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    public func stopAnimating() {
        isActive = false
        animationTimer?.invalidate()
        animationTimer = nil
        targetLevel = 0.08
        currentHeights = [0.22, 0.30, 0.24, 0.18]
        layoutBars()
    }

    private func tick() {
        phase += 0.22
        let multipliers: [CGFloat] = [0.72, 1.0, 0.88, 0.62]
        let offsets: [Double] = [0.0, 1.3, 2.5, 3.8]
        for i in 0..<barCount {
            let wave = CGFloat((sin(phase + offsets[i]) + 1.0) * 0.5)
            let ambient = 0.18 + 0.16 * wave
            let driven = min(1.0, ambient + targetLevel * multipliers[i] * (0.65 + 0.35 * wave))
            currentHeights[i] = currentHeights[i] * 0.62 + driven * 0.38
        }
        // Smooth decay toward ambient floor when no fresh samples arrive.
        targetLevel = max(0.08, targetLevel * 0.88)
        layoutBars()
    }

    deinit {
        animationTimer?.invalidate()
    }
}
