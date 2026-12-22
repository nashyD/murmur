import AVFoundation
import Foundation

// Exercises the parts of the pipeline that only real audio can check: silence
// detection, trimming, gain recovery, segment cutting, and whether decoding a
// dictation in two streamed halves says the same thing as decoding it whole.
//
//   swiftc -O -module-name PipelineTest \
//     -import-objc-header Sources/Bridging.h \
//     -Xcc -Ivendor/whisper.cpp/include -Xcc -Ivendor/whisper.cpp/ggml/include \
//     Sources/{Config,Diagnostics,AudioAnalysis,History,TextFormatter,WhisperEngine}.swift \
//     Tests/pipeline/main.swift <libs> -o /tmp/pipeline_test
//   /tmp/pipeline_test vendor/whisper.cpp/samples/jfk.wav

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    print("usage: pipeline_test <path-to-wav>")
    exit(2)
}

var failures = 0
var checks = 0

func check(_ name: String, _ passed: Bool, _ detail: String = "") {
    checks += 1
    if passed {
        print("  ok   \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    } else {
        failures += 1
        print("  FAIL \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
    }
}

func section(_ title: String) { print("\n\(title)") }

// MARK: - Audio helpers

func loadSamples(_ path: String) -> [Float]? {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
    else { return nil }

    let sourceFormat = file.processingFormat
    guard let converter = AVAudioConverter(from: sourceFormat, to: target),
          let input = AVAudioPCMBuffer(
            pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { return nil }
    try? file.read(into: input)

    let ratio = target.sampleRate / sourceFormat.sampleRate
    let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio + 4096)
    guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
        return nil
    }

    var consumed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if consumed { status.pointee = .noDataNow; return nil }
        consumed = true
        status.pointee = .haveData
        return input
    }
    guard error == nil, let channel = output.floatChannelData?[0] else { return nil }
    return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
}

/// Room tone rather than digital zero, because a real microphone never delivers an
/// exactly silent buffer, and a detector that only copes with zeros is useless.
func roomTone(seconds: Double, amplitude: Float = 0.0006) -> [Float] {
    let count = Int(seconds * 16000)
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in
        Float.random(in: -amplitude...amplitude, using: &generator)
    }
}

func scaled(_ samples: [Float], by factor: Float) -> [Float] {
    samples.map { $0 * factor }
}

guard let speech = loadSamples(arguments[1]) else {
    print("could not read \(arguments[1])")
    exit(1)
}
let speechSeconds = Double(speech.count) / 16000.0
print(String(format: "sample: %.2fs of speech", speechSeconds))

// MARK: - Analysis, no model needed

section("Voice activity detection")

let speechProfile = AudioAnalysis.profile(of: speech)
check("speech is not flagged as silence", !speechProfile.isLikelySilent,
      String(format: "speech ratio %.2f, peak %.4f", speechProfile.speechRatio, speechProfile.peak))

let tone = roomTone(seconds: 3)
let toneProfile = AudioAnalysis.profile(of: tone)
check("room tone is flagged as silence", toneProfile.isLikelySilent,
      String(format: "peak %.5f", toneProfile.peak))

let digitalSilence = [Float](repeating: 0, count: 16000 * 3)
check("digital silence is flagged as silence",
      AudioAnalysis.profile(of: digitalSilence).isLikelySilent)

let quiet = scaled(speech, by: 0.06)
let quietProfile = AudioAnalysis.profile(of: quiet)
check("quiet speech is still not silence", !quietProfile.isLikelySilent,
      String(format: "peak %.4f", quietProfile.peak))

// Loud stationary noise is the case a threshold drawn from the clip's own
// levels cannot see, because the noise floor *is* the signal. A live test
// pasted 31 characters of invented text out of an empty room.
for (label, amplitude) in [("audible", Float(0.006)), ("fan-like", 0.05), ("loud", 0.2)] {
    let stationary = roomTone(seconds: 3, amplitude: amplitude)
    let profile = AudioAnalysis.profile(of: stationary)
    check("stationary noise (\(label)) is flagged as silence", profile.isLikelySilent,
          String(format: "peak %.4f, p95/p15 %.1f",
                 profile.peak, profile.peak / max(profile.noiseFloor, 1e-9)))
}

