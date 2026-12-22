import AVFoundation
import Foundation

// Runs two audio files through the meeting transcriber as if they were the two
// sides of a call, and prints the notes that come out.
//
//   murmur_notes_test <me.wav> <them.wav> [--summary] [--model <id>] [--gap <s>]
//
// The files are fed in half-second slices, alternating, the way live audio
// arrives. --summary also asks Claude for the summary, which is a billed call.
// --gap pretends capture dropped out for that many seconds at the 26 second
// mark, the way it does when headphones are plugged in: everything after it
// should be stamped that much later and stay in order.

let arguments = CommandLine.arguments
guard arguments.count > 2 else {
    print("usage: murmur_notes_test <me.wav> <them.wav> [--summary] [--model <id>]")
    exit(2)
}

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

guard let me = loadSamples(arguments[1]), let them = loadSamples(arguments[2]) else {
    print("could not read the audio files")
    exit(2)
}

var config = Config.default
if let override = ProcessInfo.processInfo.environment["MURMUR_MODEL"], !override.isEmpty {
    config.modelPath = override
}
if let flag = arguments.firstIndex(of: "--model"), flag + 1 < arguments.count {
    config.notesModel = arguments[flag + 1]
}
config.modelIdleMinutes = 0
config.llmUseCLISignIn = true   // running this with --summary is the opt-in
guard FileManager.default.fileExists(atPath: config.modelPath) else {
    print("model missing at \(config.modelPath); set MURMUR_MODEL")
    exit(2)
}

WhisperEngine.captureLibraryLogging()
let engine = WhisperEngine(config: config)
let transcriber = MeetingTranscriber(
    engine: engine, formatter: TextFormatter(config: config), mender: { SentenceMender.mend($0) })
var notes = MeetingNotes(startedAt: Date())
notes.capturedSystemAudio = true
transcriber.onEntry = { entry in
    notes.add(entry)
    print(String(
        format: "  %@ %@-%@  %@", entry.speaker.rawValue.padding(toLength: 4, withPad: " ", startingAt: 0),
        MeetingNotes.timestamp(entry.start), MeetingNotes.timestamp(entry.end), entry.text))
}
transcriber.onSystemAudioHeard = { notes.heardSystemAudio = true }

func spin(until done: () -> Bool) {
    while !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
}

var loaded = false
engine.load { _ in loaded = true }
spin { loaded }

var gap: Double?
if let flag = arguments.firstIndex(of: "--gap"), flag + 1 < arguments.count {
    gap = Double(arguments[flag + 1])
}
let origin = Date(timeIntervalSince1970: 0)
if gap != nil { transcriber.begin(at: origin) }
func heardAt(_ endSample: Int) -> Date? {
    guard let gap else { return nil }
    let seconds = Double(endSample) / 16000
    return origin.addingTimeInterval(seconds + (seconds > 26 ? gap : 0))
}

let started = Date()
let slice = 8000
var position = 0
let longest = max(me.count, them.count)
print("\nPieces as they are decoded:")
while position < longest {
    if position < me.count {
        let end = min(position + slice, me.count)
        transcriber.append(Array(me[position..<end]), speaker: .me, at: heardAt(end))
    }
    if position < them.count {
        let end = min(position + slice, them.count)
        transcriber.append(Array(them[position..<end]), speaker: .them, at: heardAt(end))
    }
    position += slice
    RunLoop.main.run(until: Date().addingTimeInterval(0.001))
}
var finished = false
transcriber.finish { finished = true }
spin { finished }
notes.duration = Double(longest) / 16000
let elapsed = Date().timeIntervalSince(started)

if arguments.contains("--summary") {
    var summarized = false
    NotesSummarizer(config: config).summarize(notes) { result in
        switch result {
        case .success(let summary):
            notes.summary = summary.markdown
            notes.title = summary.title
        case .failure(let failure):
            notes.summaryNote = failure.note
        }
        summarized = true
    }
    spin { summarized }
}

print("\n----- notes -----\n")
print(notes.markdown())
print(String(
    format: "%.0f s of meeting transcribed in %.1f s (%.0fx), %d words",
    notes.duration, elapsed, notes.duration / max(elapsed, 0.001), notes.wordCount))
engine.shutdown()
exit(notes.isEmpty ? 1 : 0)
