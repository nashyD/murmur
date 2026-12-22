import AppKit

/// What the pill draws: a small flock.
///
/// Every state is made of the same grains. While the key is down they stream
/// past from the right, a thin line when it is quiet and a wide loose cloud when
/// it is loud, so the shape is the last few seconds of the speaker's own voice.
/// When the key comes up they gather into a slow wave, and when the words land
/// they settle into a tick.
///
/// This holds no window and no clock. The caller moves time along with `step`,
/// which is also what lets a picture of any moment be drawn without a screen.
final class Pill {
    enum Mode: Equatable {
        case recording
        case transcribing
        case message(String)
        case done(String)
    }

    static let height: CGFloat = 38
    /// Room for the widest pill and its shadow.
    static let canvas = NSSize(width: 460, height: 92)

    private struct Grain {
        var position: CGPoint
        /// Where it was put across the stream when it was let go, -1 to 1.
        var lane: CGFloat
        /// How loud it was at that moment, which it keeps as it drifts.
        var loudness: CGFloat
        var phase: CGFloat
        var radius: CGFloat
        var alpha: CGFloat = 0
        /// 1 as it is let go, cooling to 0. Drives the colour.
        var heat: CGFloat = 0
        /// Its place in a gathered shape, or nil to fade away.
        var seat: Int?
    }

    private(set) var mode: Mode = .recording
    private var grains: [Grain] = []
    private var time: CGFloat = 0
    private var sinceModeChange: CGFloat = 0
    private var level: CGFloat = 0
    private var levelTarget: CGFloat = 0
    private var owed: CGFloat = 0
    private var width: CGFloat = 0
    private var widthSpeed: CGFloat = 0
    private var presence: CGFloat = 0
    private var leaving = false
    private var labelAlpha: CGFloat = 0
    private var random = SplitMix(seed: 7)

    /// Set for people who have asked macOS for less movement.
    var isStill = false

    /// Faded out entirely, so the window can go.
    var isGone: Bool { leaving && presence <= 0.01 }

    // MARK: - Driving it

    func show(_ mode: Mode) {
        let wasGone = presence <= 0.01
        leaving = false
        if self.mode != mode || wasGone { sinceModeChange = 0 }
        let before = self.mode
        self.mode = mode

        if wasGone {
            grains.removeAll()
            width = targetWidth
            widthSpeed = 0
            labelAlpha = 0
            level = 0
        }
        switch mode {
        case .recording:
            guard wasGone || before != .recording else { return }
            levelTarget = 0
            grains.removeAll()
            // Already flowing as it appears, instead of an empty pill waiting
            // for the first grain to cross it.
            var x = streamRect.minX
            while x < streamRect.maxX {
                grains.append(newGrain(at: x, loudness: 0))
                x += Self.speed / Self.quietRate
            }
        case .transcribing, .message, .done:
            labelAlpha = 0
            takeSeats()
        }
    }

    func leave() { leaving = true }

    /// The level this speaker's stressed words reach, learned as they talk and
    /// kept from one dictation to the next. The same voice arrives 18 dB apart
    /// on two microphones, and it should fill the pill on both.
    private var usualPeak: CGFloat = 0.31

    /// - Parameter level: 0 to 1, as the recorder reports it, where 0.02 is a
    ///   decibel.
    func hear(_ level: Float) {
        let level = CGFloat(level)
        // Quick to learn a louder voice, slow to forget it, and only from
        // speech: a silence says nothing about how loud somebody is.
        if level > usualPeak {
            usualPeak += (level - usualPeak) * 0.15
        } else if level > usualPeak - 0.3, level > 0.1 {
            usualPeak += (level - usualPeak) * 0.006
        }
        usualPeak = max(0.24, usualPeak)

        // The 20 dB below a stressed word is where the rest of speech lives.
        let quiet = max(0.06, usualPeak - 0.4)
        levelTarget = pow(max(0, min(1, (level - quiet) / (usualPeak - quiet))), 1.5)
    }

    /// How far the pill is open to the voice right now, 0 to 1.
    var reaction: CGFloat { level }

