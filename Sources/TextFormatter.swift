import Foundation

/// Turns a raw whisper transcript into text you would have typed.
///
/// Whisper large-v3-turbo already infers most punctuation and casing from
/// prosody, so this stage is mostly about the things a speaker does that a
/// writer does not: disfluencies, stutters, spoken punctuation commands, and
/// proper nouns the decoder guessed at.
struct TextFormatter {
    let config: Config

    init(config: Config) {
        self.config = config
    }

    /// - Parameter likelySilent: whether the audio behind this transcript was
    ///   mostly silence. Whisper answers silence with fluent, fully-punctuated
    ///   stock phrases ("Thank you.", "Okay."), and those are indistinguishable
    ///   from a real short dictation on the text alone, so the aggressive half
    ///   of the blocklist only applies when the audio agrees.
    func format(_ raw: String, likelySilent: Bool = false) -> String {
        var text = raw

        text = stripArtifacts(text, likelySilent: likelySilent)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }

        text = applySpokenPunctuation(text)
        text = removeFillers(text)
        if config.collapseRepeats { text = collapseStutters(text) }
        text = applyVocabulary(text)
        // Dots that belong to a token rather than a sentence ("Next.js",
        // "amara.org") are hidden from here until the spacing and casing passes
        // are done, since both of them read a dot as the end of a sentence.
        text = maskTokenDots(text)
        text = normalizeSpacing(text)
        if config.capitalizeSentences { text = capitalizeSentences(text) }
        text = fixStandaloneI(text)
        if config.ensureTerminalPunctuation { text = ensureTerminal(text) }
        text = unmaskTokenDots(text)

        // Formatting can turn a filler-padded hallucination ("Um, thank you.")
        // into a bare one, so the check earns a second run on the finished text.
        if isHallucination(text, likelySilent: likelySilent) { return "" }

