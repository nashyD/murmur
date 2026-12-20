import AppKit
import Foundation

/// Refuses to start when another copy is already running.
///
/// Two instances both install an event tap, so every dictation is recorded
/// twice and pasted twice. It happens easily: launchd starts one at login and
/// double-clicking the app in Finder starts another.
///
/// A POSIX lock rather than a LaunchServices query, because the launch agent
/// runs the executable directly and the kernel releases the lock on exit however
/// the process dies, including a crash.
private func claimSingleInstanceLock() -> Bool {
    let directory = Config.configDirectory
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let path = directory.appendingPathComponent("murmur.lock").path
    let descriptor = open(path, O_CREAT | O_RDWR, 0o644)
    guard descriptor >= 0 else { return true }  // cannot lock; better to run than not

    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        close(descriptor)
        return false
    }

    // Deliberately leaked: the lock lives exactly as long as the process.
    lockDescriptor = descriptor
    return true
}

private var lockDescriptor: Int32 = -1

// `Murmur --render-setup <folder>` writes a picture of each state of the
// first-run window and exits. Nothing else starts: no model, no key listener.
if let flag = CommandLine.arguments.firstIndex(of: "--render-setup"),
   flag + 1 < CommandLine.arguments.count {
    _ = NSApplication.shared
    let folder = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let path = ModelStore.defaultModelPath
    typealias State = SetupWindowController.State
    let states: [(String, State)] = [
        ("setup-1-first-run", State(
            model: .missing(megabytes: 1625), microphone: .undetermined,
            accessibility: false, hotkeyName: "Right Option", modelPath: path)),
        ("setup-2-downloading", State(
            model: .downloading(0.42), microphone: .granted,
            accessibility: false, hotkeyName: "Right Option", modelPath: path)),
        ("setup-3-ready", State(
            model: .ready, microphone: .granted,
            accessibility: true, hotkeyName: "Right Option", modelPath: path)),
        ("setup-4-problems", State(
            model: .failed("The download did not match its checksum and was discarded"),
            microphone: .denied, accessibility: false,
            hotkeyName: "Right Option", modelPath: path)),
    ]
    var failed = false
    for (name, state) in states {
        for dark in [false, true] {
            let file = name + (dark ? "-dark" : "") + ".png"
            let controller = SetupWindowController()
            let ok = controller.renderPNG(
                state, dark: dark, to: folder.appendingPathComponent(file))
            print("\(ok ? "wrote" : "FAILED") \(file)")
            if !ok { failed = true }
        }
    }
    exit(failed ? 1 : 0)
}

guard claimSingleInstanceLock() else {
    FileHandle.standardError.write(
        Data("Murmur is already running; this instance is exiting.\n".utf8))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