    func step(_ dt: CGFloat) {
        let dt = min(dt, 0.05)
        time += dt
        sinceModeChange += dt

        presence = approach(presence, leaving ? 0 : 1, rate: leaving ? 16 : 20, dt)
        level = approach(level, levelTarget, rate: levelTarget > level ? 30 : 13, dt)

        // A spring, just short of bouncing.
        if isStill {
            width = targetWidth
        } else {
            let pull = (targetWidth - width) * 420 - widthSpeed * 38
            widthSpeed += pull * dt
            width += widthSpeed * dt
        }
        let labelShown = label != nil && sinceModeChange > labelDelay
        labelAlpha = approach(labelAlpha, labelShown ? 1 : 0, rate: 18, dt)

        if mode == .recording { stream(dt) } else { gather(dt) }
    }

    private func approach(_ value: CGFloat, _ target: CGFloat, rate: CGFloat, _ dt: CGFloat)
        -> CGFloat {
        value + (target - value) * (1 - exp(-rate * dt))
    }

    // MARK: - Layout

    private var center: CGPoint {
        CGPoint(x: Self.canvas.width / 2, y: Self.canvas.height / 2 + 4)
    }

    private func rect(width: CGFloat) -> CGRect {
        CGRect(x: center.x - width / 2, y: center.y - Self.height / 2,
               width: width, height: Self.height)
    }

    /// Where the grains flow, inside the pill's round ends.
    private var streamRect: CGRect { rect(width: Self.recordingWidth).insetBy(dx: 15, dy: 0) }

    private static let recordingWidth: CGFloat = 178
    private static let markWidth: CGFloat = 20
    private static let waveWidth: CGFloat = 46
    private static let widestLabel: CGFloat = 330

    private var label: String? {
        switch mode {
        case .recording: return nil
        case .transcribing: return "Transcribing"
        case .message(let text), .done(let text): return text
        }
    }

    /// Most dictations come back faster than a word can be read, so the wave is
    /// left to speak for itself unless this one is taking longer.
    private var labelDelay: CGFloat { mode == .transcribing ? 0.9 : 0.04 }

    private var labelWidth: CGFloat {
        guard let label else { return 0 }
        return min(Self.widestLabel, ceil(Self.text(label, alpha: 1).size().width))
    }

    private var targetWidth: CGFloat {
        switch mode {
        case .recording: return Self.recordingWidth
        case .transcribing:
            return sinceModeChange > labelDelay
                ? 18 + Self.waveWidth + 11 + labelWidth + 19 : 18 + Self.waveWidth + 18
        case .message, .done: return 17 + Self.markWidth + 9 + labelWidth + 19
        }
    }

    private var markStart: CGFloat { rect(width: targetWidth).minX + 17 }

    // MARK: - Recording

    private static let speed: CGFloat = 46
    /// Grains per second with nobody speaking: a dotted line.
    private static let quietRate: CGFloat = 8
    private static let loudRate: CGFloat = 118

    private func newGrain(at x: CGFloat, loudness: CGFloat) -> Grain {
        // Crowded towards the middle with a few outliers, like birds.
        let lane = (random.next() + random.next() + random.next()) / 1.5 - 1
        let size = 1.4 - 0.6 * abs(lane) + 0.35 * random.next()
        return Grain(
            position: CGPoint(x: x, y: center.y), lane: lane, loudness: loudness,
            phase: random.next() * .pi * 2, radius: loudness < 0.04 ? 1.05 : size,
            alpha: 0, heat: min(1, loudness * 4))
    }

    private func stream(_ dt: CGFloat) {
        let area = streamRect
        owed += (Self.quietRate + (Self.loudRate - Self.quietRate) * pow(level, 0.9)) * dt
        while owed >= 1 {
            owed -= 1
            var grain = newGrain(at: area.maxX - random.next() * Self.speed * dt, loudness: level)
            grain.position.y = home(of: grain)
            grains.append(grain)
        }
        for index in grains.indices {
            grains[index].position.x -= Self.speed * dt
            grains[index].position.y = home(of: grains[index])
            grains[index].heat = approach(grains[index].heat, 0, rate: 1.5, dt)
            let x = grains[index].position.x
            let entering = min(1, (area.maxX - x) / 5)
            let ending = min(1, max(0, (x - area.minX) / 38))
            grains[index].alpha = max(0, entering) * ending
        }
        grains.removeAll { $0.position.x < area.minX }
    }

