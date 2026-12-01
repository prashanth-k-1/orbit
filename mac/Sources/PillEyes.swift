import SwiftUI
import AppKit

/// Two little eyes in the resting pill that follow the mouse pointer and blink now and then
/// (Settings › General › Status pill › Show eyes). Clicking them opens Halo's menu (the app switcher).
struct PillEyes: NSViewRepresentable {
    func makeNSView(context: Context) -> PillEyesView { PillEyesView() }
    func updateNSView(_ nsView: PillEyesView, context: Context) {}
}

final class PillEyesView: NSView {
    private var look: [CGPoint] = [.zero, .zero]          // smoothed pupil offsets
    private var blinkStart: CFTimeInterval = -1
    private var nextBlink: CFTimeInterval = CACurrentMediaTime() + 2
    private var doubleBlink = false
    private var timer: Timer?

    override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 14) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { Halo.shared.showMenu(in: self) }
    override func rightMouseDown(with event: NSEvent) { Halo.shared.showMenu(in: self) }

    /// Runs only while the pill is on screen; 30 updates a second, redrawing only when something moved.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private var eyeRadius: CGFloat { min(bounds.height / 2, bounds.width / 4) - 0.5 }
    private var pupilRadius: CGFloat { eyeRadius * 0.5 }

    private func centers() -> [CGPoint] {
        let r = eyeRadius
        return [CGPoint(x: bounds.midX - r * 0.95 - 1.5, y: bounds.midY),
                CGPoint(x: bounds.midX + r * 0.95 + 1.5, y: bounds.midY)]
    }

    /// 1 = open, 0 = shut.
    private func openness(_ now: CFTimeInterval) -> CGFloat {
        let t = now - blinkStart, len = 0.16
        if t >= 0, t < len { return 1 - CGFloat(sin(.pi * t / len)) }
        if doubleBlink, t >= len + 0.08, t < 2 * len + 0.08 { return 1 - CGFloat(sin(.pi * (t - len - 0.08) / len)) }
        return 1
    }

    private func tick() {
        guard let window else { return }
        let now = CACurrentMediaTime()
        let m = NSEvent.mouseLocation
        var dirty = false
        let maxY = eyeRadius - pupilRadius - 1, maxX = maxY * 0.8
        for (i, c) in centers().enumerated() {
            let s = window.convertPoint(toScreen: convert(c, to: nil))
            let dx = m.x - s.x, dy = m.y - s.y
            let d = hypot(dx, dy)
            let reach = min(1, d / 120)                 // pointer close by → pupils drift to the middle
            let target = d < 0.5 ? .zero : CGPoint(x: dx / d * maxX * reach, y: dy / d * maxY * reach)
            let next = CGPoint(x: look[i].x + (target.x - look[i].x) * 0.35,
                               y: look[i].y + (target.y - look[i].y) * 0.35)
            if hypot(next.x - look[i].x, next.y - look[i].y) > 0.01 { look[i] = next; dirty = true }
        }
        if now >= nextBlink {
            blinkStart = now
            doubleBlink = Double.random(in: 0...1) < 0.2
            nextBlink = now + Double.random(in: 2.5...6)
        }
        if now - blinkStart < 0.45 { dirty = true }
        if dirty { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let open = max(0.08, openness(CACurrentMediaTime()))
        let er = eyeRadius, pr = pupilRadius
        for (i, c) in centers().enumerated() {
            let eye = CGRect(x: c.x - er * 0.85, y: c.y - er * open, width: er * 1.7, height: er * 2 * open)
            ctx.saveGState()
            ctx.addEllipse(in: eye)
            ctx.clip()
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(eye)
            let p = CGPoint(x: c.x + look[i].x, y: c.y + look[i].y)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillEllipse(in: CGRect(x: p.x - pr, y: p.y - pr, width: pr * 2, height: pr * 2))
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            let hr = max(0.8, pr * 0.32)
            ctx.fillEllipse(in: CGRect(x: p.x - pr * 0.35 - hr, y: p.y + pr * 0.35 - hr, width: hr * 2, height: hr * 2))
            ctx.restoreGState()
        }
    }
}
