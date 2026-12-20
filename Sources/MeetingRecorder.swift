import AVFoundation
import Foundation

/// Records a meeting: the microphone as "Me", this Mac's audio as "Them", both
/// transcribed as they go.
///
/// The microphone gets an engine of its own instead of sharing the dictation
/// recorder's. That one is started and stopped around every key press and
/// rebuilt whenever it misbehaves; a meeting must not lose a second of audio
/// because someone dictated a message in the middle of it.
final class MeetingRecorder {
    struct StartError: Error {
        let message: String
    }

    private(set) var isRecording = false
    private(set) var notes = MeetingNotes(startedAt: Date())
    /// Set when computer audio could not be captured. The meeting still records
    /// from the microphone.
    private(set) var systemAudioProblem: String?

    /// The transcript grew. Called on the main queue.
    var onUpdate: ((MeetingNotes) -> Void)?

    private var transcriber: MeetingTranscriber?
    private var micEngine: AVAudioEngine?
    private var micObserver: NSObjectProtocol?
    private var micRestarts = 0
    private var systemTap: AnyObject?
    private var startedAt = Date()

    private let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(AudioAnalysis.sampleRate),
        channels: 1, interleaved: false)!

    func start(engine: WhisperEngine, formatter: TextFormatter, captureSystemAudio: Bool) throws {
        guard !isRecording else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw StartError(message: "Microphone access is needed for meeting notes")
        }

        startedAt = Date()
        notes = MeetingNotes(startedAt: startedAt)
        systemAudioProblem = nil

        let transcriber = MeetingTranscriber(engine: engine, formatter: formatter)
        transcriber.onEntry = { [weak self] entry in
            guard let self else { return }
            self.notes.add(entry)
            self.onUpdate?(self.notes)
        }
        transcriber.onSystemAudioHeard = { [weak self] in
            self?.notes.heardSystemAudio = true
        }
        transcriber.begin(at: startedAt)
        self.transcriber = transcriber
        micRestarts = 0

        try startMicrophone(into: transcriber)

        if captureSystemAudio {
            if #available(macOS 14.4, *) {
                let tap = SystemAudioTap()
                tap.onSamples = { [weak transcriber] samples in
                    transcriber?.append(samples, speaker: .them, at: Date())
                }
                do {
                    try tap.start()
                    systemTap = tap
                    notes.capturedSystemAudio = true
                } catch let error as SystemAudioTap.TapError {
                    systemAudioProblem = error.message
                    Log.warn("meeting notes: \(error.message); recording the microphone only")
                } catch {
                    systemAudioProblem = "\(error)"
                }
            } else {
                systemAudioProblem = "Computer audio needs macOS 14.4 or later"
            }
        }

        // The model may be resting. Wake it now, not at the first pause.
        engine.prepare()
        isRecording = true
        Log.info(
            "meeting notes started (computer audio: \(notes.capturedSystemAudio ? "on" : "off"))")
    }

    /// Stops capture, waits for the last pieces to be transcribed, and hands
    /// back the finished notes on the main queue.
    func stop(completion: @escaping (MeetingNotes) -> Void) {
        guard isRecording else {
            completion(notes)
            return
        }
        isRecording = false
        stopCapture()
        notes.duration = Date().timeIntervalSince(startedAt)

        guard let transcriber else {
            completion(notes)
            return
        }
        transcriber.finish { [weak self] in
            guard let self else { return }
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
            isRecording = false
            stopCapture()
            notes.duration = Date().timeIntervalSince(startedAt)
        }
        return notes
    }

    // MARK: - Microphone

    private func startMicrophone(into transcriber: MeetingTranscriber) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = AVAudioConverter(from: format, to: target)
        else {
            throw StartError(message: "No microphone is available")
        }
        let target = self.target
        input.installTap(onBus: 0, bufferSize: 4096, format: format) {
            [weak transcriber] buffer, _ in
            let ratio = target.sampleRate / format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
            else { return }
            var handed = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if handed {
                    status.pointee = .noDataNow
                    return nil
                }
                handed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, output.frameLength > 0,
                  let channel = output.floatChannelData?[0]
            else { return }
            transcriber?.append(
                Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))),
                speaker: .me, at: Date())
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw StartError(message: "The microphone could not be started")
        }
        micEngine = engine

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
        }
        micEngine = nil
    }

    private func restartMicrophone(after delay: TimeInterval) {
        stopMicrophone()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRecording, self.micEngine == nil,
                  let transcriber = self.transcriber
            else { return }
            do {
                try self.startMicrophone(into: transcriber)
                self.micRestarts = 0
                Log.info("meeting notes: microphone changed; capture restarted")
            } catch {
                // A device that is still settling. Try a few more times before
                // giving up on the microphone for this meeting.
                self.micRestarts += 1
                if self.micRestarts <= 5 {
                    self.restartMicrophone(after: 1)
                } else {
                    Log.warn("meeting notes: the microphone could not be restarted")
                }
            }
        }
    }

    private func stopCapture() {
        stopMicrophone()
        if #available(macOS 14.4, *), let tap = systemTap as? SystemAudioTap {
            tap.stop()
        }
        systemTap = nil
    }
}
