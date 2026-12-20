import Foundation

/// Turns two endless streams of audio into a transcript while they are still
/// arriving.
///
/// A meeting cannot be held in memory and decoded at the end: an hour of two
/// tracks is 460 MB of samples, and nobody wants to wait five minutes for notes
/// after hanging up. So each track is cut into turns, a run of speech with
/// quiet on both sides, each turn goes through the same whisper engine as
/// dictation, and the samples are dropped the moment they have been decoded.
/// Memory stays at one unfinished turn per track however long the meeting runs.
final class MeetingTranscriber {
    private let engine: WhisperEngine
    private let formatter: TextFormatter
    private let work = DispatchQueue(label: "murmur.meeting", qos: .utility)

    private var tracks: [Speaker: Track] = [.me: Track(), .them: Track()]
    private var inFlight = 0
    private var origin: Date?
    private var finishing: (() -> Void)?

    /// A new entry is ready. Called on the main queue.
    var onEntry: ((NoteEntry) -> Void)?
    /// The system track produced something audible. Called once, on the main queue.
    var onSystemAudioHeard: (() -> Void)?
    private var reportedSystemAudio = false

    private static let frame = AudioAnalysis.frameLength
    private static let framesPerSecond = AudioAnalysis.sampleRate / AudioAnalysis.frameLength
    /// This much quiet ends a turn. Shorter and a speaker's own breath splits
    /// their sentence; longer and a quick reply from the other side lands in
    /// the wrong place.
    private static let pauseFrames = framesPerSecond * 7 / 10
    /// Quiet kept on each side of a turn so no consonant is clipped.
    private static let padFrames = framesPerSecond / 5
    /// Anything shorter than this is a click or a cough, not a word.
    private static let shortestTurnFrames = framesPerSecond * 3 / 10
    /// Whisper's window is 30 s. A turn that runs longer is cut at a breath
    /// before it gets there, so the end of it is never lost.
    private static let longestTurnFrames = framesPerSecond * 28
    /// Silence held back while waiting, so a turn that starts next has its pad.
    private static let quietKeptFrames = framesPerSecond

    private struct Track {
        var pending: [Float] = []
        /// Samples already handed off or dropped, which makes the position of
        /// `pending[0]` in the meeting a matter of arithmetic.
        var consumed = 0
        var lastText = ""
    }

    init(engine: WhisperEngine, formatter: TextFormatter) {
        self.engine = engine
        self.formatter = formatter
    }

    /// Marks the moment the meeting started. Audio that arrives with a time is
    /// placed against it.
    func begin(at date: Date) {
        work.async { self.origin = date }
    }

    /// Adds 16 kHz mono samples to a track. Safe to call from an audio thread.
    ///
    /// `time` is when the last of these samples was heard. Live capture passes
    /// it; a test feeding files faster than real time leaves it out, and the
    /// track is then taken to be continuous.
    func append(_ samples: [Float], speaker: Speaker, at time: Date? = nil) {
        guard !samples.isEmpty else { return }
        work.async {
            self.align(speaker, incoming: samples.count, at: time)
            self.tracks[speaker]?.pending.append(contentsOf: samples)
            self.cutIfReady(speaker, flushing: false)
        }
    }

    /// Keeps a track in step with the clock.
    ///
    /// Counting samples is exact until capture pauses, and capture does pause:
    /// a track comes up a moment after the meeting starts, and plugging in
    /// headphones rebuilds both the microphone and the system tap. Without
    /// this, everything said after such a gap would be stamped too early and
    /// woven into the wrong place in the conversation.
    private func align(_ speaker: Speaker, incoming: Int, at time: Date?) {
        guard let time, let origin, let track = tracks[speaker] else { return }
        let expected = Int(time.timeIntervalSince(origin) * Double(AudioAnalysis.sampleRate))
            - incoming
        let have = track.consumed + track.pending.count
        let gap = expected - have
        // The first buffer is placed exactly. After that, anything under half
        // a second is the ordinary lateness of an audio callback.
        let tolerance = have == 0 ? 0 : AudioAnalysis.sampleRate / 2
        guard gap > tolerance else { return }
        cutIfReady(speaker, flushing: true)
        tracks[speaker]?.consumed += gap
    }

    /// Decodes whatever is left and calls back, on the main queue, once every
    /// piece has been turned into text.
    func finish(completion: @escaping () -> Void) {
        work.async {
            self.cutIfReady(.me, flushing: true)
            self.cutIfReady(.them, flushing: true)
            if self.inFlight == 0 {
                DispatchQueue.main.async(execute: completion)
            } else {
                self.finishing = completion
            }
        }
    }

    // MARK: - Cutting

    /// What to do with the front of a track's pending audio.
    private struct Cut {
        /// Samples to decode, as a range of `pending`. Nil means nothing worth
        /// decoding was found in the part being dropped.
        var piece: Range<Int>?
        /// How many samples leave the front of `pending`.
        var drop: Int
    }

