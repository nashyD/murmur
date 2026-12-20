import Foundation
import NaturalLanguage

/// Puts back together the sentences whisper broke at a pause.
///
/// Whisper writes a full stop where it hears half a second of nothing. Someone
/// dictating stops to think in the middle of a sentence all the time, so
/// "the punctuation ... of Murmur is terrible" comes back as "The punctuation.
/// Of murmur is terrible." Nothing on the model's side fixes this reliably:
/// the vocabulary prompt, the audio window, beam size, timestamps, closing the
/// gaps in the audio and taxing the full-stop token were all tried on recorded
/// dictations, and each one either changed nothing or traded the stray full
/// stops for stray commas or for no full stops at all.
///
/// What does hold is grammar. A piece that opens with "of", "and" or "before",
/// or with a verb that has no subject, is not a sentence, and neither is a
/// piece with no verb that the next piece supplies one for. This joins those
/// to their neighbour and leaves everything else alone. It never changes a
/// word, only full stops, commas and the capital that followed a full stop.
enum SentenceMender {

    static func mend(_ text: String, names: Set<String> = []) -> String {
        text.components(separatedBy: "\n")
            .map { mendLine($0, names: names) }
            .joined(separator: "\n")
            .replacingOccurrences(of: seamMark, with: "")
    }

    /// Mends a dictation that was decoded in pieces.
    ///
    /// Whisper treats each piece as a whole recording. It opens every one with
    /// a capital and closes most with a full stop or a question mark, whether
    /// or not the speaker had finished. So a piece that follows one with no
    /// closing mark continues its sentence and loses the capital, and a mark
    /// that sits where the recording was cut is remembered as less certain
    /// than one whisper wrote with the rest of the sentence in front of it.
    static func mend(pieces: [String], names: Set<String> = []) -> String {
        var text = ""
        for piece in pieces {
            let piece = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            guard let last = text.last else {
                text = piece
                continue
            }
            if ".?!".contains(last) {
                text += seamMark + " " + piece
            } else {
                text += " " + loweringOpeningCapital(of: piece, names: names)
            }
        }
        return mend(text, names: names)
    }

    /// Marks a full stop or question mark that ends a piece. Private use, so
    /// it cannot arrive in a transcript.
    private static let seamMark = "\u{E000}"

    private static func loweringOpeningCapital(of piece: String, names: Set<String>) -> String {
        guard let end = piece.firstIndex(of: " ") ?? Optional(piece.endIndex) else { return piece }
        let first = String(piece[..<end])
        guard !keepsCapital(first, context: piece, names: names) else { return piece }
        return first.prefix(1).lowercased() + first.dropFirst() + piece[end...]
    }

    /// The names in a vocabulary prompt, for telling a capital that belongs to
    /// a name from one that only followed a full stop.
    static func names(inVocabulary prompt: String) -> Set<String> {
        var names: Set<String> = []
        for term in prompt.split(whereSeparator: { $0 == "," || $0 == "\n" }) {
            for word in term.split(separator: " ") {
                let plain = plainWord(String(word))
                if !plain.isEmpty { names.insert(plain) }
            }
        }
        return names
    }

    // MARK: - Pieces

    private struct Fragment {
        var words: [String]
        /// ".", "?", "!", or empty when the text simply stops.
        var stop: String
        var plain: [String]
        /// Has a verb that could carry a sentence.
        var finite: Bool
        /// Has no such verb, or only one tucked inside "what changed" or "who
        /// signed up": a phrase, however long.
        var phrase: Bool
        /// "In the morning the team ...": a new noun phrase straight after a
        /// noun is the subject of a clause, whatever the tagger made of its verb.
        var subjectAfterNoun: Bool
        var hasComma: Bool
        /// Its closing mark is where the recording was cut, so whisper wrote
        /// it without knowing what came next.
        var atSeam = false

        init(words: [String], stop: String) {
            self.words = words
            self.stop = stop
            self.plain = words.map(SentenceMender.plainWord).filter { !$0.isEmpty }
            self.hasComma = words.dropLast().contains { $0.hasSuffix(",") }

            let tags = SentenceMender.lexicalClasses(plain.joined(separator: " "))
            let firstVerb = SentenceMender.firstFiniteVerb(in: tags)
            self.subjectAfterNoun = tags.indices.dropFirst(2).contains {
                SentenceMender.articles.contains(tags[$0].word) && tags[$0 - 1].tag == .noun
            }
            self.finite = firstVerb != nil
            if let firstVerb {
                self.phrase = tags.contains {
                    $0.index >= 2 && $0.index < firstVerb && SentenceMender.relativisers.contains($0.word)
                }
            } else {
                self.phrase = true
            }
        }

