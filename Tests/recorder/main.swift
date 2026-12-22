import AVFoundation
import Foundation

// Regression test for the SIGABRT in AudioRecorder.
//
// The crash needed two presses: the first left a tap installed after
// engine.start() threw, and the second installed a tap on the same bus, which
// raises an Objective-C exception and aborts. Any repeated start() must now
// either succeed or throw, and never abort.

let recorder = AudioRecorder()
var aborted = true  // flipped only if we reach the end

print("mic authorization: ", terminator: "")
switch AVCaptureDevice.authorizationStatus(for: .audio) {
case .authorized: print("authorized")
case .notDetermined: print("not determined")
case .denied: print("denied")
case .restricted: print("restricted")
@unknown default: print("unknown")
}
print()

// Repeated starts with no intervening stop. Under the old code the second
// iteration reached installTap on an already-tapped bus and killed the process.
for attempt in 1...5 {
    do {
        try recorder.start()
        print("attempt \(attempt): started (recording = \(recorder.isRecording))")
    } catch {
        let detail = (error as? RecorderError)?.errorDescription ?? error.localizedDescription
        print("attempt \(attempt): threw cleanly — \(detail)")
    }
}

print()

// stop() must be safe even when nothing was ever started, and safe repeatedly.
for attempt in 1...3 {
    let (samples, duration, _) = recorder.stop()
    print(String(format: "stop %d: %d samples, %.2fs", attempt, samples.count, duration))
}

print()

// Full cycles, which is what normal use looks like.
for cycle in 1...3 {
    do {
        try recorder.start()
        Thread.sleep(forTimeInterval: 0.2)
        let (samples, duration, _) = recorder.stop()
        print(String(format: "cycle %d: captured %d samples in %.2fs", cycle, samples.count, duration))
    } catch {
        let detail = (error as? RecorderError)?.errorDescription ?? error.localizedDescription
        print("cycle \(cycle): threw cleanly — \(detail)")
    }
}

aborted = false
print()
print(aborted ? "ABORTED" : "survived every path without aborting")
exit(0)
