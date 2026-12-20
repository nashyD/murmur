import AVFoundation
import Foundation

// Engine lifecycle: what loading, warming, releasing and reloading the model
// cost in seconds and in memory. Run by hand; `Tests/run.sh` only compiles it.
//
//   murmur_engine_test <wav> [--idle <seconds>]
//
// With --idle it also waits that long with the model loaded, twice, to compare
// a decode against a model that has gone cold with one that was warmed first.
// ggml drops its residency after 180 s, so 200 is the smallest interesting value.

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    print("usage: murmur_engine_test <path-to-wav> [--idle <seconds>]")
    exit(2)
}
var idleSeconds: Double = 0
if let flag = arguments.firstIndex(of: "--idle"), flag + 1 < arguments.count {
    idleSeconds = Double(arguments[flag + 1]) ?? 0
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

/// What Activity Monitor calls Memory: the process's physical footprint, which
/// on Apple silicon includes the Metal buffers the model lives in.
func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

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

func wait(_ seconds: Double) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

func line(_ label: String, _ value: String) {
    print("  " + label.padding(toLength: 46, withPad: " ", startingAt: 0) + value)
}

guard let speech = loadSamples(arguments[1]) else {
    print("could not read \(arguments[1])")
    exit(2)
}
// A dictation-sized clip: the first five seconds.
let clip = Array(speech.prefix(5 * 16000))

var config = Config.default
if let override = ProcessInfo.processInfo.environment["MURMUR_MODEL"] {
    config.modelPath = override
}
config.modelIdleMinutes = 0   // nothing here should be released behind the test's back
config.unloadUnderMemoryPressure = false
guard FileManager.default.fileExists(atPath: config.modelPath) else {
    print("model missing at \(config.modelPath); set MURMUR_MODEL")
    exit(2)
}

WhisperEngine.captureLibraryLogging()
let engine = WhisperEngine(config: config)

func decodeSeconds() -> Double {
    let started = Date()
    let result: Result<Transcription, MurmurError> = synchronously { done in
        engine.transcribe(samples: clip, completion: done)
    }
    if case .failure(let error) = result { print("decode failed: \(error.message)"); exit(1) }
    return Date().timeIntervalSince(started)
}

func loadSeconds() -> Double {
    let started = Date()
    let result: Result<Void, MurmurError> = synchronously { done in engine.load(completion: done) }
    if case .failure(let error) = result { print("load failed: \(error.message)"); exit(1) }
    return Date().timeIntervalSince(started)
}

func settle() {
    let _: Bool = synchronously { done in engine.whenIdle { done(true) } }
}

print("\nEngine lifecycle (\((config.modelPath as NSString).lastPathComponent))")
line("footprint before loading", String(format: "%.0f MB", footprintMB()))

// 1. Straight after a load, with the warm-up pushed aside by a real decode.
let firstLoad = loadSeconds()
let coldDecode = decodeSeconds()
line("load", String(format: "%.2f s", firstLoad))
line("first decode, no warm-up", String(format: "%.2f s", coldDecode))
let hotDecode = decodeSeconds()
line("second decode", String(format: "%.2f s", hotDecode))
let loadedFootprint = footprintMB()
line("footprint loaded", String(format: "%.0f MB", loadedFootprint))

// 2. Release and look at what comes back.
let _: Bool = synchronously { done in engine.release { done(true) } }
wait(1)
let restingFootprint = footprintMB()
line("footprint released", String(format: "%.0f MB", restingFootprint))

// 3. Reload the way a key-down does, let the warm-up finish, then decode.
var started = Date()
engine.prepare()
settle()
let prepareSeconds = Date().timeIntervalSince(started)
let warmedDecode = decodeSeconds()
line("reload + warm-up on key-down", String(format: "%.2f s", prepareSeconds))
line("first decode after that", String(format: "%.2f s", warmedDecode))

// 4. A dictation that ends before the reload does: key down, half a second of
// talking, key up. The whole wait is what the user sees after letting go.
let _: Bool = synchronously { done in engine.release { done(true) } }
started = Date()
engine.prepare()
wait(0.5)
let afterShortHold = decodeSeconds()
line("released, 0.5 s hold, wait after key-up", String(format: "%.2f s", afterShortHold))

// 5. Does releasing really give the memory back, every time?
var cycle: [Double] = []
for _ in 0..<4 {
    let _: Bool = synchronously { done in engine.release { done(true) } }
    wait(0.5)
    engine.prepare()
    settle()
    _ = decodeSeconds()
    cycle.append(footprintMB())
}
let _: Bool = synchronously { done in engine.release { done(true) } }
wait(1)
line("footprint over 4 more load cycles",
     cycle.map { String(format: "%.0f", $0) }.joined(separator: ", ") + " MB")
line("footprint released at the end", String(format: "%.0f MB", footprintMB()))

// 6. Optional: a model left loaded past ggml's residency window.
if idleSeconds > 0 {
    engine.prepare()
    settle()
    _ = decodeSeconds()
    print("\n  waiting \(Int(idleSeconds)) s with the model loaded and untouched…")
    wait(idleSeconds)
    let stale = decodeSeconds()
    line("decode after \(Int(idleSeconds)) s idle, no warm-up", String(format: "%.2f s", stale))

    print("  waiting \(Int(idleSeconds)) s again…")
    wait(idleSeconds)
    started = Date()
    engine.prepare()
    settle()
    let warm = Date().timeIntervalSince(started)
    let afterWarm = decodeSeconds()
    line("warm-up after \(Int(idleSeconds)) s idle", String(format: "%.2f s", warm))
    line("decode after that warm-up", String(format: "%.2f s", afterWarm))
}

engine.shutdown()
print("")