        /// "After lunch we met": a subject turning up partway through means a
        /// sentence of its own, not a clause hanging off the one before.
        var holdsMainClause: Bool {
            if subjectAfterNoun { return true }
            for index in plain.indices.dropFirst(2) where SentenceMender.nominative.contains(plain[index]) {
                if !SentenceMender.clauseOpeners.contains(plain[index - 1]) { return true }
            }
            return false
        }
    }

    /// One sentence being assembled.
    private struct Unit {
        var words: [String]
        var stop: String
        /// The last piece taken in. What may follow depends on how it ended.
        var tail: Fragment
        var finite: Bool
        var count: Int
        /// Where the last piece starts in `words`.
        var tailStart = 0

        init(_ fragment: Fragment) {
            words = fragment.words
            stop = fragment.stop
            tail = fragment
            finite = fragment.finite
            count = fragment.plain.count
        }

        /// "and the form" took no comma when it arrived, because three words
        /// with no verb are a list item. Once "now sends leads" follows, it
        /// was a clause all along, and a clause gets one.
        mutating func commaBeforeTailIfClause() {
            guard tailStart > 0, let first = tail.plain.first,
                  SentenceMender.coordinators.contains(first),
                  let mark = words[tailStart - 1].last, !",;:".contains(mark) else { return }
            words[tailStart - 1] += ","
        }

        mutating func absorb(_ fragment: Fragment, comma: Bool, names: Set<String>) {
            if comma, let last = words.last, let mark = last.last, !",;:".contains(mark) {
                words[words.count - 1] = last + ","
            }
            var incoming = fragment.words
            if let first = incoming.first,
               !SentenceMender.keepsCapital(
                first, context: fragment.words.joined(separator: " "), names: names) {
                incoming[0] = first.prefix(1).lowercased() + first.dropFirst()
            }
            tailStart = words.count
            words += incoming
            stop = fragment.stop
            tail = fragment
            finite = finite || fragment.finite
            count += fragment.plain.count
        }

        var text: String { words.joined(separator: " ") + stop }
    }

    private enum Decision {
        case keep
        case join(comma: Bool)
        /// Joined, and the sentence is still the question it started as.
        case question(comma: Bool)
        /// Joined as the verb of the piece before it.
        case predicate
        /// The piece opens a new sentence and the one after it finishes it:
        /// "If you can get those to me by Friday. I will have it done."
        case lead
    }

    private static func mendLine(_ line: String, names: Set<String>) -> String {
        let pieces = fragments(of: line)
        guard pieces.count > 1 else { return line }

        var units: [Unit] = []
        var index = 0
        while index < pieces.count {
            let piece = pieces[index]
            let following = index + 1 < pieces.count ? pieces[index + 1] : nil

            let decision: Decision
            if isLeadIn(piece), following != nil {
                decision = .lead
            } else if let unit = units.last, unit.stop == "." {
                decision = decide(after: unit, piece, following: following)
            } else if let unit = units.last, unit.stop == "?" {
                decision = decide(afterQuestion: unit, piece, following: following)
            } else {
                decision = leads(piece, following) ? .lead : .keep
            }

            switch decision {
            case .keep:
                units.append(Unit(piece))
            case .join(let comma):
                units[units.count - 1].absorb(piece, comma: comma, names: names)
            case .question(let comma):
                units[units.count - 1].absorb(piece, comma: comma, names: names)
                units[units.count - 1].stop = "?"
            case .predicate:
                units[units.count - 1].commaBeforeTailIfClause()
                units[units.count - 1].absorb(piece, comma: false, names: names)
            case .lead:
                var opened = Unit(piece)
                if let following {
                    opened.absorb(following, comma: true, names: names)
                    index += 1
                }
                units.append(opened)
            }
            index += 1
        }
        return joiningRequestLists(units, names: names).map(\.text).joined(separator: " ")
    }

    /// "Can you fix the type error?" "Run the tests, and then open a pull
    /// request?" The second is not a question by its own words. It is the
    /// rest of what the first asked for.
    private static func joiningRequestLists(_ units: [Unit], names: Set<String>) -> [Unit] {
        var result: [Unit] = []
        for unit in units {
            guard var asked = result.last, asked.stop == "?", unit.stop == "?",
                  isRequest(asked.words), !opensQuestion(unit.words),
                  let first = unit.words.first.map(plainWord)
            else {
                result.append(unit)
                continue
            }
            let lead = ["then", "also"].contains(first) ? 1 : 0
            let command = Fragment(words: Array(unit.words.dropFirst(lead)), stop: "?")
            guard startsWithCommand(command) else {
                result.append(unit)
                continue
            }
            asked.absorb(Fragment(words: unit.words, stop: "?"), comma: true, names: names)
            result[result.count - 1] = asked
        }
        return result
    }