// The other half of that: speech must not be mistaken for stationary noise just
// because the speaker did not pause. Syllables put gaps in the envelope even
// when someone talks straight through.
let dense = Array(speech[(speech.count / 4)..<(speech.count * 3 / 4)])
let denseProfile = AudioAnalysis.profile(of: dense)
check("speech with no pauses in it is not flagged as silence",
      !denseProfile.isLikelySilent,
      String(format: "p95/p15 %.1f", denseProfile.peak / max(denseProfile.noiseFloor, 1e-9)))

section("Trimming")

let padded = roomTone(seconds: 2.5) + speech + roomTone(seconds: 2.5)
let paddedProfile = AudioAnalysis.profile(of: padded)
let trimmed = AudioAnalysis.trimmingSilence(padded, profile: paddedProfile)
let trimmedSeconds = Double(trimmed.count) / 16000.0

// The sample has its own leading and trailing silence, so the reference is what
// trimming makes of it unpadded. Its raw length is longer.
let selfTrimmed = AudioAnalysis.trimmingSilence(speech, profile: speechProfile)
let selfTrimmedSeconds = Double(selfTrimmed.count) / 16000.0

check("padding is removed", trimmedSeconds < speechSeconds + 1.0,
      String(format: "%.2fs in, %.2fs out", Double(padded.count) / 16000.0, trimmedSeconds))
// The tolerance covers two fixture effects, measured at 0.46s total on jfk.wav.
// The sample ends on a speech frame, so only the padded trim has room to keep
// its 0.2s trailing pad. And the synthetic pad is ~27 dB quieter than the
// sample's own crowd noise, so padding drags the profile's p05 floor down and
// the threshold with it (-31 dB to -49 dB), which lets ~0.26s of the sample's
// leading ambience read as speech. Headroom past 0.46s allows one keep-pad
// quantum of jitter; a genuine trim regression overshoots this by seconds.
check("padding a clip does not change what survives trimming",
      abs(trimmedSeconds - selfTrimmedSeconds) < 0.75,
      String(format: "%.2fs padded vs %.2fs unpadded", trimmedSeconds, selfTrimmedSeconds))

let untrimmable = AudioAnalysis.trimmingSilence(tone, profile: toneProfile)
check("a silent clip is returned intact rather than emptied",
      untrimmable.count == tone.count)

section("Gain")

let recovered = AudioAnalysis.normalizingGain(quiet, profile: quietProfile)
var recoveredPeak: Float = 0
for sample in recovered { recoveredPeak = max(recoveredPeak, abs(sample)) }
check("a quiet clip is scaled up", recoveredPeak > 0.2,
      String(format: "peak %.4f -> %.4f", quietProfile.peak, recoveredPeak))

let toneGained = AudioAnalysis.normalizingGain(tone, profile: toneProfile)
check("room tone is not amplified into noise",
      toneGained.withUnsafeBufferPointer { a in
          tone.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
      } || toneGained == tone)

section("Segmentation")

// Speech, a clear pause, then more speech: the boundary must land inside the
// pause, not inside either half.
let firstHalf = Array(speech.prefix(speech.count / 2))
let secondHalf = Array(speech.suffix(speech.count - speech.count / 2))
let gapSeconds = 0.9
let composed = firstHalf + roomTone(seconds: gapSeconds) + secondHalf
let composedProfile = AudioAnalysis.profile(of: composed)

let framesPerSecond = Double(AudioAnalysis.sampleRate) / Double(AudioAnalysis.frameLength)
let boundary = AudioAnalysis.segmentBoundary(
    profile: composedProfile,
    fromFrame: 0,
    minSpeechFrames: Int(1.5 * framesPerSecond),
    minSilenceFrames: Int(0.45 * framesPerSecond),
    tailGuardFrames: Int(0.35 * framesPerSecond))

if let boundary {
    // What matters is that the cut lands inside silence. Which pause is chosen
    // matters less, since the sample has natural ones of its own.
    let frame = boundary / AudioAnalysis.frameLength
    let window = 5   // 100 ms either side
    let low = max(0, frame - window)
    let high = min(composedProfile.frameCount, frame + window)
    let speechFrames = composedProfile.speechFrames
    let loudNearby = (low..<high).filter { speechFrames[$0] }.count

    check("a boundary is found", true, String(format: "cut at %.2fs", Double(boundary) / 16000.0))
    check("the cut lands inside a pause, not mid-word", loudNearby == 0,
          "\(loudNearby) of \(high - low) frames around the cut are speech")
} else {
    check("a boundary is found", false, "no boundary returned")
}

