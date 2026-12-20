import Foundation
import NaturalLanguage

/// Reads finished dictations and looks for the flaws a person would see at a
/// glance: a capital in the middle of a sentence, a sentence with no verb, a
/// question mark where nothing was asked, two words run together.
///
/// It fixes nothing. Its job is to say where the output is still wrong, so
/// the rules that write it can be improved from evidence instead of memory.
/// Every check is a guess about text, so each one is tuned to stay quiet
/// unless the flaw is plain.
enum OutputReview {
    enum Kind: String, Codable, CaseIterable {
        /// "the output.The next thing"
        case missingSpace
        /// "to improve the Output"
        case strayCapital
        /// A sentence with no verb: "The only thing they did not."
        case fragment
        /// A sentence that opens on a verb with no subject: "Was the photo."
        case noSubject
        /// A question mark on something that does not ask: "The output of this?"
        case oddQuestion
        /// A sentence that starts in lower case.
        case lowercaseStart
        /// "the the"
        case doubledWord
        /// " ," or ",." or ".."
        case doubledMark
        /// A sentence that stops on "the", "of" or "and".
        case unfinished
        /// Many very short sentences in a row.
        case choppy

        var label: String {
            switch self {
            case .missingSpace: return "missing space"
            case .strayCapital: return "stray capital"
            case .fragment: return "sentence with no verb"
            case .noSubject: return "verb with no subject"
            case .oddQuestion: return "question mark on a statement"
            case .lowercaseStart: return "lower-case start"
            case .doubledWord: return "doubled word"
            case .doubledMark: return "doubled punctuation"
            case .unfinished: return "unfinished sentence"
            case .choppy: return "choppy"
            }
        }
    }

    struct Flaw: Equatable {
        var kind: Kind
        /// The sentence the flaw sits in, with its neighbour where that helps.
        var excerpt: String
    }

    static func flaws(in text: String, names: Set<String> = []) -> [Flaw] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        var found: [Flaw] = []
        found += runTogether(text)
        found += doubledMarks(text)
        found += doubledWords(text)

        let readings = SentenceMender.readings(of: text)
        for (index, reading) in readings.enumerated() {
            let previous = index > 0 ? readings[index - 1].text + " " : ""
            let next = index + 1 < readings.count ? " " + readings[index + 1].text : ""
            let around = clipped(previous + reading.text + next)

            if let first = reading.text.unicodeScalars.first,
               CharacterSet.lowercaseLetters.contains(first), index > 0 {
                found.append(Flaw(kind: .lowercaseStart, excerpt: around))
            }
            if reading.endsUnfinished, !reading.stop.isEmpty {
                found.append(Flaw(kind: .unfinished, excerpt: around))
            } else if reading.stop == ".", reading.opensOnPredicate, reading.plain.count > 2 {
                found.append(Flaw(kind: .noSubject, excerpt: around))
            } else if reading.stop == ".", !reading.hasVerb, !reading.opensCasually,
                      !opensLikeCommand(reading), reading.plain.count >= 4, readings.count > 1 {
                found.append(Flaw(kind: .fragment, excerpt: around))
            } else if reading.stop == "?", !reading.asks, !reading.hasVerb, reading.plain.count >= 3 {
                found.append(Flaw(kind: .oddQuestion, excerpt: around))
            }
            for word in strayCapitals(in: reading, names: names) {
                found.append(Flaw(kind: .strayCapital, excerpt: "\(word): " + clipped(reading.text)))
            }
        }

