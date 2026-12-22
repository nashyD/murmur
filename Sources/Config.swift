import Foundation

/// How aggressively spoken punctuation words are converted into symbols.
enum SpokenPunctuationMode: String, Codable {
    /// Only commands that are almost never used as ordinary nouns.
    case safe
    /// Also converts "period", "comma", "colon", "dash", "quote".
    case full
    case off
}

/// Which key is held to dictate.
enum HotkeyChoice: String, Codable {
    case fn
    case rightOption
    case rightCommand
    /// A button on the mouse. Which one is `hotkeyMouseButton` in the config.
    case mouse

    var keyCode: Int64 {
        switch self {
        case .fn: return 63           // kVK_Function
        case .rightOption: return 61  // kVK_RightOption
        case .rightCommand: return 54 // kVK_RightCommand
        case .mouse: return -1        // matches no key
        }
    }

    /// The modifier bit that is set while this key is physically down.
    var flagMask: UInt64 {
        switch self {
        case .fn: return 0x800000          // maskSecondaryFn
        case .rightOption: return 0x000040 // NX_DEVICERALTKEYMASK
        case .rightCommand: return 0x000010 // NX_DEVICERCMDKEYMASK
        case .mouse: return 0
        }
    }

    var displayName: String {
        switch self {
        case .fn: return "the Globe key"
        case .rightOption: return "Right Option"
        case .rightCommand: return "Right Command"
        case .mouse: return "Mouse button"
        }
    }
}

/// How the key gesture maps onto starting and stopping a recording.
enum HotkeyMode: String, Codable {
    /// Record while the key is physically down. A tap shorter than the
    /// accidental-press threshold is discarded.
    case hold
    /// Tap to start, tap again to stop. Nothing is held.
    case toggle
    /// Hold to talk, but a deliberate tap latches recording on until the next
    /// tap. Long dictations do not require holding a key for a minute.
    case hybrid

    var displayName: String {
        switch self {
        case .hold: return "hold"
        case .toggle: return "toggle"
        case .hybrid: return "hybrid (hold or tap)"
        }
    }
}

struct Config: Codable, Equatable {
    var modelPath: String
    var hotkey: HotkeyChoice
    /// Which mouse button, when `hotkey` is `mouse`, counted from zero the way
    /// macOS does: 2 is the wheel, 3 and 4 are the usual back and forward side
    /// buttons. 0 means none has been chosen, and the first side button pressed
    /// becomes the one.
    var hotkeyMouseButton: Int
    var hotkeyMode: HotkeyMode
    var language: String
    var spokenPunctuation: SpokenPunctuationMode

    /// Disfluencies stripped from the transcript. These are the ones that are
    /// never meaningful in written text.
    var fillerWords: [String]
    /// Extra fillers a cautious default leaves in. Empty unless the user opts in.
    var aggressiveFillers: [String]

    /// Terms whisper tends to mangle, biased via the decoder prompt and
    /// repaired afterwards. Key is the wrong spelling, value is the right one.
    var vocabulary: [String: String]
    /// Seeded into whisper's decoder so proper nouns land correctly the first time.
    var vocabularyPrompt: String

    var collapseRepeats: Bool
    var capitalizeSentences: Bool
    var ensureTerminalPunctuation: Bool
    /// Plays a soft tick when recording starts and stops.
    var soundFeedback: Bool
    /// Minimum recording length; anything shorter is treated as a stray keypress.
    var minimumDurationSeconds: Double

    // MARK: - Reliability

    /// Hard ceiling on a single dictation. A missed key-up event (secure input
    /// fields and fast Space switches both eat them) would otherwise record
    /// until memory ran out.
    var maxRecordingSeconds: Double
    /// Put the user's clipboard back after pasting. Off means the transcript
    /// stays on the clipboard, which some people prefer.
    var preserveClipboard: Bool
    /// Show the floating pill. Off leaves only the menu bar icon.
    var showOverlay: Bool

    // MARK: - Accuracy

    /// Beam width for decoding. 0 or 1 uses the old greedy path; 5 is whisper's
    /// own default and measurably better on proper nouns and short utterances.
    var beamSize: Int
    /// Drop leading and trailing silence before decoding. Whisper hallucinates
    /// stock phrases ("Thank you.", "Thanks for watching!") when fed silence.
    var trimSilence: Bool
    /// Scale quiet recordings up toward a target level before decoding.
    var autoGain: Bool
    /// Extra phrases to discard when they arrive as the entire transcript.
    /// Matched case-insensitively, ignoring surrounding punctuation.
    var blockedPhrases: [String]