let noBoundary = AudioAnalysis.segmentBoundary(
    profile: speechProfile,
    fromFrame: 0,
    minSpeechFrames: Int(1.5 * framesPerSecond),
    minSilenceFrames: Int(2.0 * framesPerSecond),
    tailGuardFrames: Int(0.35 * framesPerSecond))
check("continuous speech is not cut", noBoundary == nil)

// MARK: - Model-backed checks

var config = Config.default
if let override = ProcessInfo.processInfo.environment["MURMUR_MODEL"], !override.isEmpty {
    config.modelPath = override
}
config.vocabularyPrompt = "Riley Chen, Acme Freight, Acme Freight Systems, Kubernetes, Next.js, API."
config.modelIdleMinutes = 0
guard FileManager.default.fileExists(atPath: config.modelPath) else {
    print("\nmodel missing at \(config.modelPath); skipping decode checks")
    print("\n\(checks - failures)/\(checks) passed")
    exit(failures == 0 ? 0 : 1)
}

section("Decoding")

// A clip gets room for speech far faster than anyone talks, and no limit at
// all once the clip is long enough for whisper's own 220 to be the lower one.
check("a one second clip may produce 52 tokens", WhisperEngine.tokenLimit(audioSeconds: 1) == 52)
check("a ten second clip may produce 160 tokens",
      WhisperEngine.tokenLimit(audioSeconds: 10) == 160)
check("the limit stays above the 32 tokens whisper needs to spot a loop",
      WhisperEngine.tokenLimit(audioSeconds: 0) > 32)
check("a fifteen second clip keeps whisper's own limit",
      WhisperEngine.tokenLimit(audioSeconds: 15) == 0
          && WhisperEngine.tokenLimit(audioSeconds: 60) == 0)

let timingLines = [
    "whisper_print_timings:     load time =   812.40 ms",
    "whisper_print_timings:     fallbacks =   2 p /   1 h",
    "whisper_print_timings:      mel time =     5.10 ms",
    "whisper_print_timings:   sample time =    80.00 ms /    45 runs (     1.78 ms per run)",
    "whisper_print_timings:   encode time =   742.00 ms /     1 runs (   742.00 ms per run)",
    "whisper_print_timings:   decode time =    10.00 ms /     2 runs (     5.00 ms per run)",
    "whisper_print_timings:   batchd time =   150.00 ms /    43 runs (     3.49 ms per run)",
    "whisper_print_timings:   prompt time =    10.00 ms /     1 runs (    10.00 ms per run)",
    "whisper_print_timings:    total time =  1004.00 ms",
]
let parsedTimings = StageTimings.parse(timingLines)
check("whisper's timing report is read into encoder, decoder and retries",
      abs(parsedTimings.encode - 0.742) < 0.0001 && abs(parsedTimings.decode - 0.250) < 0.0001
          && parsedTimings.fallbacks == 3,
      String(format: "encoder %.3fs, decoder %.3fs, %d retries",
             parsedTimings.encode, parsedTimings.decode, parsedTimings.fallbacks))

let formatter = TextFormatter(config: config)
let engine = WhisperEngine(config: config)

func synchronously<T>(_ work: (@escaping (T) -> Void) -> Void) -> T {
    var value: T?
    let semaphore = DispatchSemaphore(value: 0)
    work { result in
        value = result
        semaphore.signal()
    }
    while semaphore.wait(timeout: .now() + 0.01) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return value!
}

let loadResult: Result<Void, MurmurError> = synchronously { done in engine.load(completion: done) }
if case .failure(let error) = loadResult {
    print("model load failed: \(error.message)")
    exit(1)
}

func decode(_ samples: [Float], continuing context: String? = nil)
    -> Result<Transcription, MurmurError> {
    synchronously { done in
        engine.transcribe(samples: samples, continuing: context, completion: done)
    }
}

func normalized(_ text: String) -> String {
    text.lowercased()
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}

/// Word error rate against a reference, as a rough accuracy signal.
func wordErrorRate(_ hypothesis: String, _ reference: String) -> Double {
    let hypothesisWords = normalized(hypothesis).split(separator: " ").map(String.init)
    let referenceWords = normalized(reference).split(separator: " ").map(String.init)
    guard !referenceWords.isEmpty else { return hypothesisWords.isEmpty ? 0 : 1 }

    var previous = Array(0...hypothesisWords.count)
    for (i, referenceWord) in referenceWords.enumerated() {
        var current = [i + 1] + [Int](repeating: 0, count: hypothesisWords.count)
        for (j, hypothesisWord) in hypothesisWords.enumerated() {
            let cost = referenceWord == hypothesisWord ? 0 : 1
            current[j + 1] = min(previous[j] + cost, previous[j + 1] + 1, current[j] + 1)
        }
        previous = current
    }
    return Double(previous[hypothesisWords.count]) / Double(referenceWords.count)
}

