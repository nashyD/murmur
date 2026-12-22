import Accelerate
import Foundation

/// Energy-based voice activity detection over the 16 kHz mono stream.
///
/// Three jobs, all of which whisper does badly on its own:
///
/// 1. **Telling silence from speech.** Fed silence, whisper does not return
///    nothing. It returns a confident "Thank you." learned from subtitle
///    files. Knowing the audio was empty is what lets the formatter throw that
///    away without also throwing away a real one-word dictation.
/// 2. **Trimming.** Leading and trailing silence is where those hallucinations
///    come from, and it is also encoder time spent on nothing.
/// 3. **Segmenting.** A pause long enough to be a sentence boundary is a safe
///    place to cut the buffer and start transcribing the part before it while
///    the user keeps talking.
enum AudioAnalysis {

    static let sampleRate = 16000
    /// 20 ms. Short enough to place a boundary precisely, long enough that one
    /// glottal pulse does not read as a whole frame of speech.
    static let frameLength = 320

    /// Anything below this peak is a dead microphone or a muted room, not quiet
    /// speech. -50 dBFS.
    static let absoluteSilencePeak: Float = 0.0032

    struct Profile {
        /// Per-frame RMS, in order.
        let energies: [Float]
        /// RMS above which a frame counts as speech.
        let threshold: Float
        let noiseFloor: Float
        let peak: Float

        var frameCount: Int { energies.count }

        var speechFrames: [Bool] {
            energies.map { $0 >= threshold }
        }

        var speechRatio: Double {
            guard !energies.isEmpty else { return 0 }
            let count = energies.reduce(into: 0) { total, value in
                if value >= threshold { total += 1 }
            }
            return Double(count) / Double(energies.count)
        }

        /// True when the clip holds no plausible speech at all. Deliberately
        /// strict: the cost of being wrong is discarding something the user
        /// actually said.
        var isLikelySilent: Bool {
            if isDefinitelySilent { return true }
            if isStationary { return true }
            // A handful of frames over threshold is a door closing or a chair
            // creaking. Real speech, even one word, holds for longer than that.
            let speaking = energies.filter { $0 >= threshold }.count
            return speaking < 8   // 160 ms
        }

        /// The signal barely varies, so whatever it is, it is not someone
        /// talking.
        ///
        /// Catches loud stationary noise, which is the case a threshold derived
        /// from the clip's own levels cannot see: when the noise floor *is* the
        /// signal, every frame clears any threshold drawn relative to it.
        ///
        /// The cutoff was 4, from a bench measurement that put speech at a p95/p15
        /// ratio around 33 and room tone at 1.1. Live dictation says otherwise:
        /// real utterances that decoded to 17-29 characters came back at 2.4,
        /// 2.5, 2.9, 3.0, 3.1 and 3.9, and the two that survived sat at 4.0 and
        /// 5.8. The old cutoff ran straight through the middle of that. The bench
        /// figure came from clips that still had their leading and trailing
        /// silence; a short, dense, AGC-flattened utterance from a laptop mic has
        /// nowhere near that spread.
        ///
        /// 1.5 keeps the separation that is actually supported by both sets of
        /// measurements (room tone at 1.1 below it, the quietest observed real
        /// speech at 2.4 above it), and nothing here is allowed to discard a
        /// transcript on its own any more.
        var isStationary: Bool {
            peak / max(noiseFloor, 1e-9) < 1.5
        }

        /// Nothing in the clip is loud enough to be audible speech at any gain,
        /// judged on absolute level rather than on the clip's own dynamics.
        ///
        /// Separate from `isLikelySilent` because this one is safe to act on
        /// without asking the model: there is no decode of this audio that could
        /// have returned anything real.
        var isDefinitelySilent: Bool {
            peak < AudioAnalysis.absoluteSilencePeak
        }
    }

    /// Builds the energy profile and picks a threshold from the clip's own
    /// dynamics, so a quiet room and a busy café both work without a setting.
    static func profile(of samples: [Float]) -> Profile {
        let energies = frameEnergies(of: samples)
        return profile(fromEnergies: energies)
    }

