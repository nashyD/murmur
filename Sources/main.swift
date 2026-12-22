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
            model: .missing(megabytes: ModelStore.standard.megabytes), microphone: .undetermined,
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

// `Murmur --render-pill <folder>` does the same for the pill.
if let flag = CommandLine.arguments.firstIndex(of: "--render-pill"),
   flag + 1 < CommandLine.arguments.count {
    let folder = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    exit(Pill.renderPNGs(to: folder) ? 0 : 1)
}

// `Murmur --render-settings <folder>` draws the settings window: the way a new
// user finds it, then with a key saved, and then the parts that come and go.
if let flag = CommandLine.arguments.firstIndex(of: "--render-settings"),
   flag + 1 < CommandLine.arguments.count {
    _ = NSApplication.shared
    let folder = URL(fileURLWithPath: CommandLine.arguments[flag + 1], isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let states: [(String, (SettingsModel) -> Void)] = [
        ("settings-1-new", { _ in }),
        ("settings-2-set-up", {
            $0.keySource = "API key saved in your Keychain."
            $0.hasSavedKey = true
        }),
        ("settings-3-asking", {
            $0.isAskingForKey = true
            $0.key = .newMouse
        }),
        ("settings-4-long-list", { model in
            model.newWord = (1...60).map { "Project \($0 * 37)" }.joined(separator: ", ")
            model.addNewWord()
            model.config.hotkeyMode = .toggle
            model.key = .keyboard(.fn)
            model.globeKeyIsTaken = true
        }),
        ("settings-5-mistake", { $0.problem = "Line 12 is missing a comma." }),
    ]
    var ok = true
    for (name, prepare) in states {
        for dark in [false, true] {
            let settings = SettingsWindowController(config: .default)
            prepare(settings.model)
            let file = name + (dark ? "-dark" : "") + ".png"
            if !settings.renderPNG(to: folder.appendingPathComponent(file), dark: dark) { ok = false }
        }
    }
    exit(ok ? 0 : 1)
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
