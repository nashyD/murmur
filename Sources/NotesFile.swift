import Foundation

/// The file one meeting is written to, from its first second to its summary.
///
/// Every write happens off the main thread. The notes go in Documents, which
/// macOS guards: the first write waits there for as long as the permission
/// question is on screen, and it must not hold up the dictation key meanwhile.
final class NotesFile {
    enum Problem: Equatable {
        /// The chosen folder refused, and the notes went to `location` instead.
        case movedTo(URL)
        case cannotSave(String)
    }

    /// Something went wrong with saving. Reported once per kind, on the main queue.
    var onProblem: ((Problem) -> Void)?

    private let name: String
    private let folders: [URL]
    private let queue = DispatchQueue(label: "murmur.notes-file", qos: .utility)

    // Confined to `queue`.
    private var file: URL?
    private var lastWritten: Data?
    private var saidItFailed = false

    /// - Parameters:
    ///   - folder: where the user wants notes.
    ///   - fallback: somewhere that can always be written, for when that fails.
    init(name: String, folder: URL, fallback: URL) {
        self.name = name
        self.folders = [folder, fallback]
    }

    static var fallbackFolder: URL {
        ModelStore.directory.deletingLastPathComponent()
            .appendingPathComponent("Meeting Notes", isDirectory: true)
    }

    /// Replaces the whole file. `completion` gets its location, or nil if it
    /// could not be saved anywhere, on the main queue.
    func write(_ text: String, completion: ((URL?) -> Void)? = nil) {
        queue.async {
            let saved = self.save(Data(text.utf8))
            if let completion { DispatchQueue.main.async { completion(saved) } }
        }
    }

    /// Adds the summary once Claude has answered, which can be a minute after
    /// the meeting ended. If the file has been edited, renamed or deleted in
    /// that minute it is left alone and `summary` goes in a file beside it.
    func finish(with text: String, summary: String?, completion: @escaping (URL?) -> Void) {
        queue.async {
            var saved = self.file
            if let file = self.file, (try? Data(contentsOf: file)) == self.lastWritten {
                saved = self.save(Data(text.utf8))
            } else if let file = self.file, let summary {
                let base = file.deletingPathExtension().lastPathComponent + " summary"
                let beside = Self.unusedURL(for: base, in: file.deletingLastPathComponent())
                do {
                    try Data(summary.utf8).write(to: beside, options: .withoutOverwriting)
                    saved = beside
                } catch {
                    Log.error("could not write the summary: \(error.localizedDescription)")
                }
            }
            DispatchQueue.main.async { completion(saved) }
        }
    }

    /// For a meeting in which nothing was said.
    func discard() {
        queue.async {
            // Only ever a file this wrote and nobody has touched since.
            if let file = self.file, (try? Data(contentsOf: file)) == self.lastWritten {
                try? FileManager.default.removeItem(at: file)
            }
            self.file = nil
        }
    }

    /// Waits for writes already asked for, for the app quitting. Not for ever:
    /// the first write sits behind a permission question until it is answered.
    func flush(atMost seconds: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + seconds)
    }

    // MARK: - On the queue

    private func save(_ data: Data) -> URL? {
        if let file {
            do {
                try data.write(to: file, options: .atomic)
                lastWritten = data
                return file
            } catch {
                Log.error("could not write meeting notes: \(error.localizedDescription)")
            }
        }
        var reason = "the folder cannot be written"
        for (index, folder) in folders.enumerated() {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true)
                let url = Self.unusedURL(for: name, in: folder)
                try data.write(to: url, options: .withoutOverwriting)
                file = url
                lastWritten = data
                if index > 0 { report(.movedTo(url)) }
                return url
            } catch {
                reason = error.localizedDescription
                Log.error("could not save notes in \(folder.path): \(reason)")
            }
        }
        report(.cannotSave(reason))
        return nil
    }

    private func report(_ problem: Problem) {
        if case .cannotSave = problem {
            guard !saidItFailed else { return }
            saidItFailed = true
        }
        DispatchQueue.main.async { self.onProblem?(problem) }
    }

    /// `name.md`, or `name 2.md` when that is taken. Two meetings can start in
    /// the same minute, and the second used to write over the first.
    static func unusedURL(for name: String, in folder: URL) -> URL {
        var candidate = folder.appendingPathComponent(name + ".md")
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(name) \(number).md")
            number += 1
        }
        return candidate
    }
}
