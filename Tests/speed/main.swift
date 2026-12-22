import AVFoundation
import Foundation

// Where does a decode spend its time, and what would a different setting cost?
//
//   speed <model> settings <clip.wav>...   time the app's settings and a few
//                                          alternatives, encoder and decoder
//                                          shown apart
//   speed <model> repeat <clip.wav>...     decode each clip four times with the
//                                          app's settings and count the
//                                          different transcripts that come back
//
// This talks to whisper.cpp directly so each setting can be moved on its own.
// The settings under "app" mirror WhisperEngine.params. Keep the two in step.
// The vocabulary prompt is read from the user's config and only its length is
// printed.

setvbuf(stdout, nil, _IOLBF, 0)

var timingReport: [String] = []
whisper_log_set({ _, text, _ in
    guard let text else { return }
    timingReport.append(String(cString: text))
}, nil)

func loadSamples(_ path: String) -> [Float]? {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
    guard let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
    else { return nil }

    let sourceFormat = file.processingFormat
    guard let converter = AVAudioConverter(from: sourceFormat, to: target) else { return nil }
    guard let input = AVAudioPCMBuffer(
        pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return nil }
    try? file.read(into: input)

    let ratio = target.sampleRate / sourceFormat.sampleRate
    let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio + 4096)
    guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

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

/// The same front end the app runs before it hands audio to whisper.
func prepared(_ samples: [Float]) -> [Float] {
    let profile = AudioAnalysis.profile(of: samples)
    var audio = samples
    if !profile.isLikelySilent { audio = AudioAnalysis.trimmingSilence(audio, profile: profile) }
    audio = AudioAnalysis.normalizingGain(audio, profile: profile)
    if audio.count < AudioAnalysis.sampleRate {
        audio.append(
            contentsOf: [Float](repeating: 0, count: AudioAnalysis.sampleRate - audio.count))
    }
    return audio
}

struct Setting {
    var name: String
    var beam = 5
    /// Encoder positions for a clip of this many seconds. 0 is the full 1500.
    var window: (Double) -> Int32 = { $0 <= 15 ? 1024 : 0 }
    /// Token limit for a clip of this many seconds. 0 is whisper's own 220.
    var tokenLimit: (Double) -> Int32 = { WhisperEngine.tokenLimit(audioSeconds: $0) }
}

struct Timed {
    var wall = 0.0
    var text = ""
    var tokens = 0
    var stages = StageTimings()
}

var retriesSeen = 0

func decode(_ ctx: OpaquePointer, _ audio: [Float], _ setting: Setting, prompt: String) -> Timed {
    let seconds = Double(audio.count) / 16000
    let useBeam = setting.beam >= 2
    var params = whisper_full_default_params(
        useBeam ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY)
    if useBeam {
        params.beam_search.beam_size = Int32(setting.beam)
    } else {
        params.greedy.best_of = 2
    }
    params.print_realtime = false
    params.print_progress = false
    params.print_timestamps = false
    params.print_special = false
    params.translate = false
    params.no_context = true
    params.single_segment = false
    params.no_timestamps = true
    params.suppress_blank = true
    params.suppress_nst = true
    params.temperature = 0.0
    params.detect_language = false
    params.temperature_inc = 0.2
    params.entropy_thold = 2.4
    params.logprob_thold = -1.0
    params.no_speech_thold = 0.6
    params.n_max_text_ctx = prompt.isEmpty ? 16384 : 224
    params.audio_ctx = setting.window(seconds)
    params.max_tokens = setting.tokenLimit(seconds)
    params.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))

    whisper_reset_timings(ctx)
    var result = Timed()
    let started = Date()
    prompt.withCString { promptPointer in
        "en".withCString { languagePointer in
            params.language = languagePointer
            params.initial_prompt = promptPointer
            _ = audio.withUnsafeBufferPointer { buffer in
                whisper_full(ctx, params, buffer.baseAddress, Int32(buffer.count))
            }
        }
    }
    result.wall = Date().timeIntervalSince(started)

    for index in 0..<whisper_full_n_segments(ctx) {
        if let cString = whisper_full_get_segment_text(ctx, index) {
            result.text += String(cString: cString)
        }
        result.tokens += Int(whisper_full_n_tokens(ctx, index))
    }
    result.text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)

    timingReport.removeAll()
    whisper_print_timings(ctx)
    result.stages = StageTimings.parse(timingReport)
    let total = result.stages.fallbacks
    result.stages.fallbacks = max(0, total - retriesSeen)
    retriesSeen = total
    return result
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
}

let arguments = CommandLine.arguments
guard arguments.count >= 4, ["settings", "repeat"].contains(arguments[2]) else {
    print("usage: speed <model> settings|repeat <clip.wav>...")
    exit(2)
}
let mode = arguments[2]

let vocabulary = Config.load().vocabularyPrompt
print("vocabulary prompt: \(vocabulary.count) characters")
print("low power mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")

var contextParams = whisper_context_default_params()
contextParams.use_gpu = true
contextParams.flash_attn = true
guard let ctx = whisper_init_from_file_with_params(arguments[1], contextParams) else {
    print("could not load the model at \(arguments[1])")
    exit(1)
}

let clips: [(name: String, audio: [Float])] = arguments[3...].compactMap { path in
    guard let samples = loadSamples(path) else {
        print("could not read \(path)")
        return nil
    }
    return (URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, prepared(samples))
}

let app = Setting(name: "app")
let settings = [
    app,
    Setting(name: "no token limit", tokenLimit: { _ in 0 }),
    Setting(name: "beam 3", beam: 3),
    Setting(name: "greedy", beam: 0),
    Setting(name: "full window", window: { _ in 0 }),
]

// One throwaway pass of each search, so Metal has compiled its kernels.
if let first = clips.first {
    _ = decode(ctx, first.audio, app, prompt: vocabulary)
    _ = decode(ctx, first.audio, Setting(name: "greedy", beam: 0), prompt: vocabulary)
}

for clip in clips {
    let seconds = Double(clip.audio.count) / 16000
    print(String(format: "\n%@, %.1fs after trimming", clip.name, seconds))

    if mode == "repeat" {
        var texts: [String] = []
        var walls: [Double] = []
        for _ in 0..<4 {
            let result = decode(ctx, clip.audio, app, prompt: vocabulary)
            texts.append(result.text)
            walls.append(result.wall)
        }
        let different = Array(Set(texts)).sorted()
        print(String(
            format: "  %d different transcript(s) in 4 runs, %.2fs to %.2fs",
            different.count, walls.min() ?? 0, walls.max() ?? 0))
        for text in different { print("    \(text)") }
        continue
    }

    var reference = ""
    for setting in settings {
        var runs: [Timed] = []
        for _ in 0..<3 { runs.append(decode(ctx, clip.audio, setting, prompt: vocabulary)) }
        let last = runs[runs.count - 1]
        if setting.name == app.name { reference = last.text }
        print(String(
            format: "  %@ %.2fs (best %.2f)  encoder %.2f  decoder %.2f  %3d tokens  %d retries  %@",
            setting.name.padding(toLength: 15, withPad: " ", startingAt: 0),
            median(runs.map(\.wall)), runs.map(\.wall).min() ?? 0,
            last.stages.encode, last.stages.decode, last.tokens,
            runs.reduce(0) { $0 + $1.stages.fallbacks },
            last.text == reference ? "same text" : "differs: \(last.text)"))
    }
    print("  \(reference)")
}

whisper_free(ctx)