    // MARK: - Latency

    /// Transcribe finalized speech while the user is still talking, so releasing
    /// the key only has the tail left to process.
    var streamingEnabled: Bool
    /// Rejoin sentences the recognizer broke at a pause. See `SentenceMender`.
    var mendSentences: Bool
    /// Put a space in front of a dictation that follows other text directly.
    var smartSpacing: Bool
    /// Check each dictation for obvious flaws and keep a tally. See `OutputReview`.
    var outputReview: Bool
    /// Also write the flawed sentences to `review.jsonl`, so the rules can be
    /// improved from what actually went wrong. Off unless asked for: it leaves
    /// pieces of what was dictated on disk.
    var outputReviewLog: Bool
    /// Minutes between review heartbeats.
    var outputReviewMinutes: Int
    /// A single sentence of this many words or fewer is pasted without its
    /// closing full stop, and so is any single sentence going into a one-line
    /// field. Zero keeps every full stop. See `ShortStatement`.
    var shortStatementWords: Int
    /// Shrink whisper's encoder context to fit short clips instead of always
    /// paying for the full 30-second window. Turn off if short dictations start
    /// losing their last word.
    var dynamicAudioContext: Bool

    // MARK: - Memory

    /// Minutes without a dictation before the model is released from memory.
    /// It is read back in when the key next goes down, while you are still
    /// talking. 0 keeps it loaded for the life of the app.
    var modelIdleMinutes: Int
    /// Release the model early when macOS reports memory pressure and Murmur
    /// is not in the middle of a dictation.
    var unloadUnderMemoryPressure: Bool

    // MARK: - History

    /// How many past dictations to keep. 0 disables history entirely.
    var historyLimit: Int
    /// Write history to `~/.murmur/history.json` so it survives a restart.
    /// Off by default, because a transcript log on disk is a different privacy promise
    /// from a transcript that only ever existed in memory.
    var persistHistory: Bool

    // MARK: - AI cleanup

    /// Send the rules-formatted transcript through Claude for grammar repair
    /// and self-correction collapsing ("blue button... no, green" pastes as
    /// "green"). Inert until a credential is provided; every failure falls back
    /// to the rules output. Transcript text leaves the machine when this runs;
    /// audio never does.
    var llmFormatting: Bool
    /// Anthropic API key, for people who would sooner keep it here than in the
    /// Keychain. The settings window is the better home: it stores the key in
    /// the login Keychain and empties this field.
    var llmApiKey: String
    /// Let the cleanup pass use the Anthropic CLI's sign-in (`ant auth login`)
    /// when no key is set. Off by default, so that nothing is ever sent
    /// anywhere on the strength of a sign-in made for some other tool.
    var llmUseCLISignIn: Bool
    /// Model for the cleanup call. Haiku is the latency and cost sweet spot;
    /// a bigger model roughly doubles the wait for no visible cleanup gain.
    var llmModel: String
    /// Hard ceiling on one cleanup call. On timeout the rules-formatted text
    /// is pasted instead, so a slow API can never hang a dictation.
    var llmTimeoutSeconds: Double

    // MARK: - Meeting notes

    /// Where meeting notes are saved, one Markdown file per meeting.
    var notesDirectory: String
    /// Record what this Mac is playing as well as the microphone, so the other
    /// side of a call is in the notes. Needs macOS 14.4 and the "System Audio
    /// Recording Only" permission.
    var notesCaptureSystemAudio: Bool
    /// Ask Claude for a summary, decisions and action items when a meeting
    /// ends. Uses the same credential as the cleanup pass and is inert without
    /// one. The transcript text is what gets sent; audio never is.
    var notesSummary: Bool
    /// Model for the summary. Unlike cleanup, nobody is waiting on this, so it
    /// defaults to a model that reads a long meeting carefully.
    var notesModel: String

