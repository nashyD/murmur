import AppKit
import Foundation

/// One completed dictation.
struct HistoryEntry: Codable {
    let text: String
    let at: Date
    /// Which app had focus when it was pasted, so a list of transcripts is
    /// scannable rather than a wall of sentences.
    let application: String?
    let audioSeconds: Double
}

/// The last few dictations, so a paste that went into the wrong window is one
/// click from being recovered rather than something to say again.
///
/// In memory by default. Writing every transcript to disk is a real change in
/// what this app leaves behind on the machine, so it only happens if the user
/// turns `persistHistory` on.
final class History {
    private(set) var entries: [HistoryEntry] = []
    private let limit: Int
    private let persists: Bool

    private static var fileURL: URL {
        Config.configDirectory.appendingPathComponent("history.json")
    }

    init(limit: Int, persists: Bool) {
        self.limit = max(0, limit)
        self.persists = persists
        if persists { entries = Self.loadFromDisk(limit: self.limit) }
    }

    var isEmpty: Bool { entries.isEmpty }

    var latest: HistoryEntry? { entries.first }

    /// Newest first.
    func record(text: String, application: String?, audioSeconds: Double) {
        guard limit > 0, !text.isEmpty else { return }

        entries.insert(
            HistoryEntry(
                text: text, at: Date(), application: application, audioSeconds: audioSeconds),
            at: 0)
        if entries.count > limit { entries.removeLast(entries.count - limit) }
        if persists { saveToDisk() }
    }

    func clear() {
        entries.removeAll()
        if persists {
            try? FileManager.default.removeItem(at: Self.fileURL)
        }
    }

    /// The name of the frontmost application, for labelling an entry.
    static var frontmostApplicationName: String? {
        NSWorkspace.shared.frontmostApplication?.localizedName
    }

    // MARK: - Persistence

    private func saveToDisk() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(entries) else { return }

        let url = Self.fileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func loadFromDisk(limit: Int) -> [HistoryEntry] {
        guard limit > 0, let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([HistoryEntry].self, from: data) else {
            Log.warn("history file could not be read; starting a fresh one")
            return []
        }
        return Array(decoded.prefix(limit))
    }
}
