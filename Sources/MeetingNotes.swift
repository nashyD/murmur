import Foundation

/// Who a stretch of a meeting came from. There are only two, because there are
/// only two places sound comes from: this Mac's microphone, and whatever this
/// Mac is playing. Everyone on the far end of a call arrives as one voice.
enum Speaker: String, Equatable {
    case me = "Me"
    case them = "Them"
}

/// One transcribed stretch of a meeting.
struct NoteEntry: Equatable {
    /// Seconds from the start of the meeting.
    var start: TimeInterval
    var end: TimeInterval
    var speaker: Speaker
    var text: String
}

/// A meeting as it will be saved: the transcript, and a summary if there is one.
///
/// Nothing in here touches audio or the network, which is what lets every rule
/// about how notes read be tested with strings.
struct MeetingNotes {
    var startedAt: Date
    var duration: TimeInterval = 0
    private(set) var entries: [NoteEntry] = []
    /// Markdown written by Claude, or nil when the notes are transcript-only.
    var summary: String?
    var title: String?
    /// Whether this Mac's own audio was being captured, and whether any of it
    /// was ever audible. Both feed the one line of advice the notes can carry.
    var capturedSystemAudio = false
    var heardSystemAudio = false
    /// Why there is no summary, in words for the reader. Nil when there is one
    /// or when none was asked for.
    var summaryNote: String?

    init(startedAt: Date) {
        self.startedAt = startedAt
    }

    // MARK: - Building

    /// Adds an entry, keeping the transcript in the order things were said.
    /// The two tracks are decoded independently, so entries arrive out of order.
    mutating func add(_ entry: NoteEntry) {
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var cleaned = entry
        cleaned.text = text

        // With speakers and no headphones, the microphone hears the far end too
        // and the same sentence shows up twice. The copy that came through the
        // microphone is the one to drop, whichever of the two arrives first.
        switch cleaned.speaker {
        case .me:
            if isEcho(cleaned) { return }
        case .them:
            entries.removeAll { existing in
                existing.speaker == .me
                    && Self.overlap(existing, cleaned)
                    && Self.echoes(existing.text, of: cleaned.text)
            }
        }

        let index = entries.firstIndex { $0.start > cleaned.start } ?? entries.count
        entries.insert(cleaned, at: index)
    }

    private func isEcho(_ candidate: NoteEntry) -> Bool {
        entries.contains { existing in
            existing.speaker == .them
                && Self.overlap(existing, candidate)
                && Self.echoes(candidate.text, of: existing.text)
        }
    }

    /// Two stretches that were happening at the same time, give or take the
    /// delay of sound crossing a room and a chunk boundary landing differently.
    private static func overlap(_ a: NoteEntry, _ b: NoteEntry) -> Bool {
        a.start < b.end + 4 && b.start < a.end + 4
    }

    /// Whether `candidate` is the same words as `original`, heard a second time.
    ///
    /// Judged on the share of the candidate's words found in the original, and
    /// only for stretches long enough to judge: two people saying "yeah, okay"
    /// at the same moment is a conversation, not an echo.
    static func echoes(_ candidate: String, of original: String) -> Bool {
        let words = Self.words(candidate)
        guard words.count >= 5 else { return false }
        var available = [String: Int]()
        for word in Self.words(original) { available[word, default: 0] += 1 }
        var matched = 0
        for word in words {
            if let count = available[word], count > 0 {
                available[word] = count - 1
                matched += 1
            }
        }
        return Double(matched) / Double(words.count) >= 0.6
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    // MARK: - Reading

    /// The transcript as turns: consecutive stretches from the same speaker
    /// joined into one, the way a person would write it down.
    var turns: [NoteEntry] {
        var result: [NoteEntry] = []
        for entry in entries {
            if var last = result.last, last.speaker == entry.speaker,
               entry.start - last.end < 45 {
                last.text += " " + entry.text
                last.end = max(last.end, entry.end)
                result[result.count - 1] = last
            } else {
                result.append(entry)
            }
        }
        return result
    }

    var isEmpty: Bool { entries.isEmpty }

    var wordCount: Int {
        entries.reduce(0) { $0 + Self.words($1.text).count }
    }

    /// The transcript as plain lines, for the summary request.
    var plainTranscript: String {
        turns.map { "\($0.speaker.rawValue): \($0.text)" }.joined(separator: "\n\n")
    }

    // MARK: - Writing

    static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    private static func durationWords(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "under a minute" }
        if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        let hours = minutes / 60
        let rest = minutes % 60
        let hourWords = hours == 1 ? "1 hour" : "\(hours) hours"
        return rest == 0 ? hourWords : "\(hourWords) \(rest) min"
    }

    /// File name for the notes of a meeting that started at `date`. Sortable,
    /// and free of the characters Finder and iCloud dislike.
    static func fileName(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "\(formatter.string(from: date)) Meeting notes.md"
    }

    /// The whole document. `live` marks a meeting still in progress.
    func markdown(live: Bool = false, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE, MMMM d, yyyy 'at' h:mm a"

        var lines: [String] = []
        lines.append("# \(title?.isEmpty == false ? title! : "Meeting notes")")
        lines.append("")
        var facts = [formatter.string(from: startedAt)]
        if live {
            facts.append("recording")
        } else {
            facts.append(Self.durationWords(duration))
        }
        lines.append(facts.joined(separator: " · "))
        lines.append("")

        if let summary, !summary.isEmpty {
            lines.append(summary.trimmingCharacters(in: .whitespacesAndNewlines))
            lines.append("")
        } else if let summaryNote, !live {
            lines.append("_\(summaryNote)_")
            lines.append("")
        }

        if capturedSystemAudio, !heardSystemAudio, !live, duration >= 20 {
            lines.append(
                "_No computer audio was heard during this meeting, so only the microphone is "
                    + "below. If the other side was talking, allow Murmur under System Settings, "
                    + "Privacy & Security, Screen & System Audio Recording, System Audio "
                    + "Recording Only._")
            lines.append("")
        }

        lines.append("## Transcript")
        lines.append("")
        if entries.isEmpty {
            lines.append(live ? "_Listening…_" : "_Nothing was said._")
            lines.append("")
        }
        for turn in turns {
            lines.append("**\(turn.speaker.rawValue)** `\(Self.timestamp(turn.start))`  ")
            lines.append(turn.text)
            lines.append("")
        }

        lines.append("---")
        lines.append(
            "Transcribed on this Mac by Murmur. The audio was not saved.")
        return lines.joined(separator: "\n") + "\n"
    }
}