    // MARK: - Rules

    private static func decide(after unit: Unit, _ piece: Fragment, following: Fragment?) -> Decision {
        let tail = unit.tail
        guard let first = piece.plain.first else { return .keep }
        let second = piece.plain.count > 1 ? piece.plain[1] : ""

        // What came before cannot have been the end of anything: "...of the."
        // or "but for some reason."
        if let last = tail.plain.last, dangling.contains(last) { return .join(comma: false) }
        // "The output of this." With no verb, "this" was pointing at a noun
        // that has not been said yet.
        if !tail.finite, tail.plain.count > 1, let last = tail.plain.last,
           ["this", "that", "these", "those"].contains(last) {
            return .join(comma: false)
        }
        if !tail.finite, tail.plain.count > 1, coordinators.contains(tail.plain[0]),
           prepositions.contains(tail.plain[1]) || connectives.contains(tail.plain[1]) {
            return .join(comma: false)
        }

        if opensSentence(piece) { return .keep }

        if coordinators.contains(first) {
            // Speech strings clauses together with "and" for as long as the
            // speaker has breath. Past a point a full stop is a mercy.
            guard unit.count <= 45 else { return .keep }
            return .join(comma: first == "but" || piece.finite || piece.plain.count > 4)
        }

        if first == "of" { return .join(comma: false) }

        // A phrase with no verb of its own: "by early next week", "all over
        // the sentences", "with a short summary of what changed".
        if piece.phrase, !piece.holdsMainClause {
            if prepositions.contains(first) { return .join(comma: false) }
            if intensifiers.contains(first), prepositions.contains(second) { return .join(comma: false) }
        }

        // A subject, then its verb: "The new landing page." "Is live."
        if piece.stop != "?", continuesAsPredicate(piece, after: tail) { return .predicate }

        // "which of the three plans" and then "people are confused by": a
        // clause that ends on a preposition is missing the thing in front.
        if !tail.finite, let opening = tail.plain.first, questionWords.contains(opening),
           piece.finite, let last = piece.plain.last, stranded.contains(last) {
            return .join(comma: false)
        }

        if trailing.contains(first) {
            if piece.hasComma || piece.stop == "?" { return .keep }
            if relative.contains(first) { return .join(comma: false) }
            return piece.holdsMainClause || piece.plain.count > 14 ? .keep : .join(comma: false)
        }

        if conditional.contains(first) {
            if piece.hasComma || piece.stop == "?" || piece.holdsMainClause { return .keep }
            if unit.finite, leads(piece, following) { return .lead }
            return .join(comma: false)
        }

        // A few words with no verb, after a sentence that had one: "Send me the
        // agenda." "The day before."
        // Unless its own verb is the next thing along: "The second plan." "Was
        // the best option."
        let subjectOfNext = following.map { $0.stop != "?" && continuesAsPredicate($0, after: piece) } ?? false
        if !piece.finite, unit.finite, !subjectOfNext, piece.plain.count <= 5, articles.contains(first) {
            return .join(comma: false)
        }

        // A verb left without its object: "I still need." "The photos."
        if !subjectOfNext, startsNounPhrase(piece), let last = tail.plain.last {
            if piece.phrase, transitive.contains(last) || endsOnVerb(tail) {
                return .join(comma: false)
            }
            if tail.plain.count > 1, objectPronouns.contains(last),
               giving.contains(tail.plain[tail.plain.count - 2]) {
                return .join(comma: false)
            }
        }

        return .keep
    }

