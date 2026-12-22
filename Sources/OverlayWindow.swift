import AppKit
import QuartzCore

enum OverlayState {
    case hidden
    case recording
    case transcribing
    case message(String)
    /// Brief confirmation that text was inserted, so a dictation that landed in
    /// a background window is still visibly accounted for.
    case done(String)
}

/// The window `Pill` is drawn in, near the bottom of the screen.
///
/// It is a non-activating panel so it never takes keyboard focus, so the app you
/// were typing in stays focused, which is what makes the paste land in the right
/// place.
final class OverlayWindow {
    private let panel: NSPanel
    private let view: PillView

    /// Bumped on every state change. A delayed auto-hide only fires if nothing
    /// has happened since it was scheduled. Otherwise a "Nothing heard" message
    /// from one dictation would hide the live meter of the next one two seconds
    /// later.
    private var generation = 0

    /// Set false to suppress the pill entirely without changing any call sites.
    var isEnabled = true {
        didSet { if !isEnabled { vanish() } }
    }

    init() {
        view = PillView(frame: NSRect(origin: .zero, size: Pill.canvas))
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Pill.canvas),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)

        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The pill draws its own. The system's would follow the outline a frame
        // behind while the width is moving.
        panel.hasShadow = false
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        view.onGone = { [weak self] in self?.panel.orderOut(nil) }
    }

    func set(state: OverlayState) {
        generation &+= 1
        let token = generation

        switch state {
        case .hidden:
            view.leave()
        case .recording:
            show(.recording)
        case .transcribing:
            show(.transcribing)
        case .message(let text):
            show(.message(text))
            hide(after: 2.2, ifStillAt: token)
        case .done(let text):
            show(.done(text))
            hide(after: 1.1, ifStillAt: token)
        }
    }

    private func hide(after delay: TimeInterval, ifStillAt token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == token else { return }
            self.set(state: .hidden)
        }
    }

    func update(level: Float) { view.pill.hear(level) }

    private func show(_ mode: Pill.Mode) {
        guard isEnabled else { return }
        // Only as it appears. Following the mouse to another screen halfway
        // through a sentence would read as a second pill.
        if !panel.isVisible { reposition() }
        view.show(mode)
        panel.orderFrontRegardless()
    }

    private func vanish() {
        view.stop()
        panel.orderOut(nil)
    }

    /// Sits just above the Dock on whichever screen has the mouse.
    private func reposition() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: frame.midX - Pill.canvas.width / 2, y: frame.minY + 72))
    }
}

/// Moves a `Pill` through time while it is on screen, and only then.
final class PillView: NSView {
    let pill = Pill()
    var onGone: (() -> Void)?

    private var link: AnyObject?
    private var timer: Timer?
    private var lastStep: CFTimeInterval = 0
    private var isDemo = false

    func show(_ mode: Pill.Mode) {
        pill.isStill = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        pill.show(mode)
        start()
    }

    /// Runs on its own, hearing a made-up voice. For the settings window.
    func demo() {
        isDemo = true
        show(.recording)
    }

    func leave() {
        pill.leave()
        if !isRunning { onGone?() }
    }

    private var isRunning: Bool { link != nil || timer != nil }

    private func start() {
        guard !isRunning else { return }
        lastStep = CACurrentMediaTime()
        if #available(macOS 14.0, *) {
            let link = displayLink(target: self, selector: #selector(tick))
            // Smooth to the eye, and half the work on a 120 Hz screen.
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    func stop() {
        if #available(macOS 14.0, *) { (link as? CADisplayLink)?.invalidate() }
        link = nil
        timer?.invalidate()
        timer = nil
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        if isDemo { pill.hear(Pill.imaginedVoice(at: CGFloat(now.truncatingRemainder(dividingBy: 3600)))) }
        pill.step(CGFloat(now - lastStep))
        lastStep = now
        needsDisplay = true
        if pill.isGone {
            stop()
            onGone?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        pill.draw(in: context)
    }

    deinit { stop() }
}

// MARK: - Pictures

extension Pill {
    /// Something like someone talking: words, and a breath every few seconds.
    static func imaginedVoice(at t: CGFloat) -> Float {
        let word = pow(abs(sin(t * 5.3)), 0.7) * (0.75 + 0.25 * sin(t * 1.9 + 1))
        let breath: CGFloat = t.truncatingRemainder(dividingBy: 4.1) > 3.5 ? 0 : 1
        return Float(0.16 + 0.5 * word * breath)
    }

    /// Draws a run of moments to PNG files on a clear background, for the README
    /// and for checking the look without a microphone.
    static func renderPNGs(to folder: URL) -> Bool {
        let frame: CGFloat = 1.0 / 60.0
        let pill = Pill()
        var clock: CGFloat = 0
        func run(_ seconds: CGFloat, speaking: Bool = false) {
            for _ in 0..<Int(seconds / frame) {
                pill.hear(speaking ? imaginedVoice(at: clock) : 0)
                pill.step(frame)
                clock += frame
            }
        }
        var ok = true
        func shot(_ name: String) {
            let scale: CGFloat = 4
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * scale),
                pixelsHigh: Int(canvas.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)
            else { ok = false; return }
            bitmap.size = canvas
            guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { ok = false; return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            pill.draw(in: context.cgContext)
            NSGraphicsContext.restoreGraphicsState()
            let file = folder.appendingPathComponent(name + ".png")
            guard let png = bitmap.representation(using: .png, properties: [:]),
                  (try? png.write(to: file)) != nil else { ok = false; return }
            print("wrote \(name).png")
        }

        pill.show(.recording)
        run(0.4)
        shot("pill-1-listening")
        run(3.6, speaking: true)
        shot("pill-2-speaking")
        pill.show(.transcribing)
        run(0.55)
        shot("pill-3-transcribing")
        run(0.9)
        shot("pill-4-still-transcribing")
        pill.show(.done("23 words"))
        run(0.7)
        shot("pill-5-done")
        pill.show(.message("Nothing heard"))
        run(0.7)
        shot("pill-6-nothing-heard")
        return ok
    }
}