    /// The flock leans and swoops together, each bird a little out of step.
    private func home(of grain: Grain) -> CGFloat {
        let reach = (Self.height / 2 - 6) * min(1, pow(grain.loudness, 0.7) * 1.4)
        let lean = isStill ? 0
            : sin(grain.position.x * 0.055 + time * 2.1) * reach * 0.22
        let flutter = isStill ? 0
            : sin(grain.phase + time * 5) * min(1.1, reach * 0.12)
        return center.y + grain.lane * reach + lean + flutter
    }

    // MARK: - Gathered shapes

    /// Offsets from the mark's left edge and the middle line.
    private static let tick: [CGPoint] = [
        CGPoint(x: 2, y: 0.5), CGPoint(x: 4.6, y: -2.1), CGPoint(x: 7.2, y: -4.7),
        CGPoint(x: 9.8, y: -2.1), CGPoint(x: 12.4, y: 0.5), CGPoint(x: 15, y: 3.1),
        CGPoint(x: 17.6, y: 5.7),
    ]
    /// A flat line: what the stream looks like when nothing is being said.
    private static let flat: [CGPoint] = (0..<5).map { CGPoint(x: 1.6 + CGFloat($0) * 4.2, y: 0) }
    private static let waveSeats = 12

    private var seatCount: Int {
        switch mode {
        case .recording: return 0
        case .transcribing: return Self.waveSeats
        case .message: return Self.flat.count
        case .done: return Self.tick.count
        }
    }

    private func seat(_ index: Int) -> CGPoint {
        switch mode {
        case .recording: return center
        case .transcribing:
            let left = rect(width: targetWidth).minX + 18
            let step = Self.waveWidth / CGFloat(Self.waveSeats - 1)
            let along = CGFloat(index) / CGFloat(Self.waveSeats - 1)
            let swell = sin(along * .pi)
            let lift = isStill ? 0 : sin(time * 7.5 - CGFloat(index) * 0.72) * 6.2 * swell
            return CGPoint(x: left + CGFloat(index) * step, y: center.y + lift)
        case .message:
            return CGPoint(x: markStart + Self.flat[index].x, y: center.y)
        case .done:
            return CGPoint(x: markStart + Self.tick[index].x, y: center.y + Self.tick[index].y)
        }
    }

