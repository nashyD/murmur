import Foundation

/// Append-only record of what the app did, kept so a dictation that goes wrong
/// can be explained after the fact rather than guessed at.
///
/// Two sinks: a bounded in-memory ring the menu bar can show immediately, and a
/// rotating file for anything that happened before the app was being watched.
/// Both are cheap enough to call from the audio path.
enum Log {

    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    struct Entry {
        let at: Date
        let level: Level
        let message: String

        var line: String {
            "\(Log.stamp.string(from: at))  \(level.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0))  \(message)"
        }
    }

    private static let queue = DispatchQueue(label: "com.murmur.log", qos: .utility)
    private static let ringLock = NSLock()
    private static var ring: [Entry] = []
    private static let ringCapacity = 400

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static var fileURL: URL {
        // Tests point this somewhere else so they do not write into the log
        // the app's own history is read from.
        if let override = ProcessInfo.processInfo.environment["MURMUR_LOG_FILE"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return Config.configDirectory.appendingPathComponent("murmur.log")
    }

    /// Rotated at this size so the file cannot grow without bound on a machine
    /// that never restarts.
    private static let maxFileBytes = 512 * 1024

    static func debug(_ message: @autoclosure () -> String) { write(.debug, message()) }
    static func info(_ message: @autoclosure () -> String) { write(.info, message()) }
    static func warn(_ message: @autoclosure () -> String) { write(.warn, message()) }
    static func error(_ message: @autoclosure () -> String) { write(.error, message()) }

    private static func write(_ level: Level, _ message: String) {
        let entry = Entry(at: Date(), level: level, message: message)

        // Debug goes to the file only. Letting whisper's two-hundred-line load
        // dump into the ring would push out every app event before the user
        // ever opened the menu.
        if level != .debug {
            ringLock.lock()
            ring.append(entry)
            if ring.count > ringCapacity { ring.removeFirst(ring.count - ringCapacity) }
            ringLock.unlock()
        }

        queue.async { appendToFile(entry) }
    }

    /// Newest last.
    ///
    /// Debug entries are excluded by default: whisper's model-load dump is two
    /// hundred lines of Metal capabilities, and a diagnostics report that is
    /// mostly that is a diagnostics report nobody reads.
    static func recent(_ count: Int = 200, includingDebug: Bool = false) -> [Entry] {
        ringLock.lock()
        defer { ringLock.unlock() }
        let filtered = includingDebug ? ring : ring.filter { $0.level != .debug }
        return Array(filtered.suffix(count))
    }

    static func recentText(_ count: Int = 200, includingDebug: Bool = false) -> String {
        recent(count, includingDebug: includingDebug).map(\.line).joined(separator: "\n")
    }

    // MARK: - File sink

    /// Held open across writes. Model load alone emits about two hundred lines,
    /// and opening, seeking and closing the file for each one is a lot of
    /// syscalls to spend on logging.
    private static var handle: FileHandle?
    private static var bytesWritten = 0

    /// Everything below runs on `queue`, so the handle needs no lock of its own.
    private static func appendToFile(_ entry: Entry) {
        guard let data = (entry.line + "\n").data(using: .utf8) else { return }

        if handle == nil { openHandle() }
        guard let handle else { return }

        try? handle.write(contentsOf: data)
        bytesWritten += data.count

        if bytesWritten > maxFileBytes { rotate() }
    }

    private static func openHandle() {
        let url = fileURL
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        if !manager.fileExists(atPath: url.path) {
            manager.createFile(atPath: url.path, contents: nil)
        }
        guard let opened = try? FileHandle(forWritingTo: url) else { return }
        bytesWritten = (try? opened.seekToEnd()).map(Int.init) ?? 0
        handle = opened
    }

    private static func rotate() {
        try? handle?.close()
        handle = nil

        let url = fileURL
        let previous = url.deletingLastPathComponent().appendingPathComponent("murmur.log.1")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: url, to: previous)
        bytesWritten = 0
        openHandle()
    }
}
