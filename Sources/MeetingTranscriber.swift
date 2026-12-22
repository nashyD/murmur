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
    /// Rejoins sentences whisper broke at a pause, as dictation does.
    private let mender: ((String) -> String)?
    private let work = DispatchQueue(label: "murmur.meeting", qos: .utility)

    private var tracks: [Speaker: Track] = [.me: Track(), .them: Track()]
    private var inFlight = 0
    private var origin: Date?
    private var finishing: (() -> Void)?
    private var closed = false

    /// A new entry is ready. Called on the main queue.
    var onEntry: ((NoteEntry) -> Void)?
    /// This many seconds of speech could not be transcribed. On the main queue.
    var onLost: ((TimeInterval) -> Void)?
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
    /// Anything shorter than this is a click or a knock, not a word.
    private static let shortestTurnFrames = framesPerSecond / 5
    /// Whisper's window is 30 s. A turn that runs longer is cut at a breath
    /// before it gets there, so the end of it is never lost.
    private static let longestTurnFrames = framesPerSecond * 28
    /// Silence held back while waiting, so a turn that starts next has its pad.
    private static let quietKeptFrames = framesPerSecond
    /// How much new audio is worth looking at. The system track arrives in
    /// slivers of a hundredth of a second, and a turn cannot end in one.
    private static let framesPerLook = framesPerSecond / 10

    private struct Track {
        var pending: [Float] = []
        /// The level of each whole frame in `pending`, measured once as it
        /// arrives. Measuring all of a long turn again for every sliver of
        /// audio kept a core busy for the length of a meeting.
        var energies: [Float] = []
        var framesSeen = 0
        /// Samples already handed off or dropped, which makes the position of
        /// `pending[0]` in the meeting a matter of arithmetic.
        var consumed = 0
        var lastText = ""
        /// The last piece ended because it was too long, not because the
        /// speaker stopped, so the next one carries on its sentence.
        var cutMidSpeech = false

        mutating func append(_ samples: [Float]) {
            pending.append(contentsOf: samples)
            let whole = pending.count / MeetingTranscriber.frame
            guard whole > energies.count else { return }
            let from = energies.count * MeetingTranscriber.frame
            energies += AudioAnalysis.frameEnergies(
                of: Array(pending[from..<(whole * MeetingTranscriber.frame)]))
        }

        /// `count` is a whole number of frames, or everything there is.
        mutating func drop(_ count: Int) {
            let count = min(count, pending.count)
            pending.removeFirst(count)
            energies.removeFirst(min(count / MeetingTranscriber.frame, energies.count))
            framesSeen = 0
            consumed += count
        }
    }

    init(
        engine: WhisperEngine, formatter: TextFormatter, mender: ((String) -> String)? = nil
    ) {
        self.engine = engine
        self.formatter = formatter
        self.mender = mender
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
            // Capture is told to stop without waiting for it, so a last sliver
            // can arrive after the end.
            guard !self.closed else { return }
            self.tracks[speaker]?.append(samples)
            guard let track = self.tracks[speaker],
                  track.energies.count - track.framesSeen >= Self.framesPerLook else { return }
            self.cutIfReady(speaker, flushing: false)
            if let count = self.tracks[speaker]?.energies.count {
                self.tracks[speaker]?.framesSeen = count
            }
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
            self.closed = true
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
        /// Made in the middle of speech, because the turn ran too long.
        var midSpeech = false
    }

    private func cutIfReady(_ speaker: Speaker, flushing: Bool) {
        while let cut = nextCut(speaker, flushing: flushing), cut.drop > 0 {
            guard let track = tracks[speaker] else { return }
            if let range = cut.piece {
                let piece = Array(track.pending[range])
                let start = Double(track.consumed + range.lowerBound)
                    / Double(AudioAnalysis.sampleRate)
                decode(piece, speaker: speaker, start: start, continues: track.cutMidSpeech)
                tracks[speaker]?.cutMidSpeech = cut.midSpeech
            }
            tracks[speaker]?.drop(cut.drop)
        }
    }

    /// Finds the next turn in a track: a run of speech with quiet on both
    /// sides. Cutting on turns and not on a clock is what lets the two tracks
    /// be woven back together in the order people actually spoke.
    private func nextCut(_ speaker: Speaker, flushing: Bool) -> Cut? {
        guard let track = tracks[speaker], !track.pending.isEmpty else { return nil }
        let energies = track.energies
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
            return Cut(piece: (from * Self.frame)..<cut, drop: cut, midSpeech: true)
        }

        // A turn in progress. Shed the quiet in front of it and wait.
        return from > 0 ? Cut(piece: nil, drop: from * Self.frame) : nil
    }

    // MARK: - Decoding

    /// - Parameter continues: the piece before this one was cut off mid-speech.
    private func decode(
        _ piece: [Float], speaker: Speaker, start: TimeInterval, continues: Bool
    ) {
        let seconds = Double(piece.count) / Double(AudioAnalysis.sampleRate)

        // `nextCut` only hands over stretches it found speech in, measured
        // against the quiet around them. They are not measured again here: on
        // its own a word is mostly loud, which is also what steady noise looks
        // like, and real replies were being thrown away for it.
        if speaker == .them, !reportedSystemAudio {
            reportedSystemAudio = true
            DispatchQueue.main.async { self.onSystemAudioHeard?() }
        }

        inFlight += 1
        run(Piece(
            samples: piece, speaker: speaker, start: start, seconds: seconds,
            continues: continues, context: tracks[speaker]?.lastText))
    }

    private struct Piece {
        let samples: [Float]
        let speaker: Speaker
        let start: TimeInterval
        let seconds: TimeInterval
        let continues: Bool
        let context: String?
        var isRetry = false
    }

    /// What whisper writes for a knock on the desk or a chair being moved,
    /// which in a meeting happens all the time. Nobody says any of these and
    /// nothing else, unlike "yes", "no" and "okay", which are answers.
    private static let emptyAlone: Set<String> = [
        "you", "the", "a", "and", "so", "i", "uh", "um", "mm", "hmm",
    ]

    static func saysNothing(_ text: String) -> Bool {
        emptyAlone.contains(text.lowercased().filter(\.isLetter))
    }

    private func run(_ piece: Piece) {
        engine.transcribe(samples: piece.samples, continuing: piece.context, lane: .meeting) {
            [weak self] result in
            guard let self else { return }
            var entry: NoteEntry?
            switch result {
            case .success(let transcription):
                let raw = self.mender?(transcription.text) ?? transcription.text
                let text = transcription.definitelySilent
                    ? "" : self.formatter.format(raw, likelySilent: transcription.likelySilent)
                if !text.isEmpty, !Self.saysNothing(text) {
                    entry = NoteEntry(
                        start: piece.start, end: piece.start + piece.seconds,
                        speaker: piece.speaker, text: text, continues: piece.continues)
                }
            case .failure(let error):
                Log.warn(String(
                    format: "meeting notes: %.1fs piece failed (%@)%@", piece.seconds,
                    error.message, piece.isRetry ? "; giving up on it" : "; trying it again"))
                if !piece.isRetry {
                    var again = piece
                    again.isRetry = true
                    self.run(again)
                    return
                }
                // Said out loud in the notes. A gap nobody mentions reads as a
                // silence that never happened.
                self.onLost?(piece.seconds)
            }
            if let entry { self.onEntry?(entry) }
            self.work.async {
                if let entry { self.tracks[piece.speaker]?.lastText = entry.text }
                self.inFlight -= 1
                if self.inFlight == 0, let done = self.finishing {
                    self.finishing = nil
                    DispatchQueue.main.async(execute: done)
                }
            }
        }
    }
}
