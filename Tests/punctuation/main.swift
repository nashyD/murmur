import AVFoundation
import Foundation

// What a dictation with pauses in it comes back as. Replays a recording through
// the same cutting, decoding and joining the app does, the way it would arrive
// from the microphone, and prints the text. Run by hand; `Tests/run.sh` only
// compiles it.
//
//   murmur_punctuation_test <wav> [--reference "<what was said>"] [--all]
//
// It prints the text as Murmur now produces it and as it stood before the
// sentences were mended. With --all it also prints what the first version of
// streaming produced (a cut at every 0.45 s pause, joined with spaces) and a
// decode of the whole file at once.

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    print("usage: murmur_punctuation_test <wav> [--reference \"<text>\"] [--all]")
    exit(2)
}
var reference: String?
if let flag = arguments.firstIndex(of: "--reference"), flag + 1 < arguments.count {
    reference = arguments[flag + 1]
}
let showAll = arguments.contains("--all")

/// The engine answers on the main queue, so waiting has to keep it turning.
func synchronously<T>(_ body: (@escaping (T) -> Void) -> Void) -> T {
    let semaphore = DispatchSemaphore(value: 0)
    var value: T?
    body { value = $0; semaphore.signal() }
    while semaphore.wait(timeout: .now() + 0.01) == .timedOut {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return value!
}

func loadSamples(_ path: String) -> [Float]? {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
          let converter = AVAudioConverter(from: file.processingFormat, to: target),
          let input = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
    else { return nil }
    do { try file.read(into: input) } catch { return nil }
    let ratio = target.sampleRate / file.processingFormat.sampleRate
    guard let output = AVAudioPCMBuffer(
        pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * ratio) + 1024)
    else { return nil }
    var fed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if fed { status.pointee = .endOfStream; return nil }
        fed = true
        status.pointee = .haveData
        return input
    }
    guard error == nil, let channel = output.floatChannelData else { return nil }
    return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
}

guard let samples = loadSamples(arguments[1]) else {
    print("could not read \(arguments[1])")
    exit(2)
}

var config = Config.load()
if let override = ProcessInfo.processInfo.environment["MURMUR_MODEL"], !override.isEmpty {
    config.modelPath = override
}
config.modelIdleMinutes = 0
config.unloadUnderMemoryPressure = false
guard FileManager.default.fileExists(atPath: config.modelPath) else {
    print("model missing at \(config.modelPath); set MURMUR_MODEL")
    exit(2)
}

WhisperEngine.captureLibraryLogging()
let engine = WhisperEngine(config: config)
let loaded: Result<Void, MurmurError> = synchronously { done in engine.load(completion: done) }
if case .failure(let error) = loaded {
    print("model load failed: \(error.message)")
    exit(1)
}

func decode(_ samples: [Float], continuing context: String?) -> String {
    let result: Result<Transcription, MurmurError> = synchronously { done in
        engine.transcribe(samples: samples, continuing: context, completion: done)
    }
    guard case .success(let transcription) = result else { return "" }
    return transcription.text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The recorder looks for a cut four times a second, on whatever has arrived.
let tick = AudioAnalysis.sampleRate / 4

struct Run {
    var pieces: [String] = []
    var cuts: [Double] = []
    var waitAfterRelease = 0.0
}

func replay(
    cut: (AudioAnalysis.Profile, Int) -> Int?,
    context: ([String]) -> String
) -> Run {
    var run = Run()
    var emitted = 0
    var arrived = 0
    while arrived < samples.count {
        arrived = min(samples.count, arrived + tick)
        let profile = AudioAnalysis.profile(of: Array(samples[0..<arrived]))
        guard let boundary = cut(profile, emitted / AudioAnalysis.frameLength),
              boundary > emitted, boundary <= arrived else { continue }
        let said = context(run.pieces)
        let text = decode(Array(samples[emitted..<boundary]), continuing: said.isEmpty ? nil : said)
        if !text.isEmpty { run.pieces.append(text) }
        run.cuts.append(Double(boundary) / Double(AudioAnalysis.sampleRate))
        emitted = boundary
    }
    let started = Date()
    let said = context(run.pieces)
    let tail = decode(Array(samples[emitted...]), continuing: said.isEmpty ? nil : said)
    run.waitAfterRelease = Date().timeIntervalSince(started)
    if !tail.isEmpty { run.pieces.append(tail) }
    return run
}

func sentenceEnds(_ text: String) -> Int {
    text.filter { ".?!".contains($0) }.count
}

func words(_ text: String) -> [String] {
    text.lowercased()
        .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
        .filter { !$0.isEmpty }
}

func report(_ name: String, _ text: String, _ run: Run?) {
    print("\n\(name)")
    print("  \(text)")
    var facts = ["\(sentenceEnds(text)) sentence ends"]
    if let reference {
        facts.append("said: \(sentenceEnds(reference))")
        facts.append(words(text) == words(reference) ? "words match" : "words differ")
    }
    if let run {
        facts.append("\(run.cuts.count) cut(s)" + (run.cuts.isEmpty ? "" : " at "
            + run.cuts.map { String(format: "%.1f", $0) }.joined(separator: ", ") + " s"))
        facts.append(String(format: "%.2f s wait after release", run.waitAfterRelease))
    }
    print("  [" + facts.joined(separator: " | ") + "]")
}

let seconds = Double(samples.count) / Double(AudioAnalysis.sampleRate)
print(String(format: "%.1f s of audio", seconds))
if let reference { print("\nsaid\n  \(reference)") }

let names = SentenceMender.names(inVocabulary: config.vocabularyPrompt)
let plain: ([String]) -> String = { $0.joined(separator: " ") }
let framesPerSecond = Double(AudioAnalysis.sampleRate) / Double(AudioAnalysis.frameLength)

let now = replay(
    cut: { AudioAnalysis.streamingBoundary(profile: $0, fromFrame: $1) },
    context: plain)
report("murmur", SentenceMender.mend(pieces: now.pieces, names: names), now)
report("before the sentences were mended", plain(now.pieces), nil)

if showAll {

    let before = replay(
        cut: {
            AudioAnalysis.segmentBoundary(
                profile: $0, fromFrame: $1,
                minSpeechFrames: Int(1.5 * framesPerSecond),
                minSilenceFrames: Int(0.45 * framesPerSecond),
                tailGuardFrames: Int(0.35 * framesPerSecond))
        },
        context: plain)
    report("first version: cut at every pause, joined as is", plain(before.pieces), before)
    report("first version, mended", SentenceMender.mend(pieces: before.pieces, names: names), nil)

    let started = Date()
    let whole = decode(samples, continuing: nil)
    var wholeRun = Run()
    wholeRun.waitAfterRelease = Date().timeIntervalSince(started)
    report("the whole file in one decode", whole, wholeRun)
}

engine.shutdown()
