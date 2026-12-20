import Foundation

/// What a single decode produced, along with the evidence needed to judge it.
struct Transcription {
    let text: String
    /// The audio looks like silence. A heuristic, and one that has been wrong in
    /// both directions, so it may only ever *narrow* what counts as a
    /// hallucination. It decides whether a bare "Thank you." is a dictation or
    /// an artifact. It must never be the reason a whole transcript is dropped.
    let likelySilent: Bool
    /// Nothing in the clip reached the threshold of audibility, so there is no
    /// decode of it that could have come from the user. This is measured on
    /// absolute level rather than on the clip's own dynamics, which is what
    /// makes it safe to act on: it is the one silence signal allowed to discard
    /// text outright.
    let definitelySilent: Bool
    let audioSeconds: Double
    let elapsed: TimeInterval

    var realtimeFactor: Double {
        elapsed > 0 ? audioSeconds / elapsed : 0
    }
}

/// Wraps a whisper.cpp context that is in memory while it is being used and
/// released when it is not.
///
/// The model is ~1.6 GB. It is loaded at launch, kept while dictations are
/// coming, and freed after `modelIdleMinutes` without one (or sooner if macOS
/// reports memory pressure). The next key-down reads it back in while the user
/// is still talking, so the wait lands on the part of a dictation that was
/// going to take a few seconds anyway.
///
/// Releasing it is also what fixes the slow first dictation after a break. An
/// idle model is not free to keep: ggml only holds its Metal buffers resident
/// for three minutes after the last decode, and after that macOS compresses or
/// swaps them. Decoding against paged-out weights measured 5-16 s in real use.
/// Reading the file again is faster than that, and a model that is still in
/// memory but has gone cold is warmed by a throwaway decode on key-down.
final class WhisperEngine {
    /// Everything below is confined to `queue` unless it says otherwise.
    private var ctx: OpaquePointer?
    private let queue = DispatchQueue(label: "com.murmur.whisper", qos: .userInitiated)
    private var config: Config

    /// The model file loaded at least once, so a dictation can start. Stays
    /// true while the model is resting out of memory. Read from the main thread.
    private(set) var isReady = false
    private(set) var loadError: String?
    /// The weights are in memory right now. Read from the main thread.
    private(set) var isLoaded = false
    /// Runs on the main queue whenever `isLoaded` flips.
    var onLoadedChange: ((Bool) -> Void)?

    private var lastUse = Date.distantPast
    /// A freshly loaded model has never run its graph, and the first pass
    /// through it pays for Metal pipeline setup.
    private var needsWarmUp = false
    private var idleTimer: DispatchSourceTimer?
    private var pressureSource: DispatchSourceMemoryPressure?

    /// Read from whisper's abort callback on the compute thread, written from
    /// wherever a cancel comes in. `OSAtomic`-free because a torn read of a
    /// boolean here can only ever cost one extra graph node.
    private let cancelFlag = CancellationFlag()
    /// Set once on the way out. Work still queued behind it is skipped.
    private let stopping = CancellationFlag()
    /// Lets a real decode push a warm-up out of its way.
    private let warmUpGate = WarmUpGate()

    /// A model that has sat this long may have lost its residency (ggml drops
    /// it at 180 s), so the next key-down runs a warm-up.
    private static let warmUpAfterIdle: TimeInterval = 120
    /// Under memory pressure the model goes once it has been unused this long.
    private static let pressureUnloadAfterIdle: TimeInterval = 30

    init(config: Config) {
        self.config = config
        startIdleMonitor()
    }

    /// Picks up a reloaded config for the next decode. The model path is the
    /// one thing this does not cover: a new path needs a new engine.
    func apply(_ config: Config) {
        queue.async { [weak self] in self?.config = config }
    }

    // MARK: - Loading