var baseline = ""
switch decode(speech) {
case .success(let transcription):
    baseline = formatter.format(transcription.text, likelySilent: transcription.likelySilent)
    check("speech decodes to something", !baseline.isEmpty,
          String(format: "%.1fx realtime", transcription.realtimeFactor))
    check("speech is not reported as silent", !transcription.likelySilent)
    check("the decode reports its encoder and decoder time",
          transcription.stages.encode > 0 && transcription.stages.decode > 0
              && transcription.stages.encode + transcription.stages.decode
                  <= transcription.elapsed + 0.05,
          String(format: "encoder %.2fs, decoder %.2fs of %.2fs",
                 transcription.stages.encode, transcription.stages.decode,
                 transcription.elapsed))
    print("       \(baseline)")
case .failure(let error):
    check("speech decodes to something", false, error.message)
}

switch decode(tone) {
case .success(let transcription):
    let formatted = formatter.format(
        transcription.text, likelySilent: transcription.likelySilent)
    check("room tone is reported as silent", transcription.likelySilent,
          "raw: \(transcription.text.debugDescription)")
    check("room tone formats to nothing", formatted.isEmpty,
          "got \(formatted.debugDescription)")
case .failure(let error):
    check("room tone decodes", false, error.message)
}

switch decode(padded) {
case .success(let transcription):
    let formatted = formatter.format(
        transcription.text, likelySilent: transcription.likelySilent)
    let rate = wordErrorRate(formatted, baseline)
    check("silence-padded speech matches the unpadded transcript", rate < 0.15,
          String(format: "WER %.0f%%", rate * 100))
case .failure(let error):
    check("silence-padded speech decodes", false, error.message)
}

switch decode(quiet) {
case .success(let transcription):
    let formatted = formatter.format(
        transcription.text, likelySilent: transcription.likelySilent)
    let rate = wordErrorRate(formatted, baseline)
    check("a quiet recording is recovered by gain", rate < 0.20,
          String(format: "WER %.0f%%", rate * 100))
    if rate >= 0.20 { print("       \(formatted)") }
case .failure(let error):
    check("a quiet recording decodes", false, error.message)
}

section("Streaming equivalence")

// The same audio, decoded as two segments cut at the pause, must read the same
// as decoding it in one go. Otherwise streaming is trading correctness for
// latency.
if let boundary {
    let head = Array(composed[0..<boundary])
    let tail = Array(composed[boundary...])

    let wholeStart = Date()
    let whole = decode(composed)
    let wholeElapsed = Date().timeIntervalSince(wholeStart)

    var streamed: [String] = []
    var streamedSilent = true
    let headStart = Date()
    if case .success(let first) = decode(head) {
        if !first.text.isEmpty { streamed.append(first.text) }
        if !first.likelySilent { streamedSilent = false }
    }
    let headElapsed = Date().timeIntervalSince(headStart)

    let tailStart = Date()
    if case .success(let second) = decode(tail, continuing: streamed.joined(separator: " ")) {
        if !second.text.isEmpty { streamed.append(second.text) }
        if !second.likelySilent { streamedSilent = false }
    }
    let tailElapsed = Date().timeIntervalSince(tailStart)

    if case .success(let whole) = whole {
        let wholeText = formatter.format(whole.text, likelySilent: whole.likelySilent)
        let streamedText = formatter.format(
            streamed.joined(separator: " "), likelySilent: streamedSilent)
        let rate = wordErrorRate(streamedText, wholeText)
        check("streamed halves match a single pass", rate < 0.12,
              String(format: "WER %.0f%%", rate * 100))
        if rate >= 0.12 {
            print("       whole:    \(wholeText)")
            print("       streamed: \(streamedText)")
        }
        // Latency on a clip this short is dominated by fixed encoder cost, so
        // the timing that matters is measured on a long dictation below.
        print(String(format: "       (%.2fs tail, %.2fs head hidden, %.2fs whole)",
                     tailElapsed, headElapsed, wholeElapsed))
    }
} else {
    print("  skipped — no boundary to split on")
}

section("Latency levers")