    /// A question mark is believed more readily than a full stop, because
    /// whisper hears the voice rise. It is still wrong in three places: where
    /// the recording was cut before the question was over, where "or" carries
    /// the question on, and where a list of things asked for is spoken with
    /// pauses between them.
    private static func decide(
        afterQuestion unit: Unit, _ piece: Fragment, following: Fragment?
    ) -> Decision {
        let tail = unit.tail
        guard let first = piece.plain.first, !opensSentence(piece) else { return .keep }
        let asks = opensQuestion(unit.words)

        // Cut mid-sentence, and whisper closed the piece on a rise that was
        // only a pause: "The output of this?" "Prompt is good evidence."
        if tail.atSeam, !asks {
            var statement = unit
            statement.stop = "."
            return decide(after: statement, piece, following: following)
        }
        guard asks else { return .keep }

        // "Would that work on your end?" "Or do you need to ask first?"
        if first == "or" { return .question(comma: true) }
        if first == "and" || first == "but", piece.stop == "?" || piece.phrase {
            return .question(comma: piece.finite || piece.plain.count > 4)
        }

        // The question stopped on a word that needs more: "Can you add a
        // feature monitoring?" "Murmur output on a heartbeat."
        guard piece.phrase, !piece.holdsMainClause, let last = tail.plain.last else { return .keep }
        if prepositions.contains(first), first != "like" { return .question(comma: false) }
        if dangling.contains(last) || stranded.contains(last) { return .question(comma: false) }
        let participle = last.count > 5 && last.hasSuffix("ing") && followsNoun(tail)
        if participle || transitive.contains(last), tail.atSeam || piece.plain.count >= 4 {
            return .question(comma: false)
        }
        return .keep
    }

    /// "a feature monitoring": an -ing word hung on a noun is describing it,
    /// and wants an object. "Are you coming" has a pronoun there, and is whole.
    private static func followsNoun(_ piece: Fragment) -> Bool {
        let tags = lexicalClasses(piece.plain.joined(separator: " "))
        guard tags.count >= 2, tags.last?.word == piece.plain.last else { return false }
        return tags[tags.count - 2].tag == .noun
    }

    private static func opensQuestion(_ words: [String]) -> Bool {
        var plain = words.map(plainWord).filter { !$0.isEmpty }
        while let first = plain.first, plain.count > 1,
              coordinators.contains(first) || softOpeners.contains(first) {
            plain.removeFirst()
        }
        guard let first = plain.first else { return false }
        return predicateStarters.contains(first) || askingWords.contains(first)
    }

    /// "Can you", "could we", "would you": asking for something to be done.
    private static func isRequest(_ words: [String]) -> Bool {
        var plain = words.map(plainWord).filter { !$0.isEmpty }
        while let first = plain.first, plain.count > 2,
              coordinators.contains(first) || softOpeners.contains(first) {
            plain.removeFirst()
        }
        guard plain.count >= 2 else { return false }
        return ["can", "could", "would", "will"].contains(plain[0])
            && ["you", "we", "i", "someone"].contains(plain[1])
    }

    private static func leads(_ piece: Fragment, _ following: Fragment?) -> Bool {
        guard let following, let first = piece.plain.first, conditional.contains(first),
              piece.stop == ".", piece.finite, !piece.hasComma, !piece.holdsMainClause,
              following.finite, let next = following.plain.first,
              subjects.contains(next) || startsWithCommand(following)
        else { return false }
        return true
    }

    /// "Otherwise." "Either way." A word or two that only ever introduces
    /// what comes next.
    private static func isLeadIn(_ piece: Fragment) -> Bool {
        piece.stop == "." && piece.plain.count <= 4
            && leadIns.contains(piece.plain.joined(separator: " "))
    }

    /// "Add a test", "send me the agenda": a sentence that opens on a bare verb.
    private static func startsWithCommand(_ piece: Fragment) -> Bool {
        guard let first = piece.plain.first, !predicateStarters.contains(first),
              !first.hasSuffix("ed"), !first.hasSuffix("ing") else { return false }
        let tags = lexicalClasses(piece.plain.joined(separator: " "))
        return tags.first?.tag == .verb
    }

    private static func opensSentence(_ piece: Fragment) -> Bool {
        let start = piece.plain.prefix(5).joined(separator: " ")
        return openers.contains { start == $0 || start.hasPrefix($0 + " ") }
    }

    /// "and then redeploy" with "the Next.js app" still to come.
    private static func endsOnVerb(_ piece: Fragment) -> Bool {
        guard piece.finite, let last = piece.plain.last else { return false }
        let tags = lexicalClasses(piece.plain.joined(separator: " "))
        return tags.last?.word == last && tags.last?.tag == .verb
    }

    /// "The only thing they did not like": a subject carrying a short clause
    /// of its own, still waiting for its verb. The clause has to end on its
    /// verb, because its object is the noun in front of it.
    private static func isSubjectWithClause(_ piece: Fragment) -> Bool {
        guard let first = piece.plain.first, determiners.contains(first) else { return false }
        let tags = lexicalClasses(piece.plain.joined(separator: " "))
        guard let verb = firstFiniteVerb(in: tags),
              let pronoun = piece.plain.indices.dropFirst(2).first(where: {
                  $0 < verb && nominative.contains(piece.plain[$0])
                      && !clauseOpeners.contains(piece.plain[$0 - 1])
              })
        else { return false }
        let verbal: Set<NLTag> = [.verb, .adverb, .particle, .interjection]
        return tags.filter { $0.index > pronoun }.allSatisfy { $0.tag.map(verbal.contains) ?? false }
    }