        // Nothing but punctuation left. A transcript of "Mm." loses its only
        // word to the filler list and then gets a full stop put back on the end
        // by `ensureTerminal`, and a live test pasted the resulting bare "."
        // into the frontmost window.
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }

        return text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Stage 1: whisper artifacts

    /// Whisper emits bracketed sound descriptions and music glyphs on silence or
    /// background noise. None of it belongs in the output.
    private func stripArtifacts(_ input: String, likelySilent: Bool) -> String {
        var text = input
        let artifactPatterns = [
            #"\[[^\]]*\]"#,          // [BLANK_AUDIO], [MUSIC], [inaudible]
            #"\([^)]*(?:silence|music|laughter|applause|inaudible|noise)[^)]*\)"#,
            #"\*[^*]*\*"#,           // *sighs*
            #"[\u{266A}\u{266B}\u{266C}\u{2669}]"#, // musical notes
        ]
        for pattern in artifactPatterns {
            text = replace(text, pattern: pattern, with: " ", caseInsensitive: true)
        }
        if isHallucination(text, likelySilent: likelySilent) { return "" }
        return text
    }

    /// Captions-corpus boilerplate. Whisper learned these from subtitle files,
    /// and nobody dictates them, so they go regardless of what the audio held.
    private static let alwaysDiscard: Set<String> = [
        "thanks for watching", "thank you for watching", "thanks for watching this video",
        "please subscribe", "please subscribe to my channel", "like and subscribe",
        "dont forget to subscribe", "subscribe to my channel", "see you in the next video",
        "transcription by castingwords", "subtitles by the amaraorg community",
        "subtitles by the amara org community", "amaraorg", "www amaraorg",
        "subtitles by steamteamextra", "for more information visit wwwfemaorg",
    ]

    /// Fluent, plausible phrases whisper also emits from room tone. Each one is
    /// a legitimate thing to dictate into Slack, so these are only dropped when
    /// the audio itself says nothing was spoken.
    private static let discardWhenSilent: Set<String> = [
        "thank you", "thank you very much", "thanks", "bye", "bye bye", "goodbye",
        "you", "the", "so", "okay", "ok", "oh", "hmm", "yeah", "yes", "no",
        "im not sure", "silence", "music", "applause", "laughter", "i dont know",
        "see you next time", "all right", "alright", "uh huh",
    ]

    /// Discards a transcript that is nothing but one of whisper's silence
    /// artifacts. Compared on letters and digits only, so punctuation, casing
    /// and stray whitespace cannot smuggle a variant past.
    private func isHallucination(_ input: String, likelySilent: Bool) -> Bool {
        let normalized = normalizeForComparison(input)
        guard !normalized.isEmpty else { return false }
        if Self.alwaysDiscard.contains(normalized) { return true }
        if likelySilent, Self.discardWhenSilent.contains(normalized) { return true }
        return config.blockedPhrases.contains {
            normalizeForComparison($0) == normalized
        }
    }

    private func normalizeForComparison(_ input: String) -> String {
        let stripped = input.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(stripped)
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")
    }

    // MARK: - Stage 2: spoken punctuation

    private func applySpokenPunctuation(_ input: String) -> String {
        guard config.spokenPunctuation != .off else { return input }
        var text = input

        // Paragraph and line breaks first, because the longest phrases must win before
        // any shorter pattern can claim part of them.
        text = replace(text, pattern: #"\s*\bnew\s+paragraph\b\s*"#, with: "\n\n", caseInsensitive: true)
        text = replace(text, pattern: #"\s*\b(?:new\s+line|newline)\b\s*"#, with: "\n", caseInsensitive: true)

        // Bracketing punctuation needs asymmetric spacing.
        text = replace(text, pattern: #"\bopen\s+paren(?:thesis)?\b\s*"#, with: "(", caseInsensitive: true)
        text = replace(text, pattern: #"\s*\bclose\s+paren(?:thesis)?\b"#, with: ")", caseInsensitive: true)

        // Terminal and clause punctuation that is almost never an ordinary noun
        // in the middle of dictation.
        let safeMarks: [(String, String)] = [
            (#"\s*\bexclamation\s+(?:point|mark)\b"#, "!"),
            (#"\s*\bquestion\s+mark\b"#, "?"),
            (#"\s*\bsemicolon\b"#, ";"),
            (#"\s*\b(?:ellipsis|dot\s+dot\s+dot)\b"#, "…"),
        ]
        for (pattern, mark) in safeMarks {
            text = replace(text, pattern: pattern, with: mark, caseInsensitive: true)
        }

        // "period", "comma", "colon", "dash" and "quote" are common English nouns
        // ("the grace period expired"), so converting them is opt-in.
        if config.spokenPunctuation == .full {
            let ambiguousMarks: [(String, String)] = [
                (#"\s*\b(?:period|full\s+stop)\b"#, "."),
                (#"\s*\bcomma\b"#, ","),
                (#"\s*\bcolon\b"#, ":"),
                (#"\s*\b(?:dash|hyphen)\b\s*"#, "-"),
            ]
            for (pattern, mark) in ambiguousMarks {
                text = replace(text, pattern: pattern, with: mark, caseInsensitive: true)
            }
            text = replace(text, pattern: #"\bopen\s+quote\b\s*|\bquote\b\s*"#, with: "\u{201C}", caseInsensitive: true)
            text = replace(text, pattern: #"\s*\b(?:unquote|close\s+quote)\b"#, with: "\u{201D}", caseInsensitive: true)
        }

        return text
    }

    // MARK: - Stage 3: disfluencies

    private func removeFillers(_ input: String) -> String {
        let fillers = config.fillerWords + config.aggressiveFillers
        guard !fillers.isEmpty else { return input }

        var text = input
        // Longest first. Regex alternation is leftmost-first, not longest-match,
        // so listing "uh" before "uh-huh" left the tail behind: "uh-huh that
        // works" came out as "-huh that works".
        let alternation = fillers
            .sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")

        // A filler plus any comma it dragged along with it.
        text = replace(text, pattern: #"\b(?:\#(alternation))\b\s*,?\s*"#, with: " ", caseInsensitive: true)
        return text
    }

    // MARK: - Stage 4: stutters

    /// Collapses "the the the" into "the". Restricted to short function words so
    /// that legitimate repetition ("had had", "very very") survives.
    private func collapseStutters(_ input: String) -> String {
        let stutterProne: Set<String> = [
            "i", "a", "the", "and", "to", "of", "is", "it", "that", "this",
            "we", "you", "he", "she", "they", "but", "so", "in", "on", "for",
            "was", "with", "at", "as", "my", "our", "your", "if", "or", "be",
        ]
        let alternation = stutterProne.sorted().joined(separator: "|")
        var text = input
        // Repeat the pass so runs of three or more collapse fully.
        for _ in 0..<3 {
            text = replace(
                text,
                pattern: #"\b(\#(alternation))(\s+\1)\b"#,
                with: "$1",
                caseInsensitive: true)
        }
        return text
    }

    // MARK: - Stage 5: vocabulary

    private func applyVocabulary(_ input: String) -> String {
        var text = input
        // Longest keys first so multi-word entries win over their own substrings.
        for key in config.vocabulary.keys.sorted(by: { $0.count > $1.count }) {
            guard let replacement = config.vocabulary[key], !key.isEmpty else { continue }

            // A word boundary only makes sense next to a word character. Keys
            // like "T.S.D." end in punctuation, and \b after a period demands a
            // following letter, which would stop the entry ever matching.
            let leading = (key.first?.isLetter ?? false) || (key.first?.isNumber ?? false) ? #"\b"# : ""
            let trailing = (key.last?.isLetter ?? false) || (key.last?.isNumber ?? false) ? #"\b"# : ""
            let pattern = leading + NSRegularExpression.escapedPattern(for: key) + trailing

            let escaped = replacement.replacingOccurrences(of: "$", with: "\\$")
            text = replace(text, pattern: pattern, with: escaped, caseInsensitive: true)
        }
        return text
    }

    // MARK: - Stage 5b: dots that are not sentence breaks

    /// Stand-in for a dot that belongs to a token. Private-use scalar, so it
    /// cannot collide with anything whisper produces.
    private static let dotSentinel: Character = "\u{E000}"

    /// Suffixes that make a dot part of a word rather than the end of a
    /// sentence. Without this, "deploy it to vercel.app" came out as "Deploy it
    /// to vercel. App." and "Next.js" as "Next. Js".
    private static let dottedSuffixes = [
        // TLDs
        "com", "org", "net", "io", "co", "ai", "dev", "app", "gov", "edu", "us",
        "uk", "ca", "me", "sh", "xyz", "tech", "cloud", "inc", "llc",
        // file extensions and library suffixes worth surviving dictation
        "js", "ts", "jsx", "tsx", "py", "rb", "go", "rs", "php", "swift", "java",
        "json", "yml", "yaml", "toml", "env", "md", "txt", "csv", "tsv", "pdf",
        "png", "jpg", "jpeg", "svg", "gif", "webp", "mp3", "mp4", "wav", "zip",
        "css", "scss", "html", "htm", "xml", "sql", "log", "plist", "lock",
    ]

    /// Hides token-internal dots so the spacing and casing passes leave them
    /// alone. Reversed by `unmaskTokenDots` once those passes are done.
    private func maskTokenDots(_ input: String) -> String {
        var text = input
        let sentinel = String(Self.dotSentinel)

        // "example.com", "config.json", "Next.js": a dot glued to a known
        // suffix that ends the token.
        let suffixes = Self.dottedSuffixes.joined(separator: "|")
        text = replace(
            text,
            pattern: #"(?<=[A-Za-z0-9])\.(?=(?:\#(suffixes))\b)"#,
            with: sentinel,
            caseInsensitive: true)

        // Anything the user has told us is a term ("Next.js" in the vocabulary
        // or in the decoder prompt) keeps its dots whatever they are.
        for term in dottedUserTerms {
            let masked = term.replacingOccurrences(of: ".", with: sentinel)
            text = replace(
                text,
                pattern: NSRegularExpression.escapedPattern(for: term),
                with: NSRegularExpression.escapedTemplate(for: masked),
                caseInsensitive: true)
        }

        // A dot between two digits is a decimal, never a sentence break.
        text = replace(text, pattern: #"(?<=\d)\.(?=\d)"#, with: sentinel)

        return text
    }

    private func unmaskTokenDots(_ input: String) -> String {
        input.replacingOccurrences(of: String(Self.dotSentinel), with: ".")
    }

    /// Dotted terms drawn from the user's own vocabulary and decoder prompt.
    /// Computed once per formatter rather than per dictation.
    private var dottedUserTerms: [String] {
        Self.dottedTermsCache.value(for: config)
    }

    /// Keyed on the terms themselves so a config reload rebuilds it and repeated
    /// dictations do not.
    private static let dottedTermsCache = DottedTermsCache()

    final class DottedTermsCache {
        private var key: String = "\u{0}"
        private var cached: [String] = []
        private let lock = NSLock()

        func value(for config: Config) -> [String] {
            let identity = config.vocabularyPrompt + "\u{1}"
                + config.vocabulary.keys.sorted().joined(separator: "\u{2}")
                + "\u{1}" + config.vocabulary.values.sorted().joined(separator: "\u{2}")

            lock.lock()
            defer { lock.unlock() }
            if identity == key { return cached }

            var terms = Set<String>()
            for candidate in config.vocabulary.keys + Array(config.vocabulary.values) {
                if candidate.contains(".") { terms.insert(candidate) }
            }
            for piece in config.vocabularyPrompt.split(whereSeparator: { $0 == "," || $0 == " " }) {
                // Trailing sentence punctuation is not part of the term.
                let term = piece.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:"))
                if term.contains("."), term.count > 2 { terms.insert(term) }
            }
            // Longest first, so "Next.js" is masked before a shorter overlapping
            // entry can claim part of it.
            cached = terms.sorted { $0.count > $1.count }
            key = identity
            return cached
        }
    }

    // MARK: - Stage 6: spacing

    private func normalizeSpacing(_ input: String) -> String {
        var text = input

        // Never a space before closing punctuation.
        text = replace(text, pattern: #"[ \t]+([,.;:!?…\)])"#, with: "$1")
        // Never a space after an opening bracket.
        text = replace(text, pattern: #"([\(\u{201C}])[ \t]+"#, with: "$1")
        // Always a space after clause punctuation when a word follows.
        text = replace(text, pattern: #"([,;:])(?=[^\s\d])"#, with: "$1 ")
        // Sentence breaks get a space, but initialisms must survive intact:
        // the lookbehind refuses to split when a lone letter precedes the dot,
        // which is what "U.S." and "e.g." look like.
        text = replace(text, pattern: #"(?<!\b[A-Za-z])([.!?…])(?=[A-Za-z])"#, with: "$1 ")
        // Collapse runs of spaces and tabs.
        text = replace(text, pattern: #"[ \t]{2,}"#, with: " ")
        // Tidy whitespace hugging a line break, and cap blank lines at one.
        text = replace(text, pattern: #"[ \t]*\n[ \t]*"#, with: "\n")
        text = replace(text, pattern: #"\n{3,}"#, with: "\n\n")
        // Duplicate terminal punctuation left over from substitution.
        text = replace(text, pattern: #"([.!?])[ \t]*\1+"#, with: "$1")
        text = replace(text, pattern: #",\s*([.!?])"#, with: "$1")

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Stage 7: casing

    private func capitalizeSentences(_ input: String) -> String {
        var chars = Array(input)
        var capitalizeNext = true

        for i in 0..<chars.count {
            let ch = chars[i]
            if ch.isLetter {
                if capitalizeNext {
                    let upper = String(ch).uppercased()
                    if upper.count == 1, let first = upper.first { chars[i] = first }
                    capitalizeNext = false
                }
            } else if ch == "!" || ch == "?" || ch == "\n" {
                capitalizeNext = true
            } else if ch == "." {
                // A dot right after a lone letter belongs to an initialism
                // ("U.S.", "e.g."), so the next word is mid-sentence.
                let previous = i > 0 ? chars[i - 1] : nil
                let beforePrevious = i > 1 ? chars[i - 2] : nil
                let isInitialism = (previous?.isLetter ?? false)
                    && !(beforePrevious?.isLetter ?? false)
                capitalizeNext = !isInitialism
            } else if ch == " " || ch == "\t" || ch == "\"" || ch == "\u{201C}" || ch == "(" || ch == "…" {
                // Whitespace and openers carry the pending capitalization forward.
                continue
            } else {
                capitalizeNext = false
            }
        }
        return String(chars)
    }

    private func fixStandaloneI(_ input: String) -> String {
        // The lookahead spares "i.e." (a lone "i" followed by a single-letter
        // abbreviation) while still fixing a sentence that genuinely ends
        // "…and so did i."
        var text = replace(text: input, pattern: #"\bi\b(?!\.[A-Za-z]\.)"#, with: "I")
        // Contractions the pass above leaves half-cased.
        for (wrong, right) in [("i'm", "I'm"), ("i've", "I've"), ("i'll", "I'll"), ("i'd", "I'd")] {
            text = replace(text, pattern: #"\b\#(NSRegularExpression.escapedPattern(for: wrong))\b"#,
                           with: right, caseInsensitive: true)
        }
        return text
    }

    private func ensureTerminal(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        if ".!?…:;,\u{201D}\")".contains(last) { return trimmed }
        return trimmed + "."
    }

    // MARK: - Regex helpers

    private func replace(
        _ input: String, pattern: String, with template: String, caseInsensitive: Bool = false
    ) -> String {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return input
        }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(
            in: input, options: [], range: range, withTemplate: template)
    }

    /// Case-sensitive overload used where the label reads better.
    private func replace(text: String, pattern: String, with template: String) -> String {
        replace(text, pattern: pattern, with: template, caseInsensitive: false)
    }

    private func matches(_ input: String, pattern: String, caseInsensitive: Bool = false) -> Bool {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return false
        }
        let range = NSRange(input.startIndex..., in: input)
        return regex.firstMatch(in: input, options: [], range: range) != nil
    }
}