// The two things that decide how long a release-to-text wait feels: how much of
// the audio was already decoded, and how much encoder window each decode pays
// for. Both are measured against the same reference transcript so a speed-up
// that costs accuracy shows up as one.
func timedDecode(_ samples: [Float], with settings: Config) -> (String, TimeInterval)? {
    let scopedEngine = WhisperEngine(config: settings)
    let load: Result<Void, MurmurError> = synchronously { done in
        scopedEngine.load(completion: done)
    }
    guard case .success = load else { return nil }
    defer { scopedEngine.shutdown() }

    let localFormatter = TextFormatter(config: settings)
    let start = Date()
    var text = ""
    let outcome: Result<Transcription, MurmurError> = synchronously { done in
        scopedEngine.transcribe(samples: samples, continuing: nil, completion: done)
    }
    let elapsed = Date().timeIntervalSince(start)
    if case .success(let transcription) = outcome {
        text = localFormatter.format(transcription.text, likelySilent: transcription.likelySilent)
    }
    return (text, elapsed)
}

var fullContext = config
fullContext.dynamicAudioContext = false

// A short clip is the common case: whisper pads it to the full 30 s window and
// charges for all of it unless told otherwise.
//
// The clip is the one the segmenter itself produced: speech ending inside a
// pause. That is the only shape the recorder can hand the decoder, since it cuts
// at silence and trims silence off both ends; a clip sliced mid-word is not an
// input this system can generate.
let shortClip = boundary.map { Array(composed[0..<$0]) } ?? Array(speech.prefix(5 * 16000))
if let (fixedText, fixedTime) = timedDecode(shortClip, with: fullContext),
   let (dynamicText, dynamicTime) = timedDecode(shortClip, with: config) {
    let rate = wordErrorRate(dynamicText, fixedText)
    check("a short clip is faster with a fitted encoder context", dynamicTime < fixedTime,
          String(format: "%.2fs -> %.2fs (%.0f%% off)",
                 fixedTime, dynamicTime, (1 - dynamicTime / fixedTime) * 100))
    check("fitting the context does not change the transcript", rate < 0.1,
          String(format: "WER %.0f%%", rate * 100))
    if rate >= 0.1 {
        print("       full:    \(fixedText)")
        print("       dynamic: \(dynamicText)")
    }
}

// Not asserted: a clip cut mid-word is unstable at any context setting, and the
// numbers are worth seeing rather than worth failing on.
let midWord = Array(speech.prefix(Int(4.0 * 16000)))
if let (fixedText, _) = timedDecode(midWord, with: fullContext),
   let (dynamicText, _) = timedDecode(midWord, with: config), fixedText != dynamicText {
    print("       (mid-word cut, informational — full: \(fixedText.debugDescription)")
    print("                                    dynamic: \(dynamicText.debugDescription))")
}

// A long dictation, which is where streaming is supposed to pay off. Built from
// repeats of the sample separated by pauses, so the segmenter has real cuts to
// find.
var longClip: [Float] = []
for _ in 0..<5 { longClip += speech + roomTone(seconds: 0.8) }
let longSeconds = Double(longClip.count) / 16000.0

let longProfile = AudioAnalysis.profile(of: longClip)
let wholeStart = Date()
_ = decode(longClip)
let wholeElapsed = Date().timeIntervalSince(wholeStart)

// Walk the segmenter the way the recorder does, then time only the final tail.
// Everything before it was decoded while the user was still talking.
var cursorSamples = 0
var cuts: [Int] = []
while let cut = AudioAnalysis.segmentBoundary(
    profile: longProfile,
    fromFrame: cursorSamples / AudioAnalysis.frameLength,
    minSpeechFrames: Int(1.5 * framesPerSecond),
    minSilenceFrames: Int(0.45 * framesPerSecond),
    tailGuardFrames: Int(0.35 * framesPerSecond)),
    cut > cursorSamples {
    cuts.append(cut)
    cursorSamples = cut
}

let tailOnly = cursorSamples < longClip.count ? Array(longClip[cursorSamples...]) : []
let tailSeconds = Double(tailOnly.count) / 16000.0
// The real pipeline hands the tail the transcript so far as decoder context;
// timing it without that would flatter the number.
let priorContext = String(repeating: "ask what you can do for your country. ", count: 2)
let tailStart = Date()
if !tailOnly.isEmpty { _ = decode(tailOnly, continuing: priorContext) }
let tailElapsed = Date().timeIntervalSince(tailStart)