    private static func startsNounPhrase(_ piece: Fragment) -> Bool {
        guard let first = piece.plain.first else { return false }
        return determiners.contains(first)
    }

    /// "Is live", "has cost us two weeks", "now sends leads": a verb in a form
    /// that needs a subject in front of it. Commands start with a bare verb
    /// ("send", "let", "push") and are left alone.
    private static func continuesAsPredicate(_ piece: Fragment, after tail: Fragment) -> Bool {
        var plain = piece.plain
        var original = piece.words
        var skipped = 0
        if let first = plain.first, plain.count > 1, leadingAdverbs.contains(first) {
            plain.removeFirst()
            if !original.isEmpty { original.removeFirst() }
            skipped = 1
        }
        guard let first = plain.first else { return false }
        let subjectBefore = (!tail.finite && looksLikeSubject(tail)) || isSubjectWithClause(tail)

        if predicateStarters.contains(first) {
            // "Will do." "Could be."
            guard plain.count > 1 else { return false }
            // Two words can be a whole reply. They are a predicate only when a
            // subject is standing there waiting for one: "The page." "Is live."
            if piece.plain.count <= 2, !subjectBefore { return false }
            let after = plain[1]
            // Verb first and subject second is a question, with or without
            // its question mark: "Is it live", "Is Friday still good".
            if questionSubjects.contains(after) || indefinites.contains(after) { return false }
            if original.count > 1, let opening = original[1].unicodeScalars.first,
               CharacterSet.uppercaseLetters.contains(opening), after != "i" {
                return false
            }
            // "Is the report ready" and "are people still using it" ask;
            // "the new page. Is the best yet" tells.
            if articles.contains(after) { return subjectBefore }
            let tags = lexicalClasses(piece.plain.joined(separator: " "))
            if let tag = tags.first(where: { $0.index == skipped + 1 })?.tag,
               tag == .noun || tag == .pronoun || tag == .determiner {
                return subjectBefore
            }
            return true
        }

        guard subjectBefore else { return false }
        if irregularPast.contains(first) { return true }

        // "sends", "moved". A command is a bare verb and ends in neither,
        // give or take "need" and "press".
        let thirdPerson = first.hasSuffix("s") && !first.hasSuffix("ss") && !first.hasSuffix("us")
        let past = first.hasSuffix("ed") && !bareVerbsInEd.contains(first)
        guard first.count > 3, thirdPerson || past else { return false }
        // Read with its subject in front, the way it will stand if joined.
        let joined = tail.plain + piece.plain
        let tags = lexicalClasses(joined.joined(separator: " "))
        let position = tail.plain.count + skipped
        guard let tag = tags.first(where: { $0.index == position && $0.word == first })
                ?? tags.first(where: { $0.word == first && $0.index >= tail.plain.count })
        else { return false }
        return tag.tag == .verb
    }

    /// "The new landing page", "and the form", "also, the invoice from last
    /// month", "and guessing". Not "good morning" or "quick question".
    private static func looksLikeSubject(_ piece: Fragment) -> Bool {
        var plain = piece.plain
        var coordinated = false
        if let first = plain.first, plain.count > 1,
           coordinators.contains(first) || ["also", "then", "so", "plus"].contains(first) {
            coordinated = coordinators.contains(first)
            plain.removeFirst()
        }
        guard let first = plain.first, let last = plain.last, !greetings.contains(first)
        else { return false }
        if determiners.contains(first) || indefinites.contains(first) { return true }
        // "and guessing": an -ing word standing as the subject.
        if coordinated || plain.count == 1, last.count > 4, last.hasSuffix("ing") { return true }
        // A name or two: "Dana", "Acme Supply".
        return piece.words.count <= 3 && !greetings.contains(first) && piece.words.allSatisfy {
            guard let opening = $0.unicodeScalars.first else { return false }
            return CharacterSet.uppercaseLetters.contains(opening)
        } && piece.words.count == plain.count && plain.count >= 1 && piece.plain.first == first
            && !SentenceMender.commonCapitalised.contains(first)
    }

    // MARK: - Reading a piece

