import Foundation

/// Where one decode spent its time.
struct StageTimings: Equatable {
    /// Seconds in the encoder. Set by the encoder window, so two seconds of
    /// speech cost as much here as ten.
    var encode: Double = 0
    /// Seconds in the decoder, the sampler and the prompt.
    var decode: Double = 0
    /// Warmer retries. From `parse` this is whisper's running total.
    var fallbacks: Int = 0

    /// Reads the lines `whisper_print_timings` writes, such as
    /// "encode time =   742.13 ms /     1 runs" and "fallbacks =   1 p /   0 h".
    static func parse(_ lines: [String]) -> StageTimings {
        var stages = StageTimings()
        for line in lines {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let value = line[line.index(after: equals)...]
            if line.contains("fallbacks") {
                stages.fallbacks = value
                    .split(whereSeparator: { !$0.isNumber })
                    .compactMap { Int($0) }
                    .reduce(0, +)
                continue
            }
            let milliseconds = Double(value.split(separator: " ").first ?? "") ?? 0
            if line.contains("encode time") {
                stages.encode += milliseconds / 1000
            } else if line.contains("decode time") || line.contains("batchd time")
                || line.contains("sample time") || line.contains("prompt time") {
                stages.decode += milliseconds / 1000
            }
        }
        return stages
    }
}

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
    /// How `elapsed` split between the encoder and everything after it.
    var stages = StageTimings()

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

    /// Decodes waiting their turn, and the one running. Guarded by `jobsLock`,
    /// since they are added from the main thread and taken on `queue`.
    private var waitingJobs: [DecodeJob] = []
    private var runningJob: DecodeJob?
    private let jobsLock = NSLock()
    /// Set once on the way out. Work still queued behind it is skipped.
    private let stopping = CancellationFlag()
    /// Lets a real decode push a warm-up out of its way.
    private let warmUpGate = WarmUpGate()
    /// whisper counts its warmer retries for as long as a model is loaded.
    /// This is how many have been logged already, so each decode reports
    /// only its own.
    private var fallbacksSeen = 0

    /// A model that has sat this long may have lost its residency (ggml drops
    /// it at 180 s), so the next key-down runs a warm-up.
    private static let warmUpAfterIdle: TimeInterval = 120
    /// When macOS is out of memory the model goes once it has been unused this
    /// long.
    private static let criticalUnloadAfterIdle: TimeInterval = 30
    /// A pressure warning is milder, and on a busy Mac it comes many times an
    /// hour. For the first three minutes ggml holds the weights in place and a
    /// dictation starts at once, so they are kept. After that macOS is free to
    /// swap them out, and reading the file again is the faster way back.
    private static let warningUnloadAfterIdle: TimeInterval = 180
    /// The last pressure level macOS reported. Confined to `queue`.
    private var pressureIsHigh = false
    /// How many times a dictation may push the same meeting decode aside.
    private static let maxStepsAside = 3

    init(config: Config) {
        self.config = config
        Self.captureLibraryLogging()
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
    static func captureLibraryLogging() { _ = loggingHook }

    /// Installed once. The stage timings are read off this hook, so every
    /// engine makes sure it is in place before its first decode.
    private static let loggingHook: Void = {
        whisper_log_set({ level, text, _ in
            guard let text else { return }
            let message = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return }
            if WhisperEngine.keepTimingLine(message) { return }
            // How whisper reports a decode that was told to stop, which happens
            // many times a day. A decode that really fails is logged where its
            // result is read.
            if message.hasSuffix("failed to encode") || message.hasSuffix("failed to decode") {
                Log.debug("whisper: \(message)")
                return
            }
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
    }()

    // MARK: - Where the time went

    private static let timingLock = NSLock()
    private static var timingLines: [String]?

    /// whisper.cpp reports where a decode spent its time only by printing it.
    /// While a decode is collecting, those lines are kept here and stay out of
    /// the log. True when the line was taken.
    private static func keepTimingLine(_ message: String) -> Bool {
        guard message.hasPrefix("whisper_print_timings") else { return false }
        timingLock.lock()
        defer { timingLock.unlock() }
        guard timingLines != nil else { return false }
        timingLines?.append(message)
        return true
    }

    /// Encoder and decoder time since the last `whisper_reset_timings`, and
    /// the warmer retries this decode needed. Must run on `queue`.
    private func stageTimings(_ ctx: OpaquePointer) -> StageTimings {
        Self.timingLock.lock()
        Self.timingLines = []
        Self.timingLock.unlock()

        whisper_print_timings(ctx)

        Self.timingLock.lock()
        let lines = Self.timingLines ?? []
        Self.timingLines = nil
        Self.timingLock.unlock()

        var stages = StageTimings.parse(lines)
        let total = stages.fallbacks
        stages.fallbacks = max(0, total - fallbacksSeen)
        fallbacksSeen = total
        return stages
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
        fallbacksSeen = 0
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
        // A warm-up's retries are its own. Reading them now keeps them off
        // the next dictation's log line.
        _ = stageTimings(ctx)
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
            guard let self, self.ctx != nil else { return }
            let idle = Date().timeIntervalSince(self.lastUse)
            // macOS reports pressure when it changes, not while it lasts.
            if self.pressureIsHigh, self.config.unloadUnderMemoryPressure,
               idle >= Self.warningUnloadAfterIdle {
                self.unloadLocked(reason: "memory pressure")
                return
            }
            guard self.config.modelIdleMinutes > 0 else { return }
            if idle >= Double(self.config.modelIdleMinutes) * 60 {
                self.unloadLocked(reason: String(format: "idle %.0f min", idle / 60))
            }
        }
        timer.resume()
        idleTimer = timer

        // The handler runs on `queue`, so it can never fire in the middle of a
        // decode; a decode in flight simply finishes first and resets the clock.
        let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: queue)
        pressure.setEventHandler { [weak self, weak pressure] in
            guard let self, let level = pressure?.data else { return }
            self.pressureIsHigh = !level.isSubset(of: .normal)
            guard self.pressureIsHigh, self.ctx != nil,
                  self.config.unloadUnderMemoryPressure else { return }
            let idle = Date().timeIntervalSince(self.lastUse)
            let limit = level.contains(.critical)
                ? Self.criticalUnloadAfterIdle : Self.warningUnloadAfterIdle
            if idle >= limit { self.unloadLocked(reason: "memory pressure") }
        }
        pressure.resume()
        pressureSource = pressure
    }

    // MARK: - Transcription

    /// Transcribes 16 kHz mono float samples. `completion` runs on the main
    /// queue, once, unless the engine is shut down first.
    ///
    /// - Parameters:
    ///   - continuing: text already transcribed for this same dictation.
    ///     Streaming splits an utterance at a pause and decodes the halves
    ///     separately; handing the earlier half to the decoder as context is
    ///     what keeps the join from reading like two unrelated sentences.
    ///   - lane: who is waiting for it. A dictation goes ahead of a meeting.
    ///   - early: started at a pause, before the key came up. Only for the log.
    @discardableResult
    func transcribe(
        samples: [Float],
        continuing previousText: String? = nil,
        lane: DecodeJob.Lane = .dictation,
        early: Bool = false,
        completion: @escaping (Result<Transcription, MurmurError>) -> Void
    ) -> DecodeJob {
        let job = DecodeJob(
            samples: samples, previousText: previousText, lane: lane, early: early,
            completion: completion)
        // Raised before the hop to the queue, so a warm-up already running
        // there sees it and steps aside.
        warmUpGate.enter()
        jobsLock.lock()
        waitingJobs.append(job)
        // Somebody is waiting on a dictation and nobody is waiting on a meeting.
        // The meeting piece in progress is stopped and done again afterwards.
        if lane == .dictation, let running = runningJob, running.lane == .meeting,
           running.stepsAside < Self.maxStepsAside {
            running.isSteppingAside = true
            running.flag.cancel()
        }
        jobsLock.unlock()
        queue.async { [weak self] in self?.runNextJob() }
        return job
    }

    /// Takes the most urgent waiting decode and runs it. Must run on `queue`,
    /// once for each job added.
    private func runNextJob() {
        warmUpGate.leave()

        jobsLock.lock()
        let index = waitingJobs.firstIndex { $0.lane == .dictation } ?? waitingJobs.indices.first
        let job = index.map { waitingJobs.remove(at: $0) }
        runningJob = job
        jobsLock.unlock()

        guard let job, !stopping.isCancelled else { return }
        let outcome = job.isCancelled ? .failure(.cancelled) : run(job)

        jobsLock.lock()
        runningJob = nil
        if job.isSteppingAside, !job.isCancelled, case .failure(.cancelled) = outcome {
            job.stepAside()
            waitingJobs.insert(job, at: 0)
            jobsLock.unlock()
            warmUpGate.enter()
            queue.async { [weak self] in self?.runNextJob() }
            return
        }
        jobsLock.unlock()

        // Quitting. The abort that ended this decode came from `shutdown`.
        guard !stopping.isCancelled else { return }
        DispatchQueue.main.async { job.completion(outcome) }
    }

    private func run(_ job: DecodeJob) -> Result<Transcription, MurmurError> {
        // Normally `prepare()` has already done this at key-down. This is the
        // net under it: a decode never fails because the model happened to be
        // resting.
        if case .failure(let error) = loadLocked() { return .failure(error) }
        guard let ctx else { return .failure(.notReady) }
        let outcome = runDecode(ctx: ctx, job: job)
        needsWarmUp = false
        lastUse = Date()
        return outcome
    }

    private func runDecode(
        ctx: OpaquePointer, job: DecodeJob
    ) -> Result<Transcription, MurmurError> {
        let samples = job.samples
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

        let prompt = decoderPrompt(continuing: job.previousText)
        let cancelFlag = job.flag

        var params = self.params(
            promptLength: prompt.count,
            audioSeconds: Double(audio.count) / Double(AudioAnalysis.sampleRate))
        let tokenLimit = Int(params.max_tokens)
        whisper_reset_timings(ctx)

        let decoded: DecodeOutput = prompt.withCString { promptPointer in
            self.config.language.withCString { languagePointer in
                params.language = languagePointer
                params.initial_prompt = promptPointer
                params.abort_callback_user_data = cancelFlag.pointer
                params.abort_callback = { userData in
                    guard let userData else { return false }
                    return CancellationFlag.isCancelled(userData)
                }

                func tokensProduced() -> Int {
                    (0..<whisper_full_n_segments(ctx)).reduce(0) {
                        $0 + Int(whisper_full_n_tokens(ctx, $1))
                    }
                }

                var status = audio.withUnsafeBufferPointer { buffer in
                    whisper_full(ctx, params, buffer.baseAddress, Int32(buffer.count))
                }
                guard status == 0 else { return DecodeOutput(failed: true) }

                // The answer itself ran into the limit, which no real sentence
                // does. Decode again the way it was done before the limit
                // existed. The worst the limit can do is cost time.
                var tokens = tokensProduced()
                if tokenLimit > 0, tokens >= tokenLimit, !cancelFlag.isCancelled {
                    Log.info("token limit of \(tokenLimit) reached, decoding again without it")
                    params.max_tokens = 0
                    status = audio.withUnsafeBufferPointer { buffer in
                        whisper_full(ctx, params, buffer.baseAddress, Int32(buffer.count))
                    }
                    guard status == 0 else { return DecodeOutput(failed: true) }
                    tokens = tokensProduced()
                }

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
                    noSpeechProbability: segments > 0 ? noSpeechProbability : 1,
                    tokens: tokens)
            }
        }

        if cancelFlag.isCancelled {
            // Its retries are its own, as with the warm-up.
            _ = stageTimings(ctx)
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

        let stages = stageTimings(ctx)
        let elapsed = Date().timeIntervalSince(started)
        let result = Transcription(
            text: text,
            likelySilent: likelySilent,
            definitelySilent: profile.isDefinitelySilent,
            audioSeconds: rawSeconds,
            elapsed: elapsed,
            stages: stages)

        // peak and floor are logged raw because every calibration mistake in this
        // file so far has come from guessing at them instead of reading them off
        // real dictations. The encoder and decoder times, the retries and the
        // power state are logged for the same reason: a slow decode should say
        // on its own line why it was slow.
        Log.info(String(
            format: "decoded %.1fs in %.2fs (%.1fx) beam=%d silent=%@ mute=%@ nsp=%.2f "
                + "dyn=%.1f peak=%.4f floor=%.4f chars=%d "
                + "enc=%.2f dec=%.2f retries=%d tokens=%d power=%@%@",
            rawSeconds, elapsed, result.realtimeFactor, max(config.beamSize, 1),
            likelySilent ? "yes" : "no", profile.isDefinitelySilent ? "yes" : "no",
            decoded.noSpeechProbability,
            profile.peak / max(profile.noiseFloor, 1e-9),
            profile.peak, profile.noiseFloor, text.count,
            stages.encode, stages.decode, stages.fallbacks, decoded.tokens,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? "low" : "full",
            job.lane == .meeting ? " meeting" : job.early ? " early" : ""))

        return .success(result)
    }

    private struct DecodeOutput {
        var text: String = ""
        var noSpeechProbability: Float = 0
        var tokens = 0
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

    /// The most tokens a clip of this length may produce, or 0 for whisper's
    /// own limit of 220.
    ///
    /// Beam search waits for every path to finish. On a clip that starts
    /// mid-word, one path can wander for 200 tokens after the others have
    /// settled on the answer, and the dictation waits for it: 2.6 s for a
    /// 1.8 s clip that otherwise decodes in 0.9 s, measured. The test
    /// sentences run at 4 to 5 tokens a second, so 12 a second plus 40 leaves
    /// room for speech well over twice as fast. If an answer reaches the limit
    /// anyway, the clip is decoded again without it.
    static func tokenLimit(audioSeconds: Double) -> Int32 {
        let limit = 40 + Int((max(audioSeconds, 0) * 12).rounded(.up))
        return limit < 220 ? Int32(limit) : 0
    }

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

        params.max_tokens = Self.tokenLimit(audioSeconds: audioSeconds)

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

    /// Escape. Stops every dictation decode, running or waiting, and leaves a
    /// meeting alone: cancelling whatever happened to be running used to cost
    /// the meeting a piece of its transcript.
    func cancelDictation() {
        jobsLock.lock()
        for job in waitingJobs where job.lane == .dictation { job.cancel() }
        if let running = runningJob, running.lane == .dictation { running.cancel() }
        jobsLock.unlock()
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
        jobsLock.lock()
        waitingJobs.removeAll()
        runningJob?.cancel()
        jobsLock.unlock()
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

/// One decode, from the moment it is asked for.
final class DecodeJob {
    enum Lane { case dictation, meeting }

    let samples: [Float]
    let previousText: String?
    let lane: Lane
    let early: Bool
    let completion: (Result<Transcription, MurmurError>) -> Void

    /// Read from whisper's abort callback on the compute thread, written from
    /// wherever a cancel comes in. A torn read of a boolean here can only ever
    /// cost one extra graph node.
    fileprivate private(set) var flag = CancellationFlag()
    private let cancelled = CancellationFlag()
    fileprivate var isSteppingAside = false
    fileprivate private(set) var stepsAside = 0

    fileprivate init(
        samples: [Float], previousText: String?, lane: Lane, early: Bool,
        completion: @escaping (Result<Transcription, MurmurError>) -> Void
    ) {
        self.samples = samples
        self.previousText = previousText
        self.lane = lane
        self.early = early
        self.completion = completion
    }

    var isCancelled: Bool { cancelled.isCancelled }

    /// Asks the decode to stop. The flag is checked between graph nodes, so a
    /// running one ends within milliseconds, reporting `.cancelled`.
    func cancel() {
        cancelled.cancel()
        flag.cancel()
    }

    /// Made ready to run again from the start, after a dictation went first.
    fileprivate func stepAside() {
        stepsAside += 1
        isSteppingAside = false
        flag = CancellationFlag()
        // A cancel that arrived in between still counts.
        if cancelled.isCancelled { flag.cancel() }
    }
}

/// A decode begun at a pause, while the key is still down.
///
/// Nearly all of the wait after a dictation is the decode, and most people stop
/// talking a moment before they let go. Starting at the pause means some or all
/// of that decode is already done when the key comes up. If they carry on
/// talking instead, it is thrown away. Main thread only.
final class HeadStart {
    /// Which pause this belongs to, as numbered by the recorder.
    let pause: Int
    private var job: DecodeJob?
    private var outcome: Result<Transcription, MurmurError>?
    private var claimed: ((Result<Transcription, MurmurError>) -> Void)?

    init(pause: Int, samples: [Float], continuing: String?, engine: WhisperEngine) {
        self.pause = pause
        job = engine.transcribe(samples: samples, continuing: continuing, early: true) {
            result in
            // Held strongly on purpose: once claimed, this is the only thing
            // keeping the dictation's answer on its way.
            self.job = nil
            self.outcome = result
            self.claimed?(result)
            self.claimed = nil
        }
    }

    /// The key came up with nothing said since. Hands over the result, at once
    /// if it is ready.
    func claim(_ completion: @escaping (Result<Transcription, MurmurError>) -> Void) {
        if let outcome { completion(outcome) } else { claimed = completion }
    }

    /// The speaker carried on, or the dictation was thrown away.
    func abandon() {
        claimed = nil
        job?.cancel()
        job = nil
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
