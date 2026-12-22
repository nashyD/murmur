import AVFoundation
import AppKit
import Foundation

enum RecorderError: LocalizedError {
    case microphoneDenied
    case microphoneUndetermined
    case noInputDevice
    case engineFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Microphone access denied"
        case .microphoneUndetermined: return "Allow microphone access"
        case .noInputDevice: return "No microphone found"
        case .engineFailed(let detail): return detail
        }
    }
}

/// Captures microphone audio and delivers it as the 16 kHz mono float stream
/// whisper expects.
///
/// Every path that touches `AVAudioEngine` is defensive on purpose: the engine
/// reports failure by raising Objective-C exceptions, which Swift cannot catch.
/// A bad state here aborts the process rather than throwing, so the only real
/// defence is never reaching an invalid call in the first place.
final class AudioRecorder {

    /// How long to let the hardware settle before retrying a graph that came
    /// back with no usable format. Tuned for Bluetooth: the built-in mic is
    /// ready immediately, AirPods take a few hundred milliseconds to switch
    /// into their bidirectional mode.
    private static let settleDelay: TimeInterval = 0.25

    /// Bounds the rebuild loop. A headset normally raises one configuration
    /// change per dictation; more than a handful means the device is genuinely
    /// unstable and the user should be told rather than left holding the key.
    private static let maxResumeAttempts = 6

    /// How long a replaced engine is kept alive after a rebuild. AVFAudio's
    /// IOUnitPropertyListener dispatches blocks onto a private serial queue
    /// that message the engine without retaining it, so releasing the old
    /// instance synchronously inside a device-change handler lets an in-flight
    /// block run against freed memory (objc_msgSend → SIGSEGV). Those blocks
    /// drain within milliseconds of the device change; ten seconds is far past
    /// any of them.
    private static let retiredEngineHold: TimeInterval = 10

    /// How long capture may produce nothing before the graph is presumed dead.
    /// A running `AVAudioEngine` whose device has gone away keeps reporting
    /// `isRunning == true` and simply stops delivering buffers, which used to
    /// show a live-looking overlay over a recording that captured silence.
    private static let stallTimeout: TimeInterval = 1.6

    /// How often the recording is checked for a stall, an overrun, or a segment
    /// boundary worth transcribing early.
    private static let supervisionInterval: TimeInterval = 0.25

    private var engine = AVAudioEngine()
    private var configObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat!

    /// Tracks tap ownership independently of `isRecording`, so a failure part
    /// way through `start()` still cleans up.
    private var tapInstalled = false

    private var samples: [Float] = []
    /// Per-frame RMS, maintained as samples arrive so segmentation never has to
    /// rescan the whole buffer.
    private var frameEnergies: [Float] = []
    /// Samples measured into `frameEnergies` so far. Always a multiple of the
    /// analysis frame length.
    private var measuredSampleCount = 0
    /// Samples already handed to the transcriber as a finalized segment.
    private var emittedSampleCount = 0
    /// The pause the speaker is in, if the audio up to it has been offered to
    /// the transcriber. Guarded by `lock`, like the samples it points into.
    private struct Pause {
        let id: Int
        /// `emittedSampleCount` at the time. A cut since then means the audio
        /// that was offered is no longer what is left to decode.
        let start: Int
        let end: Int
    }
    private var pause: Pause?
    private var pauseCount = 0
    private let lock = NSLock()

    private(set) var isRecording = false
    private var startedAt: Date?
    private var lastBufferAt: Date?
    private var resumeAttempts = 0
    private var supervisor: Timer?

    /// Hard ceiling on one dictation, from config. Enforced here because a
    /// missed key-up leaves nothing else to stop it.
    var maxDuration: TimeInterval = 300
    /// Whether to cut at pauses and hand the earlier audio over while the user
    /// is still talking.
    var streamingEnabled = true

    /// Smoothed input level in 0...1, for the overlay meter.
    private(set) var level: Float = 0

    /// Fires on the main queue whenever `level` changes.
    var onLevel: ((Float) -> Void)?

    /// Fires on the main queue when an in-flight recording had to be abandoned.
    /// Without this the UI keeps showing a recording overlay over a recorder
    /// that is no longer running, and the dictation ends in silence with no
    /// explanation.
    var onInterrupted: ((String) -> Void)?

    /// Fires on the main queue with a finalized run of speech, cut at a pause,
    /// while recording continues. Lets a long dictation be most of the way
    /// transcribed by the time the key comes up. The number is the pause whose
    /// audio holds the same speech, when there is one.
    var onSegment: (([Float], Int?) -> Void)?