    private func cutIfReady(_ speaker: Speaker, flushing: Bool) {
        while let cut = nextCut(speaker, flushing: flushing), cut.drop > 0 {
            guard var track = tracks[speaker] else { return }
            if let range = cut.piece {
                let piece = Array(track.pending[range])
                let start = Double(track.consumed + range.lowerBound)
                    / Double(AudioAnalysis.sampleRate)
                decode(piece, speaker: speaker, start: start)
            }
            track.pending.removeFirst(min(cut.drop, track.pending.count))
            track.consumed += cut.drop
            tracks[speaker] = track
        }
    }

    /// Finds the next turn in a track: a run of speech with quiet on both
    /// sides. Cutting on turns and not on a clock is what lets the two tracks
    /// be woven back together in the order people actually spoke.
    private func nextCut(_ speaker: Speaker, flushing: Bool) -> Cut? {
        guard let track = tracks[speaker], !track.pending.isEmpty else { return nil }
        let energies = AudioAnalysis.frameEnergies(of: track.pending)
        let frames = energies.count
        guard frames > 0 else {
            return flushing ? Cut(piece: nil, drop: track.pending.count) : nil
        }
        let profile = AudioAnalysis.profile(fromEnergies: energies)
        let speech = profile.isLikelySilent
            ? [Bool](repeating: false, count: frames) : profile.speechFrames

        guard let first = speech.firstIndex(of: true) else {
            // Nothing but quiet. Let go of it, keeping a little in hand.
            if flushing { return Cut(piece: nil, drop: track.pending.count) }
            let spare = frames - Self.quietKeptFrames
            return spare > 0 ? Cut(piece: nil, drop: spare * Self.frame) : nil
        }
        let from = max(0, first - Self.padFrames)

        // Walk forward to the first pause long enough to end the turn.
        var quietSince: Int?
        var turnEnd: Int?
        var spoken = 0
        for index in first..<frames {
            if speech[index] {
                spoken += 1
                quietSince = nil
            } else {
                if quietSince == nil { quietSince = index }
                if let since = quietSince, index - since + 1 >= Self.pauseFrames {
                    turnEnd = since
                    break
                }
            }
        }

        if let turnEnd {
            let to = min(frames, turnEnd + Self.padFrames)
            let range = (from * Self.frame)..<(to * Self.frame)
            // A click or a cough: drop it without asking whisper, which would
            // answer with a polite invented sentence.
            return Cut(
                piece: spoken >= Self.shortestTurnFrames ? range : nil, drop: range.upperBound)
        }

        if flushing {
            let range = (from * Self.frame)..<track.pending.count
            return Cut(
                piece: spoken >= Self.shortestTurnFrames ? range : nil,
                drop: track.pending.count)
        }

        if frames - from >= Self.longestTurnFrames {
            // Still talking. Cut at a breath in the back half, or failing that
            // at the limit.
            let limit = (from + Self.longestTurnFrames) * Self.frame
            var cut = limit
            if let breath = AudioAnalysis.segmentBoundary(
                profile: profile, fromFrame: from + Self.longestTurnFrames / 2,
                minSpeechFrames: 0, minSilenceFrames: Self.framesPerSecond / 4,
                tailGuardFrames: 5),
               breath > from * Self.frame, breath <= limit {
                cut = breath
            }
            return Cut(piece: (from * Self.frame)..<cut, drop: cut)
        }

        // A turn in progress. Shed the quiet in front of it and wait.
        return from > 0 ? Cut(piece: nil, drop: from * Self.frame) : nil
    }

    // MARK: - Decoding

    private func decode(_ piece: [Float], speaker: Speaker, start: TimeInterval) {
        let seconds = Double(piece.count) / Double(AudioAnalysis.sampleRate)
        let profile = AudioAnalysis.profile(of: piece)

        // Most of a meeting track is the other person talking, which on this
        // track is silence. Silence is never sent to the decoder: it costs a
        // second of GPU and whisper answers it with an invented sentence.
        guard seconds >= 0.4, !profile.isLikelySilent else { return }

        if speaker == .them, !reportedSystemAudio {
            reportedSystemAudio = true
            DispatchQueue.main.async { self.onSystemAudioHeard?() }
        }

        inFlight += 1
        let context = tracks[speaker]?.lastText
        engine.transcribe(samples: piece, continuing: context) { [weak self] result in
            guard let self else { return }
            var entry: NoteEntry?
            if case .success(let transcription) = result, !transcription.definitelySilent {
                let text = self.formatter.format(
                    transcription.text, likelySilent: transcription.likelySilent)
                if !text.isEmpty {
                    entry = NoteEntry(
                        start: start, end: start + seconds, speaker: speaker, text: text)
                }
            }
            if let entry { self.onEntry?(entry) }
            self.work.async {
                if let entry { self.tracks[speaker]?.lastText = entry.text }
                self.inFlight -= 1
                if self.inFlight == 0, let done = self.finishing {
                    self.finishing = nil
                    DispatchQueue.main.async(execute: done)
                }
            }
        }
    }
}