        let counts = readings.filter { !$0.stop.isEmpty }.map(\.plain.count)
        if counts.count >= 4, counts.reduce(0, +) >= 18,
           Double(counts.reduce(0, +)) / Double(counts.count) <= 4.5 {
            found.append(Flaw(kind: .choppy, excerpt: clipped(text)))
        }
        return found
    }

    /// "Post it in the channel", "Email the client": a verb the tagger took
    /// for a noun, with its object straight after it.
    private static func opensLikeCommand(_ reading: SentenceMender.Reading) -> Bool {
        guard reading.plain.count > 1, !determiners.contains(reading.plain[0]) else { return false }
        return objectOpeners.contains(reading.plain[1])
    }

    private static let objectOpeners: Set<String> = [
        "it", "me", "us", "them", "him", "her", "this", "that", "these", "those", "the",
        "a", "an", "my", "your", "our", "their", "his", "everyone", "everything",
    ]

    // MARK: - Checks on the raw text

    /// "output.The": a mark with a small letter before it and a capitalised
    /// word straight after. "U.S." and "Next.js" do not fit that shape.
    private static func runTogether(_ text: String) -> [Flaw] {
        matches(#"[a-z]{2}[.?!,;:][A-Z][a-z]"#, in: text)
            .map { Flaw(kind: .missingSpace, excerpt: context(of: $0, in: text)) }
    }

    private static func doubledMarks(_ text: String) -> [Flaw] {
        matches(#"[A-Za-z] [,;:.?!](?=\s|$)|[,;:][.,;:?!]|[a-z]\.\.(?!\.)|[?!]\."#, in: text)
            .map { Flaw(kind: .doubledMark, excerpt: context(of: $0, in: text)) }
    }

    private static func doubledWords(_ text: String) -> [Flaw] {
        matches(#"\b([A-Za-z']{2,}) \1\b"#, in: text, options: [.caseInsensitive])
            .filter { range in
                let word = text[range].split(separator: " ").first.map { $0.lowercased() } ?? ""
                return !meantTwice.contains(word)
            }
            .map { Flaw(kind: .doubledWord, excerpt: context(of: $0, in: text)) }
    }

    /// Words people do say twice on purpose.
    private static let meantTwice: Set<String> = ["that", "had", "very", "really", "so", "no", "bye", "is"]

    // MARK: - Stray capitals

    /// A capitalised word after "the" or "this" that is an ordinary word and
    /// no known name: "improve the Output". Whisper opens every piece of a
    /// dictation with a capital, and one that lands mid-sentence looks like
    /// this.
    private static func strayCapitals(in reading: SentenceMender.Reading, names: Set<String>) -> [String] {
        let words = reading.text.split(separator: " ").map(String.init)
        guard words.count > 2 else { return [] }

        var stray: [String] = []
        for index in words.indices.dropFirst() {
            let word = words[index].trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard word.count > 2, isCapitalised(word),
                  determiners.contains(words[index - 1].lowercased()),
                  !SentenceMender.alwaysCapital(word, names: names) else { continue }
            // "the New York office", "the Claude Code docs": a run of capitals
            // is a name.
            if index + 1 < words.count, isCapitalised(words[index + 1]) { continue }
            // "the Slack channel", "the Notion page": a product named with an
            // ordinary word, describing the noun after it.
            if index + 1 < words.count, words[index] == word, isNoun(at: index + 1, of: words) { continue }
            guard isOrdinaryWord(word.lowercased()), !taggedAsName(word, in: reading.text) else { continue }
            stray.append(word)
        }
        return stray
    }

    private static let determiners: Set<String> = [
        "the", "a", "an", "this", "that", "these", "those", "my", "your", "our", "their",
        "its", "his", "her", "some", "any", "each", "every",
    ]

    private static func isCapitalised(_ word: String) -> Bool {
        guard let first = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first)
        else { return false }
        return !word.unicodeScalars.dropFirst().contains(where: CharacterSet.uppercaseLetters.contains)
    }

    /// The system's English word list. Brand names and surnames are mostly
    /// missing from it, which is the point.
    private static let vocabulary = NLEmbedding.wordEmbedding(for: .english)

    private static func isOrdinaryWord(_ word: String) -> Bool {
        vocabulary?.contains(word) ?? false
    }

    private static func isNoun(at index: Int, of words: [String]) -> Bool {
        let sentence = words.joined(separator: " ")
        let offset = words[..<index].reduce(0) { $0 + $1.count + 1 }
        guard let start = sentence.index(sentence.startIndex, offsetBy: offset, limitedBy: sentence.endIndex),
              start < sentence.endIndex else { return false }
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = sentence
        let (tag, _) = tagger.tag(at: start, unit: .word, scheme: .lexicalClass)
        return tag == .noun
    }

    private static func taggedAsName(_ word: String, in sentence: String) -> Bool {
        guard let range = sentence.range(of: word) else { return false }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = sentence
        let (tag, _) = tagger.tag(at: range.lowerBound, unit: .word, scheme: .nameType)
        return tag == .personalName || tag == .placeName || tag == .organizationName
    }

    // MARK: - Helpers

    private static func matches(
        _ pattern: String, in text: String, options: NSRegularExpression.Options = []
    ) -> [Range<String.Index>] {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let whole = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.matches(in: text, range: whole).compactMap { Range($0.range, in: text) }
    }

    /// A few words either side of a match.
    private static func context(of range: Range<String.Index>, in text: String) -> String {
        let start = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
    }

    private static func clipped(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 240 ? String(flat.prefix(240)) + "…" : flat
    }
}

/// Keeps the tally and runs the review on a heartbeat.
///
/// Dictations are noted as they are pasted, which costs nothing. The reading
/// happens later, on a timer and off the main thread, so a review never sits
/// between someone letting go of the key and their text arriving.
final class OutputReviewer {
    struct Noted {
        var text: String
        var at: Date
        var application: String?
        var pieces: Int
    }

    private struct Record: Codable {
        var at: Date
        var kind: String
        var excerpt: String
        var application: String?
        var version: String
    }

    private let queue = DispatchQueue(label: "murmur.output-review", qos: .utility)
    private var waiting: [Noted] = []
    private var dictations = 0
    private var words = 0
    private var counts: [OutputReview.Kind: Int] = [:]
    private var recent: [(at: Date, flaw: OutputReview.Flaw)] = []
    private var timer: Timer?

    /// Set from the config, on the main thread.
    var names: Set<String> = []
    var writesLog = false

    static var logURL: URL {
        Config.configDirectory.appendingPathComponent("review.jsonl")
    }

    func start(everyMinutes minutes: Int) {
        stop()
        let timer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(max(1, minutes)) * 60, repeats: true
        ) { [weak self] _ in self?.beat() }
        timer.tolerance = 30
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func note(_ text: String, application: String?, pieces: Int) {
        queue.async {
            self.waiting.append(Noted(text: text, at: Date(), application: application, pieces: pieces))
        }
    }

    /// Reads everything noted since the last beat.
    func beat() {
        let names = self.names
        let writesLog = self.writesLog
        queue.async {
            let batch = self.waiting
            self.waiting.removeAll()
            guard !batch.isEmpty else { return }

            var found: [OutputReview.Kind: Int] = [:]
            var records: [Record] = []
            var batchWords = 0
            for noted in batch {
                batchWords += noted.text.split(whereSeparator: \.isWhitespace).count
                for flaw in OutputReview.flaws(in: noted.text, names: names) {
                    found[flaw.kind, default: 0] += 1
                    self.recent.append((noted.at, flaw))
                    records.append(Record(
                        at: noted.at, kind: flaw.kind.rawValue, excerpt: flaw.excerpt,
                        application: noted.application, version: Self.version))
                }
            }
            if self.recent.count > 40 { self.recent.removeFirst(self.recent.count - 40) }
            self.dictations += batch.count
            self.words += batchWords
            for (kind, count) in found { self.counts[kind, default: 0] += count }

            let total = found.values.reduce(0, +)
            Log.info("output review: \(batch.count) dictation(s), \(batchWords) words, "
                + (total == 0 ? "no flaws found" : "\(total) flaw(s): \(Self.breakdown(found))"))
            if writesLog, !records.isEmpty { Self.append(records) }
        }
    }

    /// One line for the menu.
    var summary: String {
        queue.sync {
            guard dictations > 0 else { return "Output Review: nothing reviewed yet" }
            let total = counts.values.reduce(0, +)
            return "Output Review: \(total) flaw\(total == 1 ? "" : "s") in \(dictations) dictation\(dictations == 1 ? "" : "s")"
        }
    }

    /// The tally and the latest flawed sentences, for the clipboard.
    var report: String {
        queue.sync {
            var lines = ["Murmur output review", "—"]
            lines.append("reviewed since launch: \(dictations) dictation(s), \(words) words")
            lines.append("waiting for the next heartbeat: \(waiting.count)")
            let total = counts.values.reduce(0, +)
            lines.append(total == 0 ? "flaws: none found" : "flaws: \(total) (\(Self.breakdown(counts)))")
            lines.append(writesLog
                ? "flawed sentences are also written to \(Self.logURL.path)"
                : "nothing is written to disk (outputReviewLog is off)")
            if !recent.isEmpty {
                lines.append("—")
                let time = DateFormatter()
                time.dateFormat = "HH:mm"
                for entry in recent.reversed() {
                    lines.append("\(time.string(from: entry.at))  \(entry.flaw.kind.label): \(entry.flaw.excerpt)")
                }
            }
            return lines.joined(separator: "\n")
        }
    }

    private static func breakdown(_ counts: [OutputReview.Kind: Int]) -> String {
        OutputReview.Kind.allCases
            .compactMap { kind in counts[kind].map { "\($0) \(kind.label)" } }
            .joined(separator: ", ")
    }

    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// One JSON object per line. The file is cut back when it passes 1 MB, so
    /// it holds recent evidence and does not grow into an archive.
    private static func append(_ records: [Record]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var lines = Data()
        for record in records {
            guard let data = try? encoder.encode(record) else { continue }
            lines.append(data)
            lines.append(0x0A)
        }

        let url = logURL
        var existing = (try? Data(contentsOf: url)) ?? Data()
        if existing.count > 1_000_000 {
            let half = existing.suffix(500_000)
            existing = half.firstIndex(of: 0x0A).map { Data(half[half.index(after: $0)...]) } ?? Data()
        }
        existing.append(lines)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try existing.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Log.warn("output review: could not write \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