    static func profile(fromEnergies energies: [Float]) -> Profile {
        guard !energies.isEmpty else {
            return Profile(energies: [], threshold: absoluteSilencePeak, noiseFloor: 0, peak: 0)
        }

        let sorted = energies.sorted()
        // p05 rather than p15: a dense two-second utterance with no real pause in
        // it has less than 15% silence, so p15 lands on speech and the whole
        // scale shifts up underneath everything derived from it.
        let noiseFloor = percentile(sorted, 0.05)
        let peak = percentile(sorted, 0.95)

        // A third of the way from the floor up to the voice, in dB.
        //
        // The interpolation is in the log domain for two reasons. Speech energy
        // is distributed that way, so a fixed fraction means the same thing at
        // any recording level. And it cannot produce a threshold outside
        // [floor, peak], which the previous formula could and did: it took
        // `max(dynamic, noiseFloor * 2.5)`, and on any clip whose p95/p05 ratio
        // was under 2.5 that put the bar above the loudest frame in the clip.
        // Zero frames then cleared it, the clip read as pure silence however
        // loudly it had been spoken into, and the transcript was discarded. Six
        // real dictations were lost that way in one session.
        let floorDb = 20 * log10(max(noiseFloor, 1e-9))
        let peakDb = 20 * log10(max(peak, 1e-9))
        let thresholdDb = floorDb + 0.35 * max(0, peakDb - floorDb)
        let threshold = max(powf(10, thresholdDb / 20), absoluteSilencePeak)

        return Profile(
            energies: energies, threshold: threshold, noiseFloor: noiseFloor, peak: peak)
    }