    private static func fragments(of line: String) -> [Fragment] {
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var result: [Fragment] = []
        var current: [String] = []

        for (index, marked) in tokens.enumerated() {
            let atSeam = marked.hasSuffix(seamMark)
            let token = atSeam ? String(marked.dropLast(seamMark.count)) : marked
            current.append(token)
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            guard let stop = sentenceStop(token, next: next) else { continue }
            let bare = String(token.dropLast())
            if bare.isEmpty { current.removeLast() } else { current[current.count - 1] = bare }
            if current.isEmpty {
                if !result.isEmpty { result[result.count - 1].stop = stop }
            } else {
                var fragment = Fragment(words: current, stop: stop)
                fragment.atSeam = atSeam
                result.append(fragment)
            }
            current = []
        }
        if !current.isEmpty { result.append(Fragment(words: current, stop: "")) }
        return result
    }

    /// The mark that ends a sentence at this word, if one does.
    private static func sentenceStop(_ token: String, next: String?) -> String? {
        guard let last = token.last, ".?!".contains(last) else { return nil }
        let body = token.dropLast()
        if last == "." {
            // "...", "U.S.", "e.g.", "Dr."
            if body.hasSuffix(".") || body.contains(".") { return nil }
            if abbreviations.contains(body.lowercased()) { return nil }
        }
        guard let next, let opening = next.unicodeScalars.first else { return String(last) }
        if CharacterSet.lowercaseLetters.contains(opening) { return nil }
        return String(last)
    }

    private static func plainWord(_ word: String) -> String {
        word.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }

    private struct Tagged {
        var index: Int
        var word: String
        var tag: NLTag?
    }

