import AVFoundation
import AppKit
import Foundation

/// Records a meeting: the microphone as "Me", this Mac's audio as "Them", both
/// transcribed as they go.
///
/// The microphone gets an engine of its own instead of sharing the dictation
/// recorder's. That one is started and stopped around every key press and
/// rebuilt whenever it misbehaves; a meeting must not lose a second of audio
/// because someone dictated a message in the middle of it.
///
/// Main thread only, apart from the audio callbacks, which touch nothing but
/// the transcriber and a clock.
final class MeetingRecorder {
    struct StartError: Error {
        let message: String
    }

    private(set) var isRecording = false
    /// Capture has stopped and the last pieces are still being transcribed.
    private(set) var isFinishing = false
    /// From the start of a meeting until its notes are complete. A second
    /// meeting cannot begin before then: the two would share a transcript.
    var isBusy: Bool { isRecording || isFinishing }

    private(set) var notes = MeetingNotes(startedAt: Date())
    /// Set while computer audio cannot be captured. The meeting still records
    /// from the microphone.
    private(set) var systemAudioProblem: String?
    /// Set while the microphone cannot be captured. It is still being retried.
    private(set) var microphoneProblem: String?

    /// The transcript grew. Called on the main queue.
    var onUpdate: ((MeetingNotes) -> Void)?
    /// One of the two problems above appeared or went away. Main queue.
    var onProblemChange: (() -> Void)?

    private var transcriber: MeetingTranscriber?
    private var micEngine: AVAudioEngine?
    private var micObserver: NSObjectProtocol?
    private var micFailures = 0
    private var systemTap: AnyObject?
    private var wantsSystemAudio = false
    private var startedAt = Date()
    private var supervisor: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var activity: NSObjectProtocol?
    private let micClock = LastHeard()
    private let tapClock = LastHeard()

    /// How long a replaced engine is kept alive. AVFAudio sends it messages for
    /// a moment after its device changes, without holding on to it, and letting
    /// go inside the notification is a crash. See `AudioRecorder`, which learned
    /// this first.
    private static let retiredEngineHold: TimeInterval = 10
    /// A microphone delivers audio ten times a second or more, spoken into or
    /// not. This long without any means the graph is dead, whatever it says.
    private static let stallTimeout: TimeInterval = 3
    /// Failures in a row before the user is told. Fewer is a headset settling.
    private static let failuresBeforeTelling = 3
    /// The Mac's audio arrives even while nothing is playing, as silence.
    private static let tapStallTimeout: TimeInterval = 8

    func start(
        engine: WhisperEngine, formatter: TextFormatter, mender: ((String) -> String)? = nil,
        captureSystemAudio: Bool
    ) throws {
        guard !isRecording else { return }
        guard !isFinishing else {
            throw StartError(message: "Still finishing the last notes")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw StartError(message: "Microphone access is needed for meeting notes")
        }
        guard AVCaptureDevice.default(for: .audio) != nil else {
            throw StartError(message: "No microphone is available")
        }

        startedAt = Date()
        notes = MeetingNotes(startedAt: startedAt)
        systemAudioProblem = nil
        microphoneProblem = nil
        micFailures = 0

        let transcriber = MeetingTranscriber(
            engine: engine, formatter: formatter, mender: mender)
        transcriber.onEntry = { [weak self] entry in
            guard let self else { return }
            self.notes.add(entry)
            self.onUpdate?(self.notes)
        }
        transcriber.onLost = { [weak self] seconds in self?.notes.lostSeconds += seconds }
        transcriber.onSystemAudioHeard = { [weak self] in
            self?.notes.heardSystemAudio = true
        }
        transcriber.begin(at: startedAt)
        self.transcriber = transcriber
        isRecording = true

        do {
            try startMicrophone(into: transcriber)
        } catch {
            // There is a microphone, so it is one that is not ready yet. A
            // Bluetooth headset takes a second to open its own.
            Log.warn("meeting notes: the microphone is not ready; trying again")
            restartMicrophone(after: 0.5)
        }
        wantsSystemAudio = captureSystemAudio
        if captureSystemAudio { startSystemAudio(into: transcriber) }
        startSupervising()

        // The model may be resting. Wake it now, not at the first pause.
        engine.prepare()
        Log.info("meeting notes started (computer audio: \(captureSystemAudio ? "on" : "off"))")
    }

    /// Stops capture, waits for the last pieces to be transcribed, and hands
    /// back the finished notes on the main queue.
    func stop(completion: @escaping (MeetingNotes) -> Void) {
        guard isRecording, let transcriber else { return }
        isRecording = false
        isFinishing = true
        stopCapture()
        notes.duration = Date().timeIntervalSince(startedAt)

        transcriber.finish { [weak self] in
            guard let self, self.isFinishing else { return }
            self.isFinishing = false
            self.transcriber = nil
            Log.info(String(
                format: "meeting notes stopped: %.0f s, %d words",
                self.notes.duration, self.notes.wordCount))
            completion(self.notes)
        }
    }

    /// For the app quitting mid-meeting: stops capture and returns what has
    /// been transcribed so far, without waiting for the rest.
    func abandon() -> MeetingNotes {
        if isRecording {
            stopCapture()
            notes.duration = Date().timeIntervalSince(startedAt)
        }
        isRecording = false
        isFinishing = false
        transcriber = nil
        return notes
    }

    // MARK: - Computer audio

