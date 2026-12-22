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
    /// Carries straight on from the same speaker's previous entry, which was
    /// only ended because it had grown too long to transcribe in one go.
    var continues = false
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
    /// Capture was lost for part of the meeting, and speech that was recorded
    /// but could not be transcribed. The notes say so when any of it happened.
    var lostMicrophone = false
    var lostSystemAudio = false
    var lostSeconds: TimeInterval = 0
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

        let index = entries.firstIndex { $0.start > cleaned.start } ?? entries.count
        entries.insert(cleaned, at: index)
        dropEchoes(near: cleaned)
    }

    /// With speakers and no headphones, the microphone hears the far end too
    /// and the same sentence shows up twice. The copy that came through the
    /// microphone is the one to drop, whichever of the two arrives first.
    private mutating func dropEchoes(near entry: NoteEntry) {
        let all = entries
        entries.removeAll { candidate in
            guard candidate.speaker == .me,
                  candidate == entry || Self.overlap(candidate, entry) else { return false }
            // The two tracks are cut at different moments, so one echo can
            // straddle several pieces of what the other side said.
            let original = all
                .filter { $0.speaker == .them && Self.overlap($0, candidate) }
                .map(\.text).joined(separator: " ")
            return Self.echoes(candidate.text, of: original)
        }
    }

    /// Two stretches that were happening at the same time, give or take the
    /// delay of sound crossing a room and a cut landing differently.
    private static func overlap(_ a: NoteEntry, _ b: NoteEntry) -> Bool {
        a.start < b.end + 1.5 && b.start < a.end + 1.5
    }

    /// Whether `candidate` is the same words as `original`, heard a second time.
    ///
    /// Most of the words have to be there, and enough of them side by side in
    /// the same order. The first test alone is not evidence: "I think that
    /// would work" can be assembled from any long enough answer, and a reply
    /// like it used to vanish from the notes. Only stretches long enough to
    /// judge are judged. Two people saying "yeah, okay" at the same moment is a
    /// conversation.
    static func echoes(_ candidate: String, of original: String) -> Bool {
        let words = Self.words(candidate)
        guard words.count >= 5 else { return false }
        let source = Self.words(original)
        let pairsNeeded = words.count < 8 ? 0.6 : 0.4
        return share(of: words, in: source) >= 0.6
            && share(of: pairs(words), in: pairs(source)) >= pairsNeeded
    }

    private static func pairs(_ words: [String]) -> [String] {
        zip(words, words.dropFirst()).map { "\($0) \($1)" }
    }

    /// How much of `items` can be found in `source`, each used once.
    private static func share(of items: [String], in source: [String]) -> Double {
        guard !items.isEmpty else { return 0 }
        var available = [String: Int]()
        for item in source { available[item, default: 0] += 1 }
        var matched = 0
        for item in items {
            if let count = available[item], count > 0 {
                available[item] = count - 1
                matched += 1
            }
        }
        return Double(matched) / Double(items.count)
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
                last.text = entry.continues
                    ? Self.rejoin(last.text, entry.text)
                    : last.text + " " + entry.text
                last.end = max(last.end, entry.end)
                result[result.count - 1] = last
            } else {
                result.append(entry)
            }
        }
        return result
    }

    /// Puts back together a turn that was cut because it had grown too long.
    ///
    /// The cut goes where the speaker was quietest, which can still be inside a
    /// word. Whisper then completes that word on both sides: "we can finally
    /// turn." and "Turn off the old script." One of the two goes, and so does
    /// the full stop, since nobody ends a sentence halfway through a word.
    private static func rejoin(_ first: String, _ second: String) -> String {
        guard let end = words(first).last, end.count > 1, end == words(second).first,
              let rest = second.firstIndex(of: " ")
        else { return SentenceMender.mend(pieces: [first, second]) }
        return first.trimmingCharacters(in: CharacterSet(charactersIn: ".?!,… "))
            + second[rest...]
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

    /// What is missing from the transcript, in words for the reader, or nil.
    var gapsNote: String? {
        var gaps: [String] = []
        if lostMicrophone { gaps.append("The microphone stopped working for part of this meeting.") }
        if lostSystemAudio {
            gaps.append(capturedSystemAudio
                ? "This Mac's audio could not be recorded for part of this meeting."
                : "This Mac's audio could not be recorded, so only the microphone is here.")
        }
        if lostSeconds >= 1 {
            gaps.append("About \(Int(lostSeconds.rounded())) seconds of speech could not be "
                + "transcribed.")
        }
        return gaps.isEmpty ? nil : gaps.joined(separator: " ")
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

        if !live, let gaps = gapsNote {
            lines.append("_\(gaps)_")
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