    static let `default` = Config(
        modelPath: ModelStore.defaultModelPath,
        hotkey: .rightOption,
        hotkeyMouseButton: 0,
        hotkeyMode: .hold,
        language: "en",
        spokenPunctuation: .safe,
        fillerWords: [
            "um", "umm", "ummm", "uh", "uhh", "uhhh", "er", "erm", "err",
            "ah", "ahh", "hmm", "hmmm", "mm", "mhm", "uh-huh", "mm-hmm",
        ],
        aggressiveFillers: [],
        // Starter entries that show the shape. Replace them with the names and
        // terms you actually say: the key is how whisper tends to write it, the
        // value is how you want it.
        vocabulary: [
            "Git Hub": "GitHub",
            "github": "GitHub",
            "Mac OS": "macOS",
            "java script": "JavaScript",
        ],
        vocabularyPrompt: "GitHub, macOS, JavaScript, Next.js, API, repo, webhook.",
        collapseRepeats: true,
        capitalizeSentences: true,
        ensureTerminalPunctuation: true,
        soundFeedback: true,
        minimumDurationSeconds: 0.35,
        maxRecordingSeconds: 300,
        preserveClipboard: true,
        showOverlay: true,
        beamSize: 5,
        trimSilence: true,
        autoGain: true,
        blockedPhrases: [],
        streamingEnabled: true,
        mendSentences: true,
        smartSpacing: true,
        outputReview: true,
        outputReviewLog: false,
        outputReviewMinutes: 10,
        shortStatementWords: 4,
        dynamicAudioContext: true,
        modelIdleMinutes: 15,
        unloadUnderMemoryPressure: true,
        historyLimit: 50,
        persistHistory: false,
        llmFormatting: true,
        llmApiKey: "",
        llmModel: Config.defaultLLMModel,
        llmTimeoutSeconds: 10,
        notesDirectory: "~/Documents/Murmur Notes",
        notesCaptureSystemAudio: true,
        notesSummary: true,
        notesModel: "claude-opus-5-5"
    )

    static let defaultLLMModel = "claude-haiku-5-5"

    // MARK: - Lenient decoding

    /// Every field is optional on the way in and falls back to its default.
    ///
    /// The synthesized decoder is all-or-nothing: one typo, or one field added
    /// by a newer build, and the whole document fails to decode. That used to
    /// mean the user's vocabulary and hotkey were silently replaced with
    /// defaults, and then written back over the file they had just edited.
    init(from decoder: Decoder) throws {
        let fallback = Config.default
        // A document that is not even an object is a real error worth reporting,
        // rather than something to paper over with defaults.
        let container = try decoder.container(keyedBy: CodingKeys.self)

        /// `try?` on a `decodeIfPresent` yields a doubly-optional; flatten both
        /// levels so a missing key and a wrong type both land on the default.
        func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys, _ or: T) -> T {
            ((try? container.decodeIfPresent(type, forKey: key)) ?? nil) ?? or
        }

        modelPath = value(String.self, .modelPath, fallback.modelPath)
        hotkey = value(HotkeyChoice.self, .hotkey, fallback.hotkey)
        hotkeyMouseButton = value(Int.self, .hotkeyMouseButton, fallback.hotkeyMouseButton)
        hotkeyMode = value(HotkeyMode.self, .hotkeyMode, fallback.hotkeyMode)
        language = value(String.self, .language, fallback.language)
        spokenPunctuation = value(
            SpokenPunctuationMode.self, .spokenPunctuation, fallback.spokenPunctuation)

        fillerWords = value([String].self, .fillerWords, fallback.fillerWords)
        aggressiveFillers = value([String].self, .aggressiveFillers, fallback.aggressiveFillers)
        vocabulary = value([String: String].self, .vocabulary, fallback.vocabulary)
        vocabularyPrompt = value(String.self, .vocabularyPrompt, fallback.vocabularyPrompt)

        collapseRepeats = value(Bool.self, .collapseRepeats, fallback.collapseRepeats)
        capitalizeSentences = value(Bool.self, .capitalizeSentences, fallback.capitalizeSentences)
        ensureTerminalPunctuation = value(
            Bool.self, .ensureTerminalPunctuation, fallback.ensureTerminalPunctuation)
        soundFeedback = value(Bool.self, .soundFeedback, fallback.soundFeedback)
        minimumDurationSeconds = value(
            Double.self, .minimumDurationSeconds, fallback.minimumDurationSeconds)

        maxRecordingSeconds = value(
            Double.self, .maxRecordingSeconds, fallback.maxRecordingSeconds)
        preserveClipboard = value(Bool.self, .preserveClipboard, fallback.preserveClipboard)
        showOverlay = value(Bool.self, .showOverlay, fallback.showOverlay)