    /// Fires on the main queue when the speaker pauses, with everything not yet
    /// handed over. They may be about to let go of the key, so it is worth
    /// starting on now. Nothing has been given away: if they carry on, the same
    /// audio comes again as part of a longer piece.
    var onPause: ((Int, [Float]) -> Void)?
    /// Fires on the main queue when they carried on after that pause.
    var onPauseEnded: ((Int) -> Void)?

    /// Fires on the main queue when the recording hit `maxDuration` and was
    /// stopped for the user. Whatever was captured is still worth keeping.
    var onDurationLimit: (() -> Void)?

    init() {
        targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(AudioAnalysis.sampleRate),
            channels: 1,
            interleaved: false)
        observeConfigurationChanges()
        observeSleepAndWake()
    }

    // MARK: - Permission

    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    // MARK: - Capture

    func start() throws {
        guard !isRecording else { return }

        // Check permission up front. Letting the engine discover it instead
        // means a throw from `engine.start()` on a half-configured graph.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined: throw RecorderError.microphoneUndetermined
        default: throw RecorderError.microphoneDenied
        }

        guard AVCaptureDevice.default(for: .audio) != nil else {
            throw RecorderError.noInputDevice
        }

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        frameEnergies.removeAll(keepingCapacity: true)
        measuredSampleCount = 0
        emittedSampleCount = 0
        pause = nil
        lock.unlock()

        resumeAttempts = 0
        isRecording = true
        startedAt = Date()
        lastBufferAt = Date()
        startSupervising()

        do {
            try attachTapAndStart()
        } catch {
            // A Bluetooth mic is routinely not ready on the first press after
            // the headset has been idle. macOS is still switching it into its
            // bidirectional mode, so the engine reports no usable format for a
            // few hundred milliseconds. That is a device settling, not a
            // failure, and surfacing it as "No microphone found" while the user
            // is mid-sentence is worse than waiting. Keep the recording open
            // and attach as soon as the hardware is there.
            Log.warn("capture did not start cleanly: \(error.localizedDescription)")
            scheduleRetry()
        }
    }

    /// Builds the capture graph against whatever hardware is current and starts
    /// it. Split out of `start()` because a configuration change has to redo
    /// exactly this work mid-recording, against a different input format, with
    /// the already-captured samples left untouched.
    private func attachTapAndStart() throws {
        // Clear any tap left behind by an earlier failure before installing a
        // new one. Installing over an existing tap raises and aborts.
        removeTap()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)

        // A zero sample rate or channel count means the engine is holding a
        // stale hardware description, usually after a device change.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            rebuildEngine()
            throw RecorderError.noInputDevice
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            rebuildEngine()
            throw RecorderError.engineFailed("Unsupported input format")
        }
        self.converter = converter

        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer: buffer, inputFormat: inputFormat)
        }
        tapInstalled = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Leaving the tap in place here is what crashed the app before:
            // the next start() would install a second tap on the same bus.
            removeTap()
            rebuildEngine()
            throw RecorderError.engineFailed(error.localizedDescription)
        }
        lastBufferAt = Date()
    }

    /// Stops capture and returns whatever has not already been emitted as a
    /// segment, along with the duration of the whole dictation. `pause` is the
    /// number of the pause that already covers it, if nothing was said since.
    @discardableResult
    func stop() -> (samples: [Float], duration: TimeInterval, pause: Int?) {
        // Not gated on `isRecording`, so this also cleans up a partial start.
        stopSupervising()
        removeTap()
        if engine.isRunning { engine.stop() }

        let wasRecording = isRecording
        isRecording = false

        let duration = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        startedAt = nil
        lastBufferAt = nil

        lock.lock()
        let tail = emittedSampleCount < samples.count
            ? Array(samples[emittedSampleCount...])
            : []
        let covering = pauseCoveringLocked(end: samples.count)
        samples.removeAll(keepingCapacity: true)
        frameEnergies.removeAll(keepingCapacity: true)
        measuredSampleCount = 0
        emittedSampleCount = 0
        pause = nil
        lock.unlock()

        level = 0
        DispatchQueue.main.async { [weak self] in self?.onLevel?(0) }

        return wasRecording ? (tail, duration, covering) : ([], 0, nil)
    }

    // MARK: - Supervision

    /// One timer covering everything that can go wrong while the key is held:
    /// a graph that stopped delivering, a dictation with no end, and a pause
    /// worth transcribing early.
    private func startSupervising() {
        stopSupervising()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.supervisionInterval, repeats: true
        ) { [weak self] _ in
            self?.superviseTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        supervisor = timer
    }

    private func stopSupervising() {
        supervisor?.invalidate()
        supervisor = nil
    }

    private func superviseTick() {
        guard isRecording else {
            stopSupervising()
            return
        }

        if let startedAt, Date().timeIntervalSince(startedAt) >= maxDuration {
            Log.warn("recording hit the \(Int(maxDuration))s ceiling; stopping it")
            DispatchQueue.main.async { [weak self] in self?.onDurationLimit?() }
            return
        }

        // A graph that has gone quiet without saying so. Only meaningful once a
        // tap is actually installed; during the settle-and-retry window there is
        // nothing to have stalled.
        if tapInstalled, let lastBufferAt,
           Date().timeIntervalSince(lastBufferAt) > Self.stallTimeout {
            Log.warn("no audio for \(String(format: "%.1f", Self.stallTimeout))s; rebuilding capture")
            self.lastBufferAt = Date()
            resumeCapture()
            return
        }

        if streamingEnabled { emitFinalizedSegmentIfReady() }
    }

    /// Cuts the buffer at a pause and hands everything before it over, so a long
    /// dictation is mostly transcribed by the time the key comes up. When and
    /// where is `AudioAnalysis.StreamingCut`: not before ten seconds are
    /// waiting, and then at the longest pause on offer.
    private func emitFinalizedSegmentIfReady() {
        lock.lock()
        let profile = AudioAnalysis.profile(fromEnergies: frameEnergies)
        let fromFrame = emittedSampleCount / AudioAnalysis.frameLength
        let boundary = AudioAnalysis.streamingBoundary(profile: profile, fromFrame: fromFrame)

        guard let boundary, boundary > emittedSampleCount, boundary <= samples.count else {
            lock.unlock()
            return
        }
        let segment = Array(samples[emittedSampleCount..<boundary])
        let covering = pauseCoveringLocked(end: boundary)
        emittedSampleCount = boundary
        pause = nil
        lock.unlock()

        Log.debug(String(
            format: "streaming a %.1fs segment while recording continues",
            Double(segment.count) / Double(AudioAnalysis.sampleRate)))
        DispatchQueue.main.async { [weak self] in self?.onSegment?(segment, covering) }
    }

    // MARK: - Pauses

    private enum PauseChange {
        case began(Int, [Float])
        case ended(Int)
    }

    /// Notices the speaker pausing, or carrying on after a pause. Called with
    /// the lock held, each time audio arrives.
    private func updatePauseLocked() -> PauseChange? {
        let start = emittedSampleCount / AudioAnalysis.frameLength
        guard start < frameEnergies.count else { return nil }
        let profile = AudioAnalysis.profile(fromEnergies: Array(frameEnergies[start...]))

        if let current = pause {
            let end = current.end / AudioAnalysis.frameLength - start
            guard !AudioAnalysis.sameSpeech(
                profile, endingAt: end, or: profile.frameCount) else { return nil }
            pause = nil
            return .ended(current.id)
        }
        guard AudioAnalysis.endsInPause(profile) else { return nil }
        pauseCount += 1
        pause = Pause(id: pauseCount, start: emittedSampleCount, end: measuredSampleCount)
        return .began(pauseCount, Array(samples[emittedSampleCount..<measuredSampleCount]))
    }

    /// The pause whose audio says the same as everything waiting up to `end`.
    /// Called with the lock held.
    private func pauseCoveringLocked(end: Int) -> Int? {
        guard let pause, pause.start == emittedSampleCount else { return nil }
        let frame = AudioAnalysis.frameLength
        let start = emittedSampleCount / frame
        guard start < frameEnergies.count else { return nil }
        let profile = AudioAnalysis.profile(fromEnergies: Array(frameEnergies[start...]))
        return AudioAnalysis.sameSpeech(
            profile, endingAt: pause.end / frame - start, or: end / frame - start)
            ? pause.id : nil
    }

    // MARK: - Engine lifecycle

    private func removeTap() {
        guard tapInstalled else { return }
        engine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    /// Discards the engine so the next start builds against current hardware.
    private func rebuildEngine() {
        removeTap()
        if engine.isRunning { engine.stop() }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        let retired = engine
        engine = AVAudioEngine()
        converter = nil
        observeConfigurationChanges()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retiredEngineHold) {
            withExtendedLifetime(retired) {}
        }
    }

    /// Plugging in headphones or switching input device invalidates the graph.
    ///
    /// This fires in the middle of a dictation on any Bluetooth mic: macOS only
    /// switches the headset into its bidirectional mode once something actually
    /// opens the input, which is the very thing `start()` just did. Abandoning
    /// the recording here threw away the whole utterance and left the overlay
    /// up over a dead recorder, so the graph is rebuilt underneath the captured
    /// samples instead and capture continues.
    private func observeConfigurationChanges() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.isRecording {
                self.resumeCapture()
            } else {
                self.rebuildEngine()
            }
        }
    }

    /// Waking from sleep leaves the audio HAL holding devices that no longer
    /// exist. Nothing notifies the engine about it, so the first dictation after
    /// a lid open used to capture silence with no error anywhere.
    private func observeSleepAndWake() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            Log.warn("sleeping mid-dictation; abandoning the recording")
            self.fail(with: "Interrupted by sleep")
        }

        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, !self.isRecording else { return }
            Log.info("woke from sleep; rebuilding the capture graph")
            self.rebuildEngine()
        }
    }

    /// Re-establishes capture on the current hardware, keeping whatever has
    /// already been recorded.
    private func resumeCapture() {
        guard isRecording else { return }

        rebuildEngine()

        do {
            try attachTapAndStart()
        } catch {
            scheduleRetry()
        }
    }

    /// Retries the attach after letting the hardware settle. Bounded, so a
    /// genuinely missing mic still ends the dictation with an explanation
    /// rather than hanging with the overlay up.
    private func scheduleRetry() {
        guard resumeAttempts < Self.maxResumeAttempts else {
            Log.error("gave up attaching capture after \(Self.maxResumeAttempts) attempts")
            fail(with: "No microphone found")
            return
        }
        resumeAttempts += 1

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) { [weak self] in
            guard let self, self.isRecording else { return }
            do {
                try self.attachTapAndStart()
            } catch {
                self.scheduleRetry()
            }
        }
    }

    /// Ends a recording that cannot be recovered, and says why.
    private func fail(with reason: String) {
        stopSupervising()
        removeTap()
        if engine.isRunning { engine.stop() }
        isRecording = false
        startedAt = nil
        lastBufferAt = nil

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        frameEnergies.removeAll(keepingCapacity: true)
        measuredSampleCount = 0
        emittedSampleCount = 0
        pause = nil
        lock.unlock()

        level = 0
        DispatchQueue.main.async { [weak self] in
            self?.onLevel?(0)
            self?.onInterrupted?(reason)
        }
    }

    // MARK: - Conversion

    private func process(buffer: AVAudioPCMBuffer, inputFormat: AVAudioFormat) {
        guard let converter else { return }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 1024)
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return
        }

        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }

        guard error == nil, output.frameLength > 0,
              let channel = output.floatChannelData?[0] else { return }

        let frames = Int(output.frameLength)
        let chunk = Array(UnsafeBufferPointer(start: channel, count: frames))

        lock.lock()
        samples.append(contentsOf: chunk)
        measureNewFramesLocked()
        let change = streamingEnabled ? updatePauseLocked() : nil
        lock.unlock()

        lastBufferAt = Date()
        if let change {
            DispatchQueue.main.async { [weak self] in
                switch change {
                case .began(let id, let audio): self?.onPause?(id, audio)
                case .ended(let id): self?.onPauseEnded?(id)
                }
            }
        }
        updateLevel(from: chunk)
    }

    /// Extends `frameEnergies` to cover every whole analysis frame now present
    /// in `samples`. Called with the lock held.
    private func measureNewFramesLocked() {
        let frameLength = AudioAnalysis.frameLength
        let completeFrames = samples.count / frameLength
        let measuredFrames = measuredSampleCount / frameLength
        guard completeFrames > measuredFrames else { return }

        let newSlice = Array(samples[(measuredFrames * frameLength)..<(completeFrames * frameLength)])
        frameEnergies.append(contentsOf: AudioAnalysis.frameEnergies(of: newSlice))
        measuredSampleCount = completeFrames * frameLength
    }

    private func updateLevel(from chunk: [Float]) {
        guard !chunk.isEmpty else { return }
        var sum: Float = 0
        for sample in chunk { sum += sample * sample }
        let rms = sqrt(sum / Float(chunk.count))

        // Map RMS onto a perceptual 0...1 range. It rises with the voice and
        // falls a little slower, which keeps the pill from strobing without
        // rounding off every syllable.
        let normalized = min(1.0, max(0.0, (20 * log10(max(rms, 1e-7)) + 50) / 50))
        level = max(normalized, level * 0.45 + normalized * 0.55)

        let snapshot = level
        DispatchQueue.main.async { [weak self] in self?.onLevel?(snapshot) }
    }

    deinit {
        stopSupervising()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        let workspace = NSWorkspace.shared.notificationCenter
        if let sleepObserver { workspace.removeObserver(sleepObserver) }
        if let wakeObserver { workspace.removeObserver(wakeObserver) }
    }
}
