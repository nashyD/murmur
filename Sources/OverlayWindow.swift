import AppKit
import Foundation

enum OverlayState {
    case hidden
    case recording
    case transcribing
    case message(String)
    /// Brief confirmation that text was inserted, so a dictation that landed in
    /// a background window is still visibly accounted for.
    case done(String)
}

/// A small floating pill near the bottom of the screen.
///
/// It is a non-activating panel so it never takes keyboard focus, so the app you
/// were typing in stays focused, which is what makes the paste land in the right
/// place.
final class OverlayWindow {
    private let panel: NSPanel
    private let contentView: OverlayView

    /// Bumped on every state change. A delayed auto-hide only fires if nothing
    /// has happened since it was scheduled. Otherwise a "Nothing heard" message
    /// from one dictation would hide the live meter of the next one two seconds
    /// later.
    private var generation = 0

    /// Set false to suppress the pill entirely without changing any call sites.
    var isEnabled = true

    init() {
        let size = NSSize(width: 210, height: 52)
        contentView = OverlayView(frame: NSRect(origin: .zero, size: size))

        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)

        panel.contentView = contentView
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.animationBehavior = .none
    }

    func set(state: OverlayState) {
        generation &+= 1
        let token = generation

        switch state {
        case .hidden:
            contentView.stopAnimating()
            panel.orderOut(nil)
        case .recording:
            contentView.configure(mode: .recording)
            show()
        case .transcribing:
            contentView.configure(mode: .transcribing)
            show()
        case .message(let text):
            contentView.configure(mode: .message(text))
            show()
            hide(after: 2.2, ifStillAt: token)
        case .done(let text):
            contentView.configure(mode: .done(text))
            show()
            hide(after: 0.9, ifStillAt: token)
        }
    }

    private func hide(after delay: TimeInterval, ifStillAt token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token else { return }
            self.set(state: .hidden)
        }
    }

    func update(level: Float) {
        contentView.update(level: level)
    }

    private func show() {
        guard isEnabled else { return }
        reposition()
        panel.orderFrontRegardless()
    }

    /// Sits just above the Dock on whichever screen has the mouse.
    private func reposition() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }

        let size = panel.frame.size
        let origin = NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.minY + 96)
        panel.setFrameOrigin(origin)
    }
}

private final class OverlayView: NSView {
    enum Mode {
        case recording
        case transcribing
        case message(String)
        case done(String)
    }

    private var mode: Mode = .recording
    private var levels: [CGFloat] = Array(repeating: 0.08, count: 5)
    private var phase: CGFloat = 0
    private var timer: Timer?

    override var isFlipped: Bool { false }

    func configure(mode: Mode) {
        self.mode = mode
        switch mode {
        case .transcribing:
            startAnimating()
        case .recording, .message, .done:
            stopAnimating()
        }
        needsDisplay = true
    }

    func update(level: Float) {
        guard case .recording = mode else { return }
        // Shift the history left and push the newest reading on the right so the
        // meter reads as a moving waveform rather than five twitching bars.
        levels.removeFirst()
        levels.append(max(0.08, min(1.0, CGFloat(level))))
        needsDisplay = true
    }

    private func startAnimating() {
        stopAnimating()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.phase += 0.12
            self.needsDisplay = true
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    func stopAnimating() {
        timer?.invalidate()
        timer = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let pill = bounds.insetBy(dx: 6, dy: 6)
        let radius = pill.height / 2

        // Background
        let path = NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius)
        NSColor(calibratedWhite: 0.08, alpha: 0.92).setFill()
        path.fill()
        NSColor(calibratedWhite: 1.0, alpha: 0.12).setStroke()
        path.lineWidth = 1
        path.stroke()

        switch mode {
        case .recording:
            drawDot(in: ctx, at: NSPoint(x: pill.minX + 22, y: pill.midY),
                    color: NSColor.systemRed)
            drawMeter(in: pill)
        case .transcribing:
            drawSpinner(in: ctx, center: NSPoint(x: pill.minX + 22, y: pill.midY))
            draw(text: "Transcribing", in: pill)
        case .message(let text):
            drawDot(in: ctx, at: NSPoint(x: pill.minX + 22, y: pill.midY),
                    color: NSColor.systemOrange)
            draw(text: text, in: pill)
        case .done(let text):
            drawDot(in: ctx, at: NSPoint(x: pill.minX + 22, y: pill.midY),
                    color: NSColor.systemGreen)
            draw(text: text, in: pill)
        }
    }

    private func drawDot(in ctx: CGContext, at point: NSPoint, color: NSColor) {
        let rect = NSRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)
        color.setFill()
        NSBezierPath(ovalIn: rect).fill()
    }

    private func drawSpinner(in ctx: CGContext, center: NSPoint) {
        let radius: CGFloat = 7
        for i in 0..<8 {
            let angle = phase + CGFloat(i) * (.pi / 4)
            let alpha = 0.15 + 0.85 * (CGFloat(i) / 8.0)
            let dot = NSRect(
                x: center.x + cos(angle) * radius - 1.6,
                y: center.y + sin(angle) * radius - 1.6,
                width: 3.2, height: 3.2)
            NSColor(calibratedWhite: 1.0, alpha: alpha).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    private func drawMeter(in pill: NSRect) {
        let barWidth: CGFloat = 4
        let spacing: CGFloat = 5
        let startX = pill.minX + 44
        let maxHeight = pill.height - 20

        for (index, value) in levels.enumerated() {
            let height = max(4, maxHeight * value)
            let rect = NSRect(
                x: startX + CGFloat(index) * (barWidth + spacing),
                y: pill.midY - height / 2,
                width: barWidth,
                height: height)
            NSColor(calibratedWhite: 1.0, alpha: 0.9).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
        }
    }

    private func draw(text: String, in pill: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.92),
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let size = attributed.size()
        let origin = NSPoint(x: pill.minX + 40, y: pill.midY - size.height / 2)
        attributed.draw(at: origin)
    }

    deinit { stopAnimating() }
}