    private static func lexicalClasses(_ text: String) -> [Tagged] {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        tagger.setLanguage(.english, range: text.startIndex..<text.endIndex)
        var tags: [Tagged] = []
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass,
            options: [.omitWhitespace, .omitPunctuation]
        ) { tag, range in
            tags.append(Tagged(index: tags.count, word: text[range].lowercased(), tag: tag))
            return true
        }
        return tags
    }

    /// Where the first verb that could carry a sentence sits. "To finish" and
    /// a bare "guessing" do not count: neither makes "and guessing" whole.
    private static func firstFiniteVerb(in tags: [Tagged]) -> Int? {
        for (position, entry) in tags.enumerated() {
            let previous = position > 0 ? tags[position - 1].word : ""
            if finiteForms.contains(entry.word) || contractedVerbs.contains(entry.word) {
                return entry.index
            }
            if ["'ll", "'re", "'ve", "'m", "'d", "n't"].contains(where: entry.word.hasSuffix) {
                return entry.index
            }
            guard entry.tag == .verb, previous != "to" else { continue }
            if entry.word.hasSuffix("ing"), !beForms.contains(previous) { continue }
            return entry.index
        }
        return nil
    }

    /// A capital that is there because the word is a name, not because a full
    /// stop came before it.
    private static func keepsCapital(_ word: String, context text: String, names: Set<String>) -> Bool {
        guard let first = word.unicodeScalars.first,
              CharacterSet.uppercaseLetters.contains(first) else { return true }
        let plain = plainWord(word)
        if plain == "i" || plain.hasPrefix("i'") { return true }
        if word.unicodeScalars.dropFirst().contains(where: CharacterSet.uppercaseLetters.contains) {
            return true
        }
        if names.contains(plain) || calendarNames.contains(plain) { return true }

        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let (tag, _) = tagger.tag(at: text.startIndex, unit: .word, scheme: .nameType)
        return tag == .personalName || tag == .placeName || tag == .organizationName
    }

    // MARK: - Word lists

    fileprivate static let coordinators: Set<String> = ["and", "but", "or", "nor"]
    private static let questionWords: Set<String> = ["which", "what", "who", "whose", "whom"]
    private static let askingWords: Set<String> = [
        "what", "why", "how", "when", "where", "who", "which", "whose", "whom", "do",
        "am", "have", "shall", "don't", "haven't", "what's", "how's", "where's", "who's",
    ]
    private static let softOpeners: Set<String> = [
        "so", "okay", "ok", "also", "then", "well", "now", "hey", "please", "alright",
    ]
    private static let stranded: Set<String> = [
        "by", "about", "for", "with", "in", "on", "at", "to", "from", "of", "into",
    ]

    private static let prepositions: Set<String> = [
        "of", "in", "on", "at", "to", "for", "with", "from", "by", "about", "into", "onto",
        "over", "under", "through", "between", "during", "without", "within", "across",
        "against", "toward", "towards", "upon", "via", "per", "around", "near", "off",
        "except", "besides", "including", "regarding", "like", "unlike", "despite",
        "beyond", "behind", "above", "below", "along", "among", "inside", "outside",
        "throughout", "plus", "versus",
    ]

    /// Words a verb can hide behind without making its piece a sentence.
    fileprivate static let relativisers: Set<String> = [
        "what", "that", "who", "which", "whose", "where", "how", "why", "whoever", "whatever",
    ]
    fileprivate static let nominative: Set<String> = [
        "i", "we", "he", "she", "they", "i'll", "i'm", "i've", "i'd", "we'll", "we're",
        "we've", "we'd", "he's", "she's", "they'll", "they're", "they've",
    ]
    /// A subject right after one of these belongs to a clause that is still
    /// part of the same thought: "because it broke when we deployed".
    fileprivate static let clauseOpeners: Set<String> = [
        "and", "but", "or", "nor", "so", "that", "than", "as", "if", "when", "once",
        "whenever", "because", "before", "after", "until", "unless", "although", "though",
        "while", "whereas", "since", "what", "who", "which", "whose", "where", "how", "why",
    ]

    /// "all over", "straight into", "right after".
    private static let intensifiers: Set<String> = [
        "all", "right", "just", "straight", "only", "even", "mostly", "mainly",
        "especially", "back", "down", "up", "out",
    ]

    /// What follows "and" or "but" in a clause that has not got going yet.
    private static let connectives: Set<String> = [
        "then", "so", "yet", "still", "instead", "otherwise", "maybe", "sometimes",
    ]

    /// Clauses that hang off the sentence before them.
    private static let trailing: Set<String> = [
        "because", "before", "after", "until", "unless", "although", "though", "while",
        "whereas", "since", "which", "whose", "whom", "than",
    ]
    private static let relative: Set<String> = ["which", "whose", "whom"]

    /// Clauses that as often open a sentence as close one.
    private static let conditional: Set<String> = ["if", "when", "once", "whenever"]

    /// Words a sentence does not end on.
    private static let dangling: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "its",
        "of", "and", "or", "but", "because", "if", "than",
    ]

    /// Phrases that look like the tail of a sentence and are the head of one.
    private static let openers: [String] = [
        "for example", "for instance", "for now", "for sure", "by the way", "of course",
        "in fact", "in short", "in other words", "in that case", "in the meantime",
        "in addition", "in any case", "at least", "at this point", "after that",
        "before that", "after all", "on top of that", "on the other hand", "to be clear",
        "to be honest", "to be fair", "since then", "until then", "while we are at it",
        "and one more thing", "one more thing", "and another thing", "another thing",
        "and by the way", "and finally", "and lastly", "but anyway", "and also,",
        "like i said",
    ]

    private static let leadIns: Set<String> = [
        "otherwise", "also", "however", "anyway", "basically", "honestly", "actually",
        "first", "second", "third", "next", "finally", "lastly", "instead", "meanwhile",
        "therefore", "then", "so", "either way", "that said", "in that case", "for now",
        "for example", "for instance", "in short", "by the way", "on top of that",
        "after that", "at that point", "in the meantime", "long story short",
        "to be clear", "to be honest",
    ]

    private static let determiners: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "his", "her", "its", "this",
        "that", "these", "those", "some", "any", "all", "both", "each", "every",
        "another", "one", "two", "three", "four", "five", "more", "most", "several",
        "many", "few",
    ]

    private static let subjects: Set<String> = [
        "i", "we", "you", "he", "she", "it", "they", "there", "this", "that", "these",
        "those", "the", "a", "an", "my", "our", "your", "his", "her", "their",
        "i'll", "i'm", "i've", "i'd", "we'll", "we're", "we've", "we'd", "you'll",
        "you're", "you've", "it's", "it'll", "that's", "they'll", "they're",
        "there's", "let's", "please", "then",
    ]

    private static let leadingAdverbs: Set<String> = [
        "now", "also", "still", "just", "then", "really", "actually", "already",
        "always", "never", "usually", "probably", "definitely", "currently", "only",
    ]

    private static let predicateStarters: Set<String> = [
        "is", "are", "was", "were", "has", "had", "does", "did", "will", "would",
        "can", "could", "should", "might", "may", "must", "isn't", "aren't", "wasn't",
        "weren't", "hasn't", "hadn't", "doesn't", "didn't", "won't", "wouldn't",
        "can't", "couldn't", "shouldn't",
    ]

    fileprivate static let articles: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "his", "her", "its",
    ]
    private static let questionSubjects: Set<String> = [
        "i", "you", "we", "he", "she", "it", "they", "this", "that", "these", "those",
        "there", "anyone", "everyone", "someone", "anybody", "everybody", "somebody",
    ]
    private static let indefinites: Set<String> = [
        "everything", "everyone", "everybody", "something", "someone", "somebody",
        "nothing", "nobody", "anything", "anyone",
    ]
    private static let greetings: Set<String> = [
        "hi", "hey", "hello", "good", "thanks", "thank", "okay", "ok", "yes", "no",
        "yeah", "sure", "great", "quick", "sorry", "well", "right", "alright", "cool",
        "nice", "perfect", "awesome",
    ]
    /// One-word sentences that are capitalised only because they start one.
    private static let commonCapitalised: Set<String> = [
        "done", "noted", "agreed", "understood", "correct", "exactly", "absolutely",
        "definitely", "maybe", "probably", "please", "wait", "stop", "go",
    ]

    private static let irregularPast: Set<String> = [
        "went", "came", "got", "took", "made", "said", "told", "gave", "sent", "left",
        "found", "thought", "knew", "ran", "saw", "kept", "met", "paid", "built", "wrote",
        "broke", "became", "began", "brought", "bought", "fell", "felt", "held", "lost",
        "meant", "sold", "spent", "stood", "understood", "won",
    ]
    private static let bareVerbsInEd: Set<String> = [
        "need", "feed", "speed", "proceed", "exceed", "succeed", "embed", "shed", "seed",
    ]

    private static let finiteForms: Set<String> = [
        "is", "are", "was", "were", "am", "has", "have", "had", "does", "do", "did",
        "will", "would", "can", "could", "should", "shall", "may", "might", "must",
        "cannot",
    ]
    private static let contractedVerbs: Set<String> = [
        "it's", "that's", "there's", "here's", "what's", "who's", "he's", "she's",
        "let's", "where's", "how's",
    ]
    private static let beForms: Set<String> = ["is", "are", "was", "were", "am", "be", "been", "being"]

    private static let transitive: Set<String> = [
        "need", "needs", "needed", "want", "wants", "wanted", "have", "has", "had",
        "got", "get", "send", "sent", "use", "used", "make", "made", "take", "took",
        "find", "found", "add", "added", "include", "includes", "included", "fix",
        "fixed", "check", "checked", "update", "updated", "review", "reviewed",
        "finish", "finished", "bring", "give", "show",
    ]
    private static let giving: Set<String> = [
        "send", "give", "show", "get", "bring", "email", "text", "hand", "pass",
        "forward", "find", "buy", "make",
    ]
    private static let objectPronouns: Set<String> = ["me", "us", "him", "her", "them", "you"]

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "st", "jr", "sr", "vs", "etc", "inc", "ltd", "co", "prof", "approx",
    ]

    private static let calendarNames: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
    ]
}