    /// Gives each place in the new shape to the nearest free grain, so the shape
    /// forms out of what was there. The rest fade.
    private func takeSeats() {
        for index in grains.indices { grains[index].seat = nil }
        for place in 0..<seatCount {
            let spot = seat(place)
            let nearest = grains.indices
                .filter { grains[$0].seat == nil && grains[$0].alpha > 0.1 }
                .min { distance(grains[$0].position, spot) < distance(grains[$1].position, spot) }
            if let nearest {
                grains[nearest].seat = place
            } else {
                var grain = newGrain(at: spot.x, loudness: 0)
                grain.position = spot
                grain.seat = place
                grains.append(grain)
            }
        }
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    private func gather(_ dt: CGFloat) {
        for index in grains.indices {
            guard let place = grains[index].seat else {
                grains[index].alpha = approach(grains[index].alpha, 0, rate: 14, dt)
                continue
            }
            let spot = seat(place)
            let rate: CGFloat = isStill ? 1000 : 17
            grains[index].position.x = approach(grains[index].position.x, spot.x, rate: rate, dt)
            grains[index].position.y = approach(grains[index].position.y, spot.y, rate: rate, dt)
            grains[index].alpha = approach(grains[index].alpha, 1, rate: 20, dt)
            grains[index].radius = approach(
                grains[index].radius, mode == .transcribing ? 1.5 : 1.55, rate: 14, dt)
            grains[index].heat = approach(grains[index].heat, 0, rate: 6, dt)
        }
        grains.removeAll { $0.seat == nil && $0.alpha < 0.02 }
    }

    // MARK: - Drawing

    private static let paper = NSColor(srgbRed: 0.953, green: 0.941, blue: 0.918, alpha: 1)
    /// The colour of right now: a voice as it arrives.
    private static let ember = NSColor(srgbRed: 1.0, green: 0.478, blue: 0.318, alpha: 1)
    private static let landed = NSColor(srgbRed: 0.604, green: 0.894, blue: 0.722, alpha: 1)
    private static let notice = NSColor(srgbRed: 0.953, green: 0.733, blue: 0.408, alpha: 1)

    private static func text(_ string: String, alpha: CGFloat) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: paper.withAlphaComponent(alpha),
            .paragraphStyle: style,
        ])
    }

    func draw(in context: CGContext) {
        guard presence > 0.01 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(presence)
        if !isStill {
            // Rises into place and grows the last few percent.
            let scale = 0.94 + 0.06 * presence
            context.translateBy(x: center.x, y: center.y - (1 - presence) * 7)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -center.x, y: -center.y)
        }
        // Fades as one object. Only while fading: it costs as much as the rest
        // of the drawing together.
        let isFading = presence < 0.99
        if isFading { context.beginTransparencyLayer(auxiliaryInfo: nil) }
        defer { if isFading { context.endTransparencyLayer() } }

        let body = rect(width: max(Self.height, width))
        let shape = CGPath(
            roundedRect: body, cornerWidth: Self.height / 2, cornerHeight: Self.height / 2,
            transform: nil)

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -5), blur: 18,
            color: CGColor(gray: 0, alpha: 0.42))
        context.addPath(shape)
        context.setFillColor(CGColor(srgbRed: 0.075, green: 0.073, blue: 0.082, alpha: 1))
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(shape)
        context.clip()
        gradient(context, from: (0.135, 0.131, 0.145, 1), to: (0.062, 0.060, 0.069, 1), over: body)
        drawGrains(context)
        drawLabel(body)
        context.restoreGState()

        // Light from above, caught on the rim.
        context.saveGState()
        context.addPath(CGPath(
            roundedRect: body.insetBy(dx: 0.5, dy: 0.5), cornerWidth: Self.height / 2 - 0.5,
            cornerHeight: Self.height / 2 - 0.5, transform: nil))
        context.setLineWidth(1)
        context.replacePathWithStrokedPath()
        context.clip()
        gradient(context, from: (1, 1, 1, 0.24), to: (1, 1, 1, 0.07), over: body)
        context.restoreGState()
    }

    private typealias Shade = (CGFloat, CGFloat, CGFloat, CGFloat)

    private func gradient(_ context: CGContext, from: Shade, to: Shade, over rect: CGRect) {
        let colors = [from, to].map {
            CGColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: $0.3)
        }
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray,
            locations: [0, 1]) else { return }
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY),
            options: [])
    }

    private func drawGrains(_ context: CGContext) {
        let settled: NSColor
        switch mode {
        case .recording, .transcribing: settled = Self.paper
        case .message: settled = Self.notice
        case .done: settled = Self.landed
        }
        for grain in grains where grain.alpha > 0.02 {
            let warm = mode == .recording ? grain.heat : 0
            let color = settled.blended(withFraction: warm, of: Self.ember) ?? settled
            context.setFillColor(color.withAlphaComponent(grain.alpha).cgColor)
            let r = grain.radius
            context.fillEllipse(in: CGRect(
                x: grain.position.x - r, y: grain.position.y - r, width: r * 2, height: r * 2))
        }
    }

    private func drawLabel(_ body: CGRect) {
        guard let label, labelAlpha > 0.01 else { return }
        let lead = mode == .transcribing ? 18 + Self.waveWidth + 11 : 17 + Self.markWidth + 9
        let string = Self.text(label, alpha: labelAlpha * 0.96)
        let height = string.size().height
        string.draw(with: CGRect(
            x: rect(width: targetWidth).minX + lead, y: body.midY - height / 2 + 0.5,
            width: labelWidth + 1, height: height), options: [.usesLineFragmentOrigin])
    }
}

/// Repeatable randomness, so the same moment always draws the same picture.
private struct SplitMix {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    /// 0 to 1.
    mutating func next() -> CGFloat {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return CGFloat((z ^ (z >> 31)) >> 11) / CGFloat(1 << 53)
    }
}