    /// RMS per fixed-length frame. A trailing partial frame is dropped rather
    /// than measured against a shorter window.
    static func frameEnergies(of samples: [Float]) -> [Float] {
        let count = samples.count / frameLength
        guard count > 0 else { return [] }

        var energies = [Float](repeating: 0, count: count)
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for index in 0..<count {
                var rms: Float = 0
                vDSP_rmsqv(base + index * frameLength, 1, &rms, vDSP_Length(frameLength))
                energies[index] = rms
            }
        }
        return energies
    }

    // MARK: - Trimming

    /// Drops silence from both ends, keeping a short pad so the first consonant
    /// and the last syllable are not clipped.
    ///
    /// Returns the original samples untouched when there is nothing confidently
    /// identifiable as speech. Being wrong here means handing whisper an empty
    /// buffer and losing the dictation, which is far worse than one wasted
    /// encoder pass.
    static func trimmingSilence(
        _ samples: [Float], profile: Profile, pad: TimeInterval = 0.20
    ) -> [Float] {
        guard !profile.energies.isEmpty else { return samples }

        let speech = profile.speechFrames
        guard let first = speech.firstIndex(of: true),
              let last = speech.lastIndex(of: true) else {
            return samples
        }

        let padFrames = max(1, Int(pad * Double(sampleRate)) / frameLength)
        let startFrame = max(0, first - padFrames)
        let endFrame = min(profile.frameCount, last + padFrames + 1)

        let start = startFrame * frameLength
        let end = min(samples.count, endFrame * frameLength)
        guard end > start else { return samples }

        return Array(samples[start..<end])
    }

    // MARK: - Gain

    /// Target peak for a normalized clip. Short of clipping, with room for the
    /// transients normalization is measured across.
    private static let targetPeak: Float = 0.35
    /// Ceiling on how much a quiet clip is scaled. Past this the noise floor is
    /// amplified into something whisper tries to transcribe.
    private static let maxGain: Float = 8

    /// Scales a quiet recording up toward a usable level.
    ///
    /// Laptop mics at arm's length and headsets worn loose both land 15-20 dB
    /// below what whisper was trained on, and the accuracy cost of that is
    /// larger than anything the decoder settings can recover.
    static func normalizingGain(_ samples: [Float], profile: Profile) -> [Float] {
        guard !samples.isEmpty, !profile.isLikelySilent else { return samples }

        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buffer.count))
        }
        guard peak > 0, peak < targetPeak else { return samples }

        let gain = min(targetPeak / peak, maxGain)
        guard gain > 1.05 else { return samples }

        var scaled = samples
        var factor = gain
        scaled.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_vsmul(base, 1, &factor, base, 1, vDSP_Length(buffer.count))
        }
        return scaled
    }

    // MARK: - Segmenting

    /// Finds a safe place to cut the buffer so everything before it can be
    /// transcribed while the user keeps talking.
    ///
    /// A cut is only safe in the middle of a long enough pause, since cutting mid-word
    /// costs a word at each side of the join. Returns a sample index, or nil when
    /// no pause qualifies yet.
    ///
    /// - Parameters:
    ///   - fromFrame: where to start looking, so already-emitted audio is skipped.
    ///   - minSpeechFrames: how much speech must precede the pause for the cut to
    ///     be worth making.
    ///   - minSilenceFrames: how long the pause must be.
    ///   - tailGuardFrames: how much of the newest audio to leave alone. The user
    ///     may be mid-breath rather than finished, and the tail is the part most
    ///     likely to still be growing.
    static func segmentBoundary(
        profile: Profile,
        fromFrame: Int,
        minSpeechFrames: Int,
        minSilenceFrames: Int,
        tailGuardFrames: Int
    ) -> Int? {
        let speech = profile.speechFrames
        let searchEnd = speech.count - tailGuardFrames
        guard fromFrame >= 0, searchEnd > fromFrame else { return nil }

        var spokenFrames = 0
        var silenceRunStart: Int?

        for index in fromFrame..<searchEnd {
            if speech[index] {
                // A pause only counts once enough has been said before it.
                if let start = silenceRunStart, index - start >= minSilenceFrames,
                   spokenFrames >= minSpeechFrames {
                    return cutIndex(silenceStart: start, silenceEnd: index)
                }
                spokenFrames += 1
                silenceRunStart = nil
            } else if silenceRunStart == nil {
                silenceRunStart = index
            }
        }

        // A pause that runs to the edge of the search window also qualifies, as
        // long as it is long enough on its own.
        if let start = silenceRunStart, searchEnd - start >= minSilenceFrames,
           spokenFrames >= minSpeechFrames {
            return cutIndex(silenceStart: start, silenceEnd: searchEnd)
        }
        return nil
    }

    /// When a dictation that is still being recorded may be cut, and where.
    ///
    /// The first version of streaming cut at every 0.45 s pause. People pause
    /// that long in the middle of a sentence all the time, and whisper, handed
    /// "the punctuation" on its own, writes "The punctuation." So a sentence
    /// spoken with two thinking pauses came back as three sentences. Decoding
    /// time is nearly flat up to fifteen seconds of audio, which means those
    /// early cuts bought no speed either. So: leave short dictations whole, and
    /// cut long ones rarely, at the pause most likely to be the end of a
    /// sentence.
    struct StreamingCut {
        /// Nothing is cut until this much audio is waiting to be transcribed.
        var minimumWaiting: TimeInterval = 10
        /// A pause this long is probably the end of a sentence, and is taken as
        /// soon as enough audio is waiting.
        var sentencePause: TimeInterval = 0.8
        /// Past this much waiting audio, stop holding out for a sentence end
        /// and take the longest ordinary pause there is.
        var patience: TimeInterval = 14
        var ordinaryPause: TimeInterval = 0.45
        /// Past this, someone is talking without drawing breath, and any gap
        /// between words will do.
        var urgency: TimeInterval = 22
        var shortestPause: TimeInterval = 0.25
        /// No piece is shorter than this. Whisper punctuates what it can hear,
        /// and it needs a clause or two to hear a sentence.
        var minimumPiece: TimeInterval = 4
        /// How much of the newest audio to leave alone. The speaker may be
        /// drawing breath, and the newest pause is still growing.
        var tailGuard: TimeInterval = 0.35

        static let standard = StreamingCut()
    }

    /// The sample index to cut at, or nil when it is better to keep waiting.
    ///
    /// Of the pauses that qualify, the longest wins: the long ones are where
    /// sentences end.
    static func streamingBoundary(
        profile: Profile, fromFrame: Int, policy: StreamingCut = .standard
    ) -> Int? {
        let speech = profile.speechFrames
        let framesPerSecond = Double(sampleRate) / Double(frameLength)
        let searchEnd = speech.count - Int(policy.tailGuard * framesPerSecond)
        guard fromFrame >= 0, searchEnd > fromFrame else { return nil }

        let waiting = Double(speech.count - fromFrame) / framesPerSecond
        guard waiting >= policy.minimumWaiting else { return nil }

        let requiredPause: TimeInterval
        if waiting >= policy.urgency {
            requiredPause = policy.shortestPause
        } else if waiting >= policy.patience {
            requiredPause = policy.ordinaryPause
        } else {
            requiredPause = policy.sentencePause
        }
        let requiredFrames = max(1, Int(requiredPause * framesPerSecond))
        let earliestCut = fromFrame + Int(policy.minimumPiece * framesPerSecond)
        let minimumSpeech = Int(1.5 * framesPerSecond)

        var best: (start: Int, end: Int)?
        var spokenFrames = 0
        var silenceRunStart: Int?

        func consider(_ start: Int, _ end: Int) {
            let length = end - start
            guard length >= requiredFrames,
                  spokenFrames >= minimumSpeech,
                  start + length / 2 >= earliestCut else { return }
            if let current = best, current.end - current.start >= length { return }
            best = (start, end)
        }

        for index in fromFrame..<searchEnd {
            if speech[index] {
                if let start = silenceRunStart { consider(start, index) }
                spokenFrames += 1
                silenceRunStart = nil
            } else if silenceRunStart == nil {
                silenceRunStart = index
            }
        }
        if let start = silenceRunStart { consider(start, searchEnd) }

        guard let best else { return nil }
        return cutIndex(silenceStart: best.start, silenceEnd: best.end)
    }

    // MARK: - Pauses

    /// Quiet this long after speech is worth starting a decode over. It is the
    /// 0.2 s of quiet that trimming keeps, so the audio decoded early is the
    /// audio that would have been decoded anyway. Any shorter and the gaps
    /// between words count: over 60 test clips 0.16 s threw away three times as
    /// many decodes as this does.
    static let pauseFrames = 10
    /// Speech this short after a pause is a click or a breath. The mouse button
    /// that ends a dictation makes one.
    static let blipFrames = 2
    /// Less speech than this and there is nothing to decode yet.
    private static let speechBeforePause = 15

    /// True when the clip has speech in it and ends in a pause.
    static func endsInPause(_ profile: Profile) -> Bool {
        guard profile.frameCount > pauseFrames, !profile.isLikelySilent else { return false }
        guard !profile.energies.suffix(pauseFrames).contains(where: { $0 >= profile.threshold })
        else { return false }
        return profile.energies.reduce(0) { $0 + ($1 >= profile.threshold ? 1 : 0) }
            >= speechBeforePause
    }

    /// Whether two endings of the same clip hold the same speech: nothing but
    /// quiet, or a blip, lies between them.
    static func sameSpeech(_ profile: Profile, endingAt first: Int, or second: Int) -> Bool {
        let from = max(0, min(first, second))
        let to = min(profile.frameCount, max(first, second))
        guard from < to else { return true }
        let spoken = profile.energies[from..<to].reduce(0) {
            $0 + ($1 >= profile.threshold ? 1 : 0)
        }
        return spoken <= blipFrames
    }

    // MARK: - Cutting

    /// Cuts in the middle of the pause, so both sides keep a margin of silence
    /// and neither ends on a clipped syllable.
    private static func cutIndex(silenceStart: Int, silenceEnd: Int) -> Int {
        let midpoint = silenceStart + (silenceEnd - silenceStart) / 2
        return midpoint * frameLength
    }

    // MARK: - Helpers

    /// `sorted` must already be ascending.
    private static func percentile(_ sorted: [Float], _ fraction: Double) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let index = Int((Double(sorted.count - 1) * fraction).rounded())
        return sorted[min(max(index, 0), sorted.count - 1)]
    }
}