// MARK: - For the output review

extension SentenceMender {
    /// One sentence of finished text, as the mender reads it. `OutputReview`
    /// uses these to spot what the rules above let through.
    struct Reading {
        var text: String
        var plain: [String]
        var stop: String
        /// Has a verb that could carry a sentence.
        var hasVerb: Bool
        /// Opens the way a question does: "can", "what", "is".
        var asks: Bool
        /// Opens on a verb form that needs a subject in front: "Was the photo."
        var opensOnPredicate: Bool
        /// Opens with a greeting, a reply or a word that only introduces.
        var opensCasually: Bool
        /// Ends on a word a sentence does not end on: "the", "of", "and".
        var endsUnfinished: Bool
    }

    static func readings(of text: String) -> [Reading] {
        text.components(separatedBy: "\n").flatMap { line in
            fragments(of: line).map { fragment in
                let first = fragment.plain.first ?? ""
                return Reading(
                    text: fragment.words.joined(separator: " ") + fragment.stop,
                    plain: fragment.plain,
                    stop: fragment.stop,
                    hasVerb: fragment.finite,
                    asks: opensQuestion(fragment.words),
                    opensOnPredicate: predicateStarters.contains(first),
                    opensCasually: greetings.contains(first) || softOpeners.contains(first)
                        || commonCapitalised.contains(first) || isLeadIn(fragment)
                        || opensSentence(fragment),
                    endsUnfinished: fragment.plain.last.map(dangling.contains) ?? false)
            }
        }
    }

    /// A word whose capital is known to belong to it: "I", a weekday, a month,
    /// or a name from the vocabulary.
    static func alwaysCapital(_ word: String, names: Set<String>) -> Bool {
        let plain = plainWord(word)
        return plain == "i" || plain.hasPrefix("i'") || names.contains(plain)
            || calendarNames.contains(plain)
    }
}