check("a long dictation is cut into segments", cuts.count >= 3,
      "\(cuts.count) cuts over \(String(format: "%.0f", longSeconds))s")
check("the wait after releasing the key is far shorter", tailElapsed < wholeElapsed * 0.6,
      String(format: "%.2fs for the %.1fs tail vs %.2fs decoding all %.0fs at once",
             tailElapsed, tailSeconds, wholeElapsed, longSeconds))

section("Who goes first")

// A meeting piece is being decoded, two more are waiting, and someone dictates.
let meetingClip = Array(longClip.prefix(24 * 16000))
var finishOrder: [String] = []
var meetingTexts: [String] = []
var dictated: String?
func note(_ name: String, _ result: Result<Transcription, MurmurError>) -> String {
    finishOrder.append(name)
    if case .success(let transcription) = result { return transcription.text }
    return "failed"
}
func spin(_ seconds: Double = 60, until done: () -> Bool) {
    let deadline = Date().addingTimeInterval(seconds)
    while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}
let undisturbed: String = {
    if case .success(let transcription) = decode(meetingClip) { return transcription.text }
    return ""
}()
for _ in 0..<3 {
    engine.transcribe(samples: meetingClip, lane: .meeting) { meetingTexts.append(note("meeting", $0)) }
}
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
engine.transcribe(samples: speech) { dictated = note("dictation", $0) }
spin { finishOrder.count == 4 }
check("a dictation goes ahead of a meeting", finishOrder.first == "dictation",
      finishOrder.joined(separator: ", "))
check("the meeting loses nothing by it", meetingTexts == [undisturbed, undisturbed, undisturbed])

// Escape.
finishOrder = []
meetingTexts = []
var cancelledDictation = false
engine.transcribe(samples: meetingClip, lane: .meeting) { meetingTexts.append(note("meeting", $0)) }
engine.transcribe(samples: speech) { result in
    if case .failure(.cancelled) = result { cancelledDictation = true }
}
RunLoop.main.run(until: Date().addingTimeInterval(0.05))
engine.cancelDictation()
spin { cancelledDictation && !meetingTexts.isEmpty }
check("Escape cancels the dictation and leaves the meeting alone",
      cancelledDictation && meetingTexts == [undisturbed])

section("A head start")

// The recorder's side of it: the pause is noticed, and the rest of the audio
// up to the key coming up is seen to hold nothing more.
let spokenPart = shortClip
let released = spokenPart + roomTone(seconds: 0.5)
let direct: String = {
    if case .success(let transcription) = decode(released) { return transcription.text }
    return ""
}()
let early = HeadStart(pause: 1, samples: spokenPart, continuing: nil, engine: engine)
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
let keyUp = Date()
var fromHeadStart: String?
early.claim { result in
    if case .success(let transcription) = result { fromHeadStart = transcription.text }
}
spin { fromHeadStart != nil }
let headStartWait = Date().timeIntervalSince(keyUp)
// Words only. The clip stops mid-speech, and whisper itself closes the same clip
// with a different mark about one time in sixteen.
check("a decode begun at the pause says what a decode at key-up would",
      normalized(fromHeadStart ?? "") == normalized(direct) && !direct.isEmpty,
      String(format: "%.2fs left to wait", headStartWait))
let thrownAway = HeadStart(pause: 2, samples: speech, continuing: nil, engine: engine)
RunLoop.main.run(until: Date().addingTimeInterval(0.05))
thrownAway.abandon()
if case .success(let transcription) = decode(released) {
    check("one thrown away does not disturb the next decode",
          normalized(transcription.text) == normalized(direct))
}

section("Prompt echo")

let promptEcho = WhisperEngine.strippingPromptEcho(
    config.vocabularyPrompt, prompt: config.vocabularyPrompt)
check("a verbatim prompt echo is dropped", promptEcho.isEmpty)

let partialEcho = WhisperEngine.strippingPromptEcho(
    "Riley Chen, Acme Freight, Acme Freight Systems, Kubernetes", prompt: config.vocabularyPrompt)
check("a partial prompt echo is dropped", partialEcho.isEmpty)

let realText = WhisperEngine.strippingPromptEcho(
    "Send the Acme Freight invoice to Riley this afternoon.", prompt: config.vocabularyPrompt)
check("real speech containing prompt terms survives", !realText.isEmpty)

engine.shutdown()

print("\n\(checks - failures)/\(checks) passed")
exit(failures == 0 ? 0 : 1)
