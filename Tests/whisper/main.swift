import AVFoundation
import Foundation

// End-to-end check: load the model, transcribe a WAV, run the formatter, and
// report the latency of each stage.

let args = CommandLine.arguments
guard args.count > 1 else {
    print("usage: whisper_test <path-to-wav>")
    exit(2)
}
let wavPath = args[1]

var config = Config.default
if let override = ProcessInfo.processInfo.environment["MURMUR_MODEL"], !override.isEmpty {
    config.modelPath = override
}
let formatter = TextFormatter(config: config)
let engine = WhisperEngine(config: config)

// Read the WAV and convert to the 16 kHz mono float stream whisper expects.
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

guard let samples = loadSamples(wavPath) else {
    print("could not read \(wavPath)")
    exit(1)
}

let audioSeconds = Double(samples.count) / 16000.0
print(String(format: "audio:        %.2fs (%d samples)", audioSeconds, samples.count))

let semaphore = DispatchSemaphore(value: 0)
let loadStart = Date()

engine.load { result in
    let loadTime = Date().timeIntervalSince(loadStart)
    switch result {
    case .failure(let error):
        print("model load failed: \(error.message)")
        exit(1)
    case .success:
        print(String(format: "model load:   %.2fs", loadTime))
    }

    let transcribeStart = Date()
    engine.transcribe(samples: samples) { result in
        let transcribeTime = Date().timeIntervalSince(transcribeStart)
        switch result {
        case .failure(let error):
            print("transcription failed: \(error.message)")
            exit(1)
        case .success(let transcription):
            let raw = transcription.text
            print(String(format: "transcribe:   %.2fs  (%.1fx realtime)",
                         transcribeTime, audioSeconds / transcribeTime))
            print("silent:       \(transcription.likelySilent)")

            let formatStart = Date()
            let formatted = formatter.format(raw, likelySilent: transcription.likelySilent)
            let formatTime = Date().timeIntervalSince(formatStart)
            print(String(format: "format:       %.4fs", formatTime))

            print("\n--- raw ---\n\(raw)")
            print("\n--- formatted ---\n\(formatted)")
            engine.shutdown()
            semaphore.signal()
        }
    }
}

// The engine hands results back on the main queue, so pump it while waiting.
while semaphore.wait(timeout: .now() + 0.01) == .timedOut {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