    /// Routes whisper's own logging into the app log instead of stderr, where it
    /// was drowning the launchd log in 60 lines of Metal capability dumps per
    /// launch and burying anything worth reading.
    static func captureLibraryLogging() {
        whisper_log_set({ level, text, _ in
            guard let text else { return }
            let message = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return }
            // ggml_log_level: DEBUG 1, INFO 2, WARN 3, ERROR 4.
            switch level.rawValue {
            case 4: Log.error("whisper: \(message)")
            case 3: Log.warn("whisper: \(message)")
            // Model-load capability dumps are the bulk of this and are only
            // interesting when something is wrong, so INFO lands on debug: kept
            // in the file, kept out of the diagnostics the user pastes into a
            // bug report.
            default: Log.debug("whisper: \(message)")
            }
        }, nil)
    }

    /// Loads the model off the main thread. `completion` runs on the main queue.
    func load(completion: @escaping (Result<Void, MurmurError>) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopping.isCancelled else { return }
            let result = self.loadLocked()
            DispatchQueue.main.async { completion(result) }
            // After the completion is on its way, so the app says "Ready" as
            // soon as it is true and the warm-up happens behind that.
            if case .success = result { self.warmUpLocked(reason: "launch") }
        }
    }

    /// Call when a dictation starts. Brings the model back if it was resting
    /// and warms it if it has gone cold, on the engine's own queue, so the
    /// decode that follows finds it ready. Costs nothing when it is already hot.
    func prepare() {
        queue.async { [weak self] in
            guard let self, !self.stopping.isCancelled else { return }
            let wasLoaded = self.ctx != nil
            guard case .success = self.loadLocked() else { return }

            let idle = Date().timeIntervalSince(self.lastUse)
            if self.needsWarmUp {
                self.warmUpLocked(reason: wasLoaded ? "first use" : "reload")
            } else if idle >= Self.warmUpAfterIdle {
                self.warmUpLocked(reason: String(format: "idle %.0fs", idle))
            }
            // A long silent hold must not look like an idle model.
            self.lastUse = Date()
        }
    }

    /// Reads the model in if it is not there. Must run on `queue`.
    private func loadLocked() -> Result<Void, MurmurError> {
        if ctx != nil { return .success(()) }

        guard FileManager.default.fileExists(atPath: config.modelPath) else {
            let message = "Model not found at \(config.modelPath)"
            loadError = message
            Log.error(message)
            return .failure(.modelMissing(message))
        }

        let started = Date()
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true

        let created = config.modelPath.withCString { path in
            whisper_init_from_file_with_params(path, params)
        }

        guard let created else {
            let message = "whisper failed to initialize the model"
            loadError = message
            Log.error(message)
            return .failure(.modelLoadFailed(message))
        }

        ctx = created
        isReady = true
        loadError = nil
        needsWarmUp = true
        lastUse = Date()
        Log.info(String(
            format: "model ready in %.1fs (%@)",
            Date().timeIntervalSince(started),
            (config.modelPath as NSString).lastPathComponent))
        setLoaded(true)
        return .success(())
    }

    /// Frees the model. Must run on `queue`, which is what guarantees no decode
    /// is in the middle of using it.
    private func unloadLocked(reason: String) {
        guard let ctx else { return }
        whisper_free(ctx)
        self.ctx = nil
        Log.info("model released (\(reason)); the next dictation reads it back in")
        setLoaded(false)
    }

    /// Frees the model now, once anything already queued has finished. The
    /// next dictation reads it back in.
    func release(reason: String = "requested", completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            self?.unloadLocked(reason: reason)
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    /// Runs after everything queued so far, on the main queue. Lets a caller
    /// wait for a `prepare()` to land.
    func whenIdle(_ work: @escaping () -> Void) {
        queue.async { DispatchQueue.main.async(execute: work) }
    }

    private func setLoaded(_ loaded: Bool) {
        isLoaded = loaded
        DispatchQueue.main.async { [weak self] in self?.onLoadedChange?(loaded) }
    }

    // MARK: - Warm-up

    /// Runs the whole graph once over a second of quiet so the weights are in
    /// physical memory and Metal has built its pipelines before real audio
    /// arrives. The output is thrown away. Must run on `queue`.
    ///
    /// It gives way the moment a real decode is waiting: that decode touches
    /// the same memory, so finishing the warm-up first would only add to it.
    private func warmUpLocked(reason: String) {
        guard let ctx, !warmUpGate.shouldAbort, !stopping.isCancelled else {
            needsWarmUp = false
            return
        }

        let started = Date()
        // Faint noise, not digital zero: a zero buffer can short-circuit parts
        // of the front end, and the point is to run everything.
        var seed: UInt32 = 0x9E37_79B9
        let audio: [Float] = (0..<AudioAnalysis.sampleRate).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
        }

        // The same search, the same vocabulary prompt and the same encoder
        // window as a real dictation. An earlier version warmed up with a plain
        // greedy pass, which left the beam-search buffers unallocated and five
        // Metal kernels uncompiled, and the first real dictation after every
        // start paid for them: 4.0 s to decode 1.2 s of speech, measured.
        let prompt = decoderPrompt(continuing: nil)
        var params = self.params(promptLength: prompt.count, audioSeconds: 1)
        // One pass and a handful of tokens. The fallback ladder exists to
        // rescue a bad transcript, and there is no transcript here to rescue.
        params.temperature_inc = 0.0
        params.single_segment = true
        params.max_tokens = 8
        params.abort_callback_user_data = Unmanaged.passUnretained(warmUpGate).toOpaque()
        params.abort_callback = { userData in
            guard let userData else { return false }
            return Unmanaged<WarmUpGate>.fromOpaque(userData).takeUnretainedValue().shouldAbort
        }

        let status: Int32 = prompt.withCString { promptPointer in
            config.language.withCString { languagePointer in
                params.language = languagePointer
                params.initial_prompt = promptPointer
                return audio.withUnsafeBufferPointer { buffer in
                    whisper_full(ctx, params, buffer.baseAddress, Int32(buffer.count))
                }
            }
        }

        needsWarmUp = false
        lastUse = Date()
        Log.info(String(
            format: "warm-up %.2fs (%@)%@",
            Date().timeIntervalSince(started), reason,
            status == 0 ? "" : ", cut short by a real decode"))
    }

    // MARK: - Releasing memory

    private func startIdleMonitor() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(10))
        timer.setEventHandler { [weak self] in
            guard let self, self.ctx != nil, self.config.modelIdleMinutes > 0 else { return }
            let idle = Date().timeIntervalSince(self.lastUse)
            if idle >= Double(self.config.modelIdleMinutes) * 60 {
                self.unloadLocked(reason: String(format: "idle %.0f min", idle / 60))
            }
        }
        timer.resume()
        idleTimer = timer

        // The handler runs on `queue`, so it can never fire in the middle of a
        // decode; a decode in flight simply finishes first and resets the clock.
        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: queue)
        pressure.setEventHandler { [weak self] in
            guard let self, self.ctx != nil, self.config.unloadUnderMemoryPressure else { return }
            let idle = Date().timeIntervalSince(self.lastUse)
            if idle >= Self.pressureUnloadAfterIdle {
                self.unloadLocked(reason: "memory pressure")
            }
        }
        pressure.resume()
        pressureSource = pressure
    }

    // MARK: - Transcription

    /// Transcribes 16 kHz mono float samples. `completion` runs on the main queue.
    ///
    /// - Parameter continuing: text already transcribed for this same dictation.
    ///   Streaming splits an utterance at a pause and decodes the halves
    ///   separately; handing the earlier half to the decoder as context is what
    ///   keeps the join from reading like two unrelated sentences.
    func transcribe(
        samples: [Float],
        continuing previousText: String? = nil,
        completion: @escaping (Result<Transcription, MurmurError>) -> Void
    ) {
        // Raised before the hop to the queue, so a warm-up already running
        // there sees it and steps aside.
        warmUpGate.enter()
        queue.async { [weak self] in
            guard let self else { return }
            self.warmUpGate.leave()
            guard !self.stopping.isCancelled else { return }

            // Normally `prepare()` has already done this at key-down. This is
            // the net under it: a decode never fails because the model happened
            // to be resting.
            if case .failure(let error) = self.loadLocked() {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            guard let ctx = self.ctx else {
                DispatchQueue.main.async { completion(.failure(.notReady)) }
                return
            }
            let outcome = self.runDecode(ctx: ctx, samples: samples, previousText: previousText)
            self.needsWarmUp = false
            self.lastUse = Date()
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    private func runDecode(
        ctx: OpaquePointer, samples: [Float], previousText: String?
    ) -> Result<Transcription, MurmurError> {
        let started = Date()
        let rawSeconds = Double(samples.count) / Double(AudioAnalysis.sampleRate)

        // Measure before touching the samples: gain would move the thresholds
        // and trimming would remove the very silence being judged.
        let profile = AudioAnalysis.profile(of: samples)

        // Nothing audible happened. Whisper does not answer that with silence.
        // It answers it with "Thank you.", confidently, and reports a *low*
        // no-speech probability while doing so. Not decoding at all is both the
        // correct answer and the fast one.
        if profile.isDefinitelySilent {
            Log.debug(String(format: "skipped decode: %.1fs of silence", rawSeconds))
            return .success(Transcription(
                text: "", likelySilent: true, definitelySilent: true,
                audioSeconds: rawSeconds,
                elapsed: Date().timeIntervalSince(started)))
        }

        var audio = samples

        if config.trimSilence, !profile.isLikelySilent {
            audio = AudioAnalysis.trimmingSilence(audio, profile: profile)
        }
        if config.autoGain {
            audio = AudioAnalysis.normalizingGain(audio, profile: profile)
        }

        // Whisper's encoder works on a 30 s window and pads internally, but a
        // clip under a second lands almost entirely inside the convolution's
        // edge effects. Pad with a little silence rather than reject it.
        let minimumSamples = AudioAnalysis.sampleRate
        if audio.count < minimumSamples {
            audio.append(
                contentsOf: [Float](repeating: 0, count: minimumSamples - audio.count))
        }

        let prompt = decoderPrompt(continuing: previousText)
        cancelFlag.reset()

        var params = self.params(
            promptLength: prompt.count,
            audioSeconds: Double(audio.count) / Double(AudioAnalysis.sampleRate))

        let decoded: DecodeOutput = prompt.withCString { promptPointer in
            self.config.language.withCString { languagePointer in
                params.language = languagePointer
                params.initial_prompt = promptPointer
                params.abort_callback_user_data = self.cancelFlag.pointer
                params.abort_callback = { userData in
                    guard let userData else { return false }
                    return CancellationFlag.isCancelled(userData)
                }

                let status = audio.withUnsafeBufferPointer { buffer in
                    whisper_full(ctx, params, buffer.baseAddress, Int32(buffer.count))
                }
                guard status == 0 else { return DecodeOutput(failed: true) }

                var pieces: [String] = []
                var noSpeechProbability: Float = 0
                let segments = whisper_full_n_segments(ctx)
                for index in 0..<segments {
                    if let cString = whisper_full_get_segment_text(ctx, index) {
                        pieces.append(String(cString: cString))
                    }
                    noSpeechProbability = max(
                        noSpeechProbability,
                        whisper_full_get_segment_no_speech_prob(ctx, index))
                }
                return DecodeOutput(
                    text: pieces.joined(),
                    noSpeechProbability: segments > 0 ? noSpeechProbability : 1)
            }
        }

        if cancelFlag.isCancelled {
            return .failure(.cancelled)
        }
        if decoded.failed {
            Log.error("whisper_full failed on \(String(format: "%.1f", rawSeconds))s of audio")
            return .failure(.transcriptionFailed)
        }

        var text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = Self.strippingPromptEcho(text, prompt: prompt)

        // The energy measurement decides; the model may only add silence, never
        // deny it.
        //
        // Worth knowing before trusting the second term: across a soak of
        // ambient-only recordings, `no_speech_prob` came back 0.00 every time,
        // including on the clips where whisper invented 64 characters out of
        // room tone. It is kept as a belt-and-braces upper bound, but it has
        // never once been the thing that fired. Do not weaken the energy test on
        // the assumption that this is backing it up.
        let likelySilent = profile.isLikelySilent || decoded.noSpeechProbability >= 0.9

        let elapsed = Date().timeIntervalSince(started)
        let result = Transcription(
            text: text,
            likelySilent: likelySilent,
            definitelySilent: profile.isDefinitelySilent,
            audioSeconds: rawSeconds,
            elapsed: elapsed)

        // peak and floor are logged raw because every calibration mistake in this
        // file so far has come from guessing at them instead of reading them off
        // real dictations.
        Log.info(String(
            format: "decoded %.1fs in %.2fs (%.1fx) beam=%d silent=%@ mute=%@ nsp=%.2f "
                + "dyn=%.1f peak=%.4f floor=%.4f chars=%d",
            rawSeconds, elapsed, result.realtimeFactor, max(config.beamSize, 1),
            likelySilent ? "yes" : "no", profile.isDefinitelySilent ? "yes" : "no",
            decoded.noSpeechProbability,
            profile.peak / max(profile.noiseFloor, 1e-9),
            profile.peak, profile.noiseFloor, text.count))

        return .success(result)
    }

    private struct DecodeOutput {
        var text: String = ""
        var noSpeechProbability: Float = 0
        var failed: Bool = false
    }

    // MARK: - Decoder configuration

    /// Shortened encoder context for clips that fit inside it comfortably.
    ///
    /// Chosen by sweeping 512…1500 against the sample set. 1024 reproduced the
    /// full-context transcript exactly while cutting 25-38% off the decode.
    /// Every value below it did not just lose accuracy, it went unstable.
    /// 896 and 640 both fell into repetition loops ("ask me, ask me, ask me")
    /// which then triggered whisper's temperature fallback, so the "faster"
    /// setting was measurably *slower* as well as wrong.
    private static let shortAudioContext: Int32 = 1024
    /// 1024 encoder positions cover about 20.5 s. Staying well inside that keeps
    /// the trailing silence the model uses to decide an utterance has ended.
    private static let shortAudioCeiling = 15.0

    private func params(promptLength: Int, audioSeconds: Double) -> whisper_full_params {
        // Beam search costs roughly 2-3x greedy and buys back proper nouns and
        // short-utterance accuracy. At 13x realtime there is room for it.
        let useBeam = config.beamSize >= 2
        var params = whisper_full_default_params(
            useBeam ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
        if useBeam {
            params.beam_search.beam_size = Int32(config.beamSize)
        } else {
            params.greedy.best_of = 2
        }

        params.print_realtime = false
        params.print_progress = false
        params.print_timestamps = false
        params.print_special = false
        params.translate = false
        params.no_context = true       // each dictation is independent
        params.single_segment = false
        params.no_timestamps = true
        params.suppress_blank = true
        params.suppress_nst = true     // drop non-speech tokens
        params.temperature = 0.0
        params.detect_language = false

        // Fallback ladder. A decode that comes back incoherent (high entropy) or
        // unconfident (low logprob) is retried warmer instead of being handed
        // over as the answer.
        params.temperature_inc = 0.2
        params.entropy_thold = 2.4
        params.logprob_thold = -1.0
        params.no_speech_thold = 0.6

        // The prompt is worth its context only if it is short. Whisper keeps the
        // last 224 tokens and starts dropping the vocabulary if the running
        // transcript crowds it out.
        params.n_max_text_ctx = promptLength > 0 ? 224 : 16384

        // The encoder always runs over a padded 30 s window, so a four second
        // dictation costs exactly as much as a thirty second one. Trimming the
        // context to something a short clip fits inside is what makes the common
        // case fast, and the common case is nearly all of them.
        if config.dynamicAudioContext, audioSeconds <= Self.shortAudioCeiling {
            params.audio_ctx = Self.shortAudioContext
        }

        // Two cores left for the audio thread and the UI, so a decode cannot
        // starve the very recording that follows it.
        params.n_threads = Int32(
            max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        return params
    }

    /// Vocabulary first, then the tail of what has already been said in this
    /// same dictation.
    private func decoderPrompt(continuing previousText: String?) -> String {
        let vocabulary = config.vocabularyPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let previousText, !previousText.isEmpty else { return vocabulary }

        // Roughly 60 tokens of context, enough to carry a sentence across a
        // segment boundary, short enough to leave the vocabulary intact.
        let tail = String(previousText.suffix(280))
        return vocabulary.isEmpty ? tail : vocabulary + " " + tail
    }

    /// Whisper sometimes emits its own initial prompt as the transcript. It
    /// happens on near-silence, and it is the single worst failure the app can
    /// have: a full paragraph of client names pasted into whatever had focus.
    static func strippingPromptEcho(_ text: String, prompt: String) -> String {
        guard !prompt.isEmpty, !text.isEmpty else { return text }

        let normalizedPrompt = normalizeForComparison(prompt)
        guard normalizedPrompt.count > 12 else { return text }
        let normalizedText = normalizeForComparison(text)

        if normalizedText == normalizedPrompt { return "" }

        // A partial echo shows up as a long verbatim run of the prompt's opening.
        // Compare on a prefix so a truncated echo is still caught.
        let probeLength = min(normalizedPrompt.count, 48)
        let probe = String(normalizedPrompt.prefix(probeLength))
        if normalizedText.hasPrefix(probe) {
            Log.warn("dropped a transcript that echoed the vocabulary prompt")
            return ""
        }
        return text
    }

    private static func normalizeForComparison(_ input: String) -> String {
        let mapped = input.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(mapped)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    // MARK: - Lifecycle

    /// Asks an in-flight decode to stop. The abort callback is checked between
    /// graph nodes, so this lands within milliseconds.
    func cancelCurrent() {
        cancelFlag.cancel()
    }

    /// Releases the model before the process tears down.
    ///
    /// ggml's Metal backend is destroyed by a static destructor at exit and
    /// asserts if any residency sets are still live. Since the engine is owned
    /// by the app delegate, which is never deallocated, `deinit` does not run
    /// in time, so the context has to be freed explicitly on the way out.
    func shutdown() {
        // Abort first. Without this, quitting mid-dictation blocked the main
        // thread on `queue.sync` until the decode finished, and macOS killed the
        // app for not responding to the quit event.
        stopping.cancel()
        cancelFlag.cancel()
        warmUpGate.abortAll()
        idleTimer?.cancel()
        pressureSource?.cancel()
        queue.sync {
            if let ctx {
                whisper_free(ctx)
                self.ctx = nil
            }
            isReady = false
            isLoaded = false
        }
    }

    deinit {
        if let ctx { whisper_free(ctx) }
    }
}

/// Counts real decodes waiting on the engine's queue, so a warm-up can tell it
/// is in the way. Read from whisper's abort callback on the compute thread.
final class WarmUpGate {
    private let lock = NSLock()
    private var waiting = 0
    private var aborted = false

    func enter() { lock.lock(); waiting += 1; lock.unlock() }
    func leave() { lock.lock(); waiting = max(0, waiting - 1); lock.unlock() }
    func abortAll() { lock.lock(); aborted = true; lock.unlock() }

    var shouldAbort: Bool {
        lock.lock(); defer { lock.unlock() }
        return aborted || waiting > 0
    }
}

/// A cancellation bit that can be read from C.
///
/// whisper's abort callback is a bare C function pointer with a `void *`, so the
/// flag has to live at a stable address rather than being captured.
final class CancellationFlag {
    private let storage = UnsafeMutablePointer<Bool>.allocate(capacity: 1)

    init() { storage.pointee = false }
    deinit { storage.deallocate() }

    var pointer: UnsafeMutableRawPointer { UnsafeMutableRawPointer(storage) }

    var isCancelled: Bool { storage.pointee }

    func cancel() { storage.pointee = true }
    func reset() { storage.pointee = false }

    static func isCancelled(_ raw: UnsafeMutableRawPointer) -> Bool {
        raw.assumingMemoryBound(to: Bool.self).pointee
    }
}

enum MurmurError: Error {
    case modelMissing(String)
    case modelLoadFailed(String)
    case notReady
    case transcriptionFailed
    case cancelled
    case microphoneDenied
    case accessibilityDenied

    var message: String {
        switch self {
        case .modelMissing(let detail): return detail
        case .modelLoadFailed(let detail): return detail
        case .notReady: return "Model is still loading"
        case .transcriptionFailed: return "Transcription failed"
        case .cancelled: return "Cancelled"
        case .microphoneDenied: return "Microphone access denied"
        case .accessibilityDenied: return "Accessibility access denied"
        }
    }
}