        beamSize = value(Int.self, .beamSize, fallback.beamSize)
        trimSilence = value(Bool.self, .trimSilence, fallback.trimSilence)
        autoGain = value(Bool.self, .autoGain, fallback.autoGain)
        blockedPhrases = value([String].self, .blockedPhrases, fallback.blockedPhrases)

        streamingEnabled = value(Bool.self, .streamingEnabled, fallback.streamingEnabled)
        mendSentences = value(Bool.self, .mendSentences, fallback.mendSentences)
        smartSpacing = value(Bool.self, .smartSpacing, fallback.smartSpacing)
        outputReview = value(Bool.self, .outputReview, fallback.outputReview)
        outputReviewLog = value(Bool.self, .outputReviewLog, fallback.outputReviewLog)
        outputReviewMinutes = value(Int.self, .outputReviewMinutes, fallback.outputReviewMinutes)
        shortStatementWords = value(Int.self, .shortStatementWords, fallback.shortStatementWords)
        dynamicAudioContext = value(
            Bool.self, .dynamicAudioContext, fallback.dynamicAudioContext)
        modelIdleMinutes = value(Int.self, .modelIdleMinutes, fallback.modelIdleMinutes)
        unloadUnderMemoryPressure = value(
            Bool.self, .unloadUnderMemoryPressure, fallback.unloadUnderMemoryPressure)
        historyLimit = value(Int.self, .historyLimit, fallback.historyLimit)
        persistHistory = value(Bool.self, .persistHistory, fallback.persistHistory)

        llmFormatting = value(Bool.self, .llmFormatting, fallback.llmFormatting)
        llmApiKey = value(String.self, .llmApiKey, fallback.llmApiKey)
        llmUseCLISignIn = value(Bool.self, .llmUseCLISignIn, fallback.llmUseCLISignIn)
        llmModel = value(String.self, .llmModel, fallback.llmModel)
        llmTimeoutSeconds = value(
            Double.self, .llmTimeoutSeconds, fallback.llmTimeoutSeconds)

        notesDirectory = value(String.self, .notesDirectory, fallback.notesDirectory)
        notesCaptureSystemAudio = value(
            Bool.self, .notesCaptureSystemAudio, fallback.notesCaptureSystemAudio)
        notesSummary = value(Bool.self, .notesSummary, fallback.notesSummary)
        notesModel = value(String.self, .notesModel, fallback.notesModel)