    private func startSystemAudio(into transcriber: MeetingTranscriber) {
        guard #available(macOS 14.4, *) else {
            systemAudioProblem = "Computer audio needs macOS 14.4 or later"
            return
        }
        let tap = SystemAudioTap()
        tapClock.restart()
        tap.onSamples = { [weak transcriber, tapClock] samples in
            tapClock.mark()
            transcriber?.append(samples, speaker: .them, at: Date())
        }
        tap.onProblem = { [weak self] problem in
            guard let self, self.isRecording else { return }
            self.systemAudioProblem = problem
            if problem != nil { self.notes.lostSystemAudio = true }
            self.onProblemChange?()
        }
        tap.onStarted = { [weak self] in
            guard let self, self.isRecording else { return }
            self.notes.capturedSystemAudio = true
        }
        // Kept whether or not it starts: it goes on trying by itself.
        systemTap = tap
        tap.start()
    }

    // MARK: - Microphone

    private func startMicrophone(into transcriber: MeetingTranscriber) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = MonoConverter(sampleRate: format.sampleRate)
        else {
            retire(engine)
            throw StartError(message: "No microphone is available")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) {
            [weak transcriber, micClock] buffer, _ in
            micClock.mark()
            transcriber?.append(
                converter.convert(MonoConverter.mono(buffer)), speaker: .me, at: Date())
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            retire(engine)
            throw StartError(message: "The microphone could not be started")
        }
        micEngine = engine
        micClock.restart()

        // Connecting headphones, or anything else that changes the input
        // device, stops the engine for good. Dictation can shrug that off, since
        // the next key press starts a fresh one. A meeting cannot: the rest of
        // it would be recorded as silence.
        micObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.restartMicrophone(after: 0.3)
        }
    }

    private func stopMicrophone() {
        if let micObserver { NotificationCenter.default.removeObserver(micObserver) }
        micObserver = nil
        if let engine = micEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            retire(engine)
        }
        micEngine = nil
    }

    private func retire(_ engine: AVAudioEngine) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retiredEngineHold) {
            withExtendedLifetime(engine) {}
        }
    }

    private func restartMicrophone(after delay: TimeInterval) {
        stopMicrophone()
        let meeting = startedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // Still the same meeting, and nobody got here first.
            guard let self, self.isRecording, self.startedAt == meeting, self.micEngine == nil,
                  let transcriber = self.transcriber
            else { return }
            do {
                // Starting proves little. It counts as working again once
                // audio arrives, which `checkMicrophone` sees.
                try self.startMicrophone(into: transcriber)
                Log.info("meeting notes: microphone restarted")
            } catch {
                self.microphoneFailed()
            }
        }
    }

    /// Never gives up while the meeting lasts: headphones that ran flat may be
    /// plugged in again ten minutes from now.
    private func microphoneFailed() {
        micFailures += 1
        if micFailures == Self.failuresBeforeTelling {
            Log.warn("meeting notes: the microphone could not be restarted")
            setMicrophoneProblem("The microphone stopped working")
        }
        restartMicrophone(after: min(10, Double(micFailures)))
    }

    private func checkMicrophone() {
        guard micEngine != nil else { return }
        if micClock.silence > Self.stallTimeout {
            Log.warn("meeting notes: no audio from the microphone; restarting it")
            microphoneFailed()
        } else if micClock.hasHeard, micFailures > 0 {
            micFailures = 0
            setMicrophoneProblem(nil)
        }
    }

    private func checkSystemAudio() {
        guard #available(macOS 14.4, *), let tap = systemTap as? SystemAudioTap,
              tapClock.hasHeard, tapClock.silence > Self.tapStallTimeout else { return }
        // Asked once. Nothing more happens until audio has arrived again.
        tapClock.restart()
        tap.refresh("nothing arriving")
    }

    private func setMicrophoneProblem(_ problem: String?) {
        guard microphoneProblem != problem else { return }
        microphoneProblem = problem
        if problem != nil { notes.lostMicrophone = true }
        onProblemChange?()
    }

    // MARK: - Supervision

    /// A meeting runs unattended for an hour, so it has to notice for itself
    /// when capture has died.
    private func startSupervising() {
        // Without this an idle Mac may sleep in the middle of a long call.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Taking meeting notes")

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.checkMicrophone()
            self.checkSystemAudio()
        }
        RunLoop.main.add(timer, forMode: .common)
        supervisor = timer

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            Log.info("meeting notes: woke from sleep; restarting capture")
            self.restartMicrophone(after: 1)
            if #available(macOS 14.4, *) { (self.systemTap as? SystemAudioTap)?.refresh("woke from sleep") }
        }
    }

    private func stopCapture() {
        // Never got going at all, however short the meeting was.
        if wantsSystemAudio, !notes.capturedSystemAudio { notes.lostSystemAudio = true }

        supervisor?.invalidate()
        supervisor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil

        stopMicrophone()
        if #available(macOS 14.4, *), let tap = systemTap as? SystemAudioTap {
            tap.stop()
        }
        systemTap = nil
    }
}

/// When audio last arrived. Marked on an audio thread, read on the main one.
private final class LastHeard {
    private let lock = NSLock()
    private var at = Date()
    private var heard = false

    func mark() { lock.lock(); at = Date(); heard = true; lock.unlock() }
    /// Starts the clock over, with nothing heard yet.
    func restart() { lock.lock(); at = Date(); heard = false; lock.unlock() }

    var hasHeard: Bool { lock.lock(); defer { lock.unlock() }; return heard }

    var silence: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(at)
    }
}