        clampToUsableRanges()
    }

    /// Memberwise init, still available now that a custom decoder exists.
    init(
        modelPath: String, hotkey: HotkeyChoice, hotkeyMouseButton: Int = 0,
        hotkeyMode: HotkeyMode, language: String,
        spokenPunctuation: SpokenPunctuationMode, fillerWords: [String],
        aggressiveFillers: [String], vocabulary: [String: String], vocabularyPrompt: String,
        collapseRepeats: Bool, capitalizeSentences: Bool, ensureTerminalPunctuation: Bool,
        soundFeedback: Bool, minimumDurationSeconds: Double, maxRecordingSeconds: Double,
        preserveClipboard: Bool, showOverlay: Bool, beamSize: Int, trimSilence: Bool,
        autoGain: Bool, blockedPhrases: [String], streamingEnabled: Bool,
        mendSentences: Bool = true, smartSpacing: Bool = true, outputReview: Bool = true,
        outputReviewLog: Bool = false, outputReviewMinutes: Int = 10,
        shortStatementWords: Int = 4,
        dynamicAudioContext: Bool, modelIdleMinutes: Int = 15,
        unloadUnderMemoryPressure: Bool = true, historyLimit: Int, persistHistory: Bool,
        llmFormatting: Bool = true, llmApiKey: String = "", llmUseCLISignIn: Bool = false,
        llmModel: String = "claude-haiku-5-5", llmTimeoutSeconds: Double = 10,
        notesDirectory: String = "~/Documents/Murmur Notes",
        notesCaptureSystemAudio: Bool = true, notesSummary: Bool = true,
        notesModel: String = "claude-opus-5-5"
    ) {
        self.modelPath = modelPath
        self.hotkey = hotkey
        self.hotkeyMouseButton = hotkeyMouseButton
        self.hotkeyMode = hotkeyMode
        self.language = language
        self.spokenPunctuation = spokenPunctuation
        self.fillerWords = fillerWords
        self.aggressiveFillers = aggressiveFillers
        self.vocabulary = vocabulary
        self.vocabularyPrompt = vocabularyPrompt
        self.collapseRepeats = collapseRepeats
        self.capitalizeSentences = capitalizeSentences
        self.ensureTerminalPunctuation = ensureTerminalPunctuation
        self.soundFeedback = soundFeedback
        self.minimumDurationSeconds = minimumDurationSeconds
        self.maxRecordingSeconds = maxRecordingSeconds
        self.preserveClipboard = preserveClipboard
        self.showOverlay = showOverlay
        self.beamSize = beamSize
        self.trimSilence = trimSilence
        self.autoGain = autoGain
        self.blockedPhrases = blockedPhrases
        self.streamingEnabled = streamingEnabled
        self.mendSentences = mendSentences
        self.smartSpacing = smartSpacing
        self.outputReview = outputReview
        self.outputReviewLog = outputReviewLog
        self.outputReviewMinutes = outputReviewMinutes
        self.shortStatementWords = shortStatementWords
        self.dynamicAudioContext = dynamicAudioContext
        self.modelIdleMinutes = modelIdleMinutes
        self.unloadUnderMemoryPressure = unloadUnderMemoryPressure
        self.historyLimit = historyLimit
        self.persistHistory = persistHistory
        self.llmFormatting = llmFormatting
        self.llmApiKey = llmApiKey
        self.llmUseCLISignIn = llmUseCLISignIn
        self.llmModel = llmModel
        self.llmTimeoutSeconds = llmTimeoutSeconds
        self.notesDirectory = notesDirectory
        self.notesCaptureSystemAudio = notesCaptureSystemAudio
        self.notesSummary = notesSummary
        self.notesModel = notesModel
    }

    /// What to call the dictation key in the menu and the status line. Mouse
    /// buttons are numbered from one here, the way people and mouse makers
    /// count them.
    var hotkeyDisplayName: String {
        guard hotkey == .mouse else { return hotkey.displayName }
        return hotkeyMouseButton >= 2
            ? "Mouse button \(hotkeyMouseButton + 1)" : "a mouse side button"
    }

    /// True while the mouse is the dictation key but no button has been picked.
    var isWaitingForMouseButton: Bool {
        hotkey == .mouse && hotkeyMouseButton < 2
    }

    /// The notes folder with `~` expanded.
    var notesDirectoryURL: URL {
        let trimmed = notesDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = trimmed.isEmpty ? "~/Documents/Murmur Notes" : trimmed
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// A hand-edited number outside its usable range should not be able to wedge
    /// the app. A `maxRecordingSeconds` of 0 would end every dictation instantly.
    private mutating func clampToUsableRanges() {
        minimumDurationSeconds = min(max(minimumDurationSeconds, 0), 5)
        // Left and right click are never a dictation key.
        if hotkeyMouseButton < 2 || hotkeyMouseButton > 31 { hotkeyMouseButton = 0 }
        maxRecordingSeconds = min(max(maxRecordingSeconds, 5), 3600)
        beamSize = min(max(beamSize, 0), 8)
        // 0 means never; anything else needs to outlast a long dictation.
        modelIdleMinutes = modelIdleMinutes <= 0 ? 0 : min(max(modelIdleMinutes, 2), 24 * 60)
        outputReviewMinutes = min(max(outputReviewMinutes, 1), 24 * 60)
        shortStatementWords = min(max(shortStatementWords, 0), 40)
        historyLimit = min(max(historyLimit, 0), 500)
        llmTimeoutSeconds = min(max(llmTimeoutSeconds, 2), 60)
        if language.trimmingCharacters(in: .whitespaces).isEmpty { language = "en" }
        if llmModel.trimmingCharacters(in: .whitespaces).isEmpty {
            llmModel = Config.default.llmModel
        }
    }

    // MARK: - Persistence

    static var configDirectory: URL {
        // For development: run a second copy against a scratch folder to see
        // the first-run flow without touching the real settings.
        if let override = ProcessInfo.processInfo.environment["MURMUR_CONFIG_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".murmur", isDirectory: true)
    }

    static var configURL: URL {
        configDirectory.appendingPathComponent("config.json")
    }

    /// Set when the file on disk exists but could not be read. Non-nil means the
    /// running config is a fallback and `save()` will refuse to overwrite the
    /// file, so a typo costs the user nothing but the time to fix it.
    private(set) static var loadIssue: String?

    /// Loads the user's config. A first run writes a fully-populated default so
    /// every option is discoverable by opening the file; a broken file is left
    /// exactly as the user typed it.
    static func load() -> Config {
        let url = configURL

        guard let data = try? Data(contentsOf: url) else {
            // Only a genuinely absent file gets a default written for it. A file
            // that exists but cannot be read is someone else's problem to fix,
            // not something to overwrite.
            if FileManager.default.fileExists(atPath: url.path) {
                loadIssue = "Cannot read \(url.lastPathComponent)"
                return Config.default
            }
            loadIssue = nil
            let fresh = Config.default
            fresh.save()
            return fresh
        }

        do {
            let decoded = try JSONDecoder().decode(Config.self, from: data)
            loadIssue = nil
            return decoded
        } catch {
            // Leave the file alone. Overwriting it here is what used to destroy
            // a vocabulary list over a single trailing comma.
            loadIssue = Self.describe(error)
            var fallback = Config.default
            fallback.recoverSalvageableFields(from: data)
            return fallback
        }
    }

    /// Pulls whatever individual settings are still readable out of a document
    /// that failed to decode as a whole, so a typo in one field does not also
    /// cost the user their hotkey and vocabulary until they fix it.
    private mutating func recoverSalvageableFields(from data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return }

        if let value = dict["modelPath"] as? String { modelPath = value }
        if let value = dict["hotkey"] as? String, let parsed = HotkeyChoice(rawValue: value) {
            hotkey = parsed
        }
        if let value = dict["hotkeyMouseButton"] as? Int { hotkeyMouseButton = value }
        if let value = dict["hotkeyMode"] as? String, let parsed = HotkeyMode(rawValue: value) {
            hotkeyMode = parsed
        }
        if let value = dict["language"] as? String { language = value }
        if let value = dict["spokenPunctuation"] as? String,
           let parsed = SpokenPunctuationMode(rawValue: value) {
            spokenPunctuation = parsed
        }
        if let value = dict["vocabulary"] as? [String: String] { vocabulary = value }
        if let value = dict["vocabularyPrompt"] as? String { vocabularyPrompt = value }
        if let value = dict["fillerWords"] as? [String] { fillerWords = value }
        if let value = dict["aggressiveFillers"] as? [String] { aggressiveFillers = value }
        if let value = dict["blockedPhrases"] as? [String] { blockedPhrases = value }
        // Losing the key to an unrelated typo would silently turn cleanup off,
        // which is the kind of quiet regression this whole salvage path exists
        // to prevent.
        if let value = dict["llmFormatting"] as? Bool { llmFormatting = value }
        if let value = dict["llmApiKey"] as? String { llmApiKey = value }
        if let value = dict["llmUseCLISignIn"] as? Bool { llmUseCLISignIn = value }
        if let value = dict["notesDirectory"] as? String { notesDirectory = value }
        if let value = dict["notesCaptureSystemAudio"] as? Bool {
            notesCaptureSystemAudio = value
        }
        if let value = dict["notesSummary"] as? Bool { notesSummary = value }
        if let value = dict["notesModel"] as? String { notesModel = value }
        if let value = dict["modelIdleMinutes"] as? Int { modelIdleMinutes = value }
        if let value = dict["mendSentences"] as? Bool { mendSentences = value }
        if let value = dict["smartSpacing"] as? Bool { smartSpacing = value }
        if let value = dict["outputReview"] as? Bool { outputReview = value }
        if let value = dict["outputReviewLog"] as? Bool { outputReviewLog = value }
        if let value = dict["outputReviewMinutes"] as? Int { outputReviewMinutes = value }
        if let value = dict["shortStatementWords"] as? Int { shortStatementWords = value }
        if let value = dict["unloadUnderMemoryPressure"] as? Bool {
            unloadUnderMemoryPressure = value
        }
        if let value = dict["llmModel"] as? String { llmModel = value }
        clampToUsableRanges()
    }

    private static func describe(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else {
            return error.localizedDescription
        }
        switch decoding {
        case .dataCorrupted(let context):
            return context.debugDescription
        case .keyNotFound(let key, _):
            return "Missing “\(key.stringValue)”"
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty
                ? context.debugDescription
                : "“\(path)”: \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Writes the config, atomically, unless the file on disk is currently
    /// unreadable. In that case the user has an edit in flight and this process
    /// has nothing worth saying about it.
    @discardableResult
    func save() -> Bool {
        guard Config.loadIssue == nil else { return false }

        let url = Config.configURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return false }
        // .atomic, so a crash or a full disk mid-write cannot truncate the file
        // the app depends on at launch.
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
