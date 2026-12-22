import AVFoundation
import Foundation

// Realistic whisper output for dictated speech, paired with what should land
// in the text field.
struct Case {
    let name: String
    let input: String
    let expected: String
    var mode: SpokenPunctuationMode = .safe
    /// Whether the audio behind this transcript was effectively silent. Drives
    /// the half of the hallucination blocklist that would otherwise eat a real
    /// short dictation.
    var silent: Bool = false
}

let cases: [Case] = [
    Case(name: "fillers and a stutter",
         input: "um so I I think we should uh send the proposal to Acme today",
         expected: "So I think we should send the proposal to Acme today."),

    Case(name: "leading filler with comma",
         input: "Uh, can you check the deploy?",
         expected: "Can you check the deploy?"),

    Case(name: "vocabulary repair",
         input: "we need to talk to A.C.M.E. about the kubernetes deploy",
         expected: "We need to talk to ACME about the Kubernetes deploy."),

    Case(name: "standalone i and contractions",
         input: "i think i'll call him and i've already texted",
         expected: "I think I'll call him and I've already texted."),

    Case(name: "safe mode leaves 'period' alone",
         input: "the grace period expired last week",
         expected: "The grace period expired last week."),

    Case(name: "safe mode honours question mark",
         input: "are we still on for Thursday question mark",
         expected: "Are we still on for Thursday?"),

    Case(name: "new paragraph",
         input: "first point about pricing new paragraph second point about scope",
         expected: "First point about pricing\n\nSecond point about scope."),

    Case(name: "parentheses",
         input: "call Sam open paren the closer close paren before noon",
         expected: "Call Sam (the closer) before noon."),

    Case(name: "blank audio artifact",
         input: "[BLANK_AUDIO]",
         expected: ""),

    Case(name: "silence hallucination",
         input: " Thank you.",
         expected: "",
         silent: true),

    Case(name: "'thank you' survives when there was real speech",
         input: " Thank you.",
         expected: "Thank you."),

    Case(name: "captions boilerplate goes even with speech present",
         input: "Thanks for watching!",
         expected: ""),

    Case(name: "subtitle credit goes",
         input: "Subtitles by the Amara.org community",
         expected: ""),

    Case(name: "filler-padded hallucination is caught after formatting",
         input: "Um, thank you.",
         expected: "",
         silent: true),

    Case(name: "a filler-only transcript produces nothing, not a bare full stop",
         input: "Mm.",
         expected: ""),

    Case(name: "a transcript of only punctuation produces nothing",
         input: " ... ",
         expected: ""),

    Case(name: "a genuine one-word dictation survives",
         input: "yes",
         expected: "Yes."),

    Case(name: "uh-huh is removed whole, not left as a fragment",
         input: "uh-huh that works for me",
         expected: "That works for me."),

    Case(name: "mm-hmm is removed whole",
         input: "mm-hmm sounds good",
         expected: "Sounds good."),

    Case(name: "library name with a dot survives",
         input: "rewrite it in Next.js this week",
         expected: "Rewrite it in Next.js this week."),

    Case(name: "domain survives",
         input: "push it to example.com tonight",
         expected: "Push it to example.com tonight."),

    Case(name: "filename survives",
         input: "check the config.json in the repo",
         expected: "Check the config.json in the repo."),

    Case(name: "decimal survives",
         input: "the invoice was 1250.75 total",
         expected: "The invoice was 1250.75 total."),

    Case(name: "i.e. stays lowercase",
         input: "so i.e. the thing we discussed",
         expected: "So i.e. the thing we discussed."),

    Case(name: "sentence-final lone i is still capitalized",
         input: "Sam went and so did i",
         expected: "Sam went and so did I."),

    Case(name: "full mode converts period",
         input: "ship it today period then tell Riley",
         expected: "Ship it today. Then tell Riley.",
         mode: .full),

    Case(name: "full mode converts comma",
         input: "after the call comma send the invoice",
         expected: "After the call, send the invoice.",
         mode: .full),

    Case(name: "existing punctuation survives",
         input: "Hey, can you send that over? Thanks.",
         expected: "Hey, can you send that over? Thanks."),

    Case(name: "initialism not in the dictionary survives",
         input: "check the U.S. filing e.g. the K-1",
         expected: "Check the U.S. filing e.g. the K-1."),

    Case(name: "sentence break still gets a space",
         input: "ship it today.then tell Riley",
         expected: "Ship it today. Then tell Riley."),

    Case(name: "repeated function words",
         input: "and and then we we go to to the site",
         expected: "And then we go to the site."),
]

var passed = 0
var failed = 0

for testCase in cases {
    var config = Config.default
    // The cases bring their own names, so they hold whatever the shipped
    // starter vocabulary happens to be.
    config.vocabulary = ["A.C.M.E.": "ACME", "kubernetes": "Kubernetes"]
    config.spokenPunctuation = testCase.mode
    let formatter = TextFormatter(config: config)
    let actual = formatter.format(testCase.input, likelySilent: testCase.silent)

    if actual == testCase.expected {
        passed += 1
        print("  ok   \(testCase.name)")
    } else {
        failed += 1
        print("  FAIL \(testCase.name)")
        print("       in:       \(testCase.input.debugDescription)")
        print("       expected: \(testCase.expected.debugDescription)")
        print("       actual:   \(actual.debugDescription)")
    }
}

// MARK: - AI cleanup contract

// The network call cannot run here; these pin the pure pieces that decide
// whether a Claude response is trusted: SSE event parsing, the <cleaned> tag
// contract, and the sanity bounds that reject a response that answered the
// transcript instead of cleaning it. Every rejection path falls back to the
// rules output, so each "false" below is a case where the old behaviour wins.

let deltaJSON =
    #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}"#
let stopJSON =
    #"{"type":"message_delta","delta":{"stop_reason":"stop_sequence","stop_sequence":"</cleaned>"},"usage":{"output_tokens":12}}"#
let errorJSON =
    #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
let longInput = "please change the heading to say quarterly revenue and make it blue"

func request(model: String, credential: APICredential = .apiKey("test")) -> URLRequest {
    try! LLMFormatter.buildRequest(
        text: longInput, system: "s", model: model, credential: credential, timeout: 5)
}

func requestBody(model: String) -> [String: Any] {
    let data = request(model: model).httpBody ?? Data()
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

func decoded(_ json: String) -> Config? {
    try? JSONDecoder().decode(Config.self, from: Data(json.utf8))
}

// MARK: - Meeting notes

// The two tracks of a meeting are decoded independently and arrive out of
// order; these pin how they are put back together and written down.

func entry(_ start: Double, _ speaker: Speaker, _ text: String, length: Double = 10) -> NoteEntry {
    NoteEntry(start: start, end: start + length, speaker: speaker, text: text)
}

func notes(_ entries: [NoteEntry]) -> MeetingNotes {
    var result = MeetingNotes(startedAt: Date(timeIntervalSince1970: 1_797_000_000))
    for item in entries { result.add(item) }
    return result
}

let outOfOrder = notes([
    entry(20, .them, "Thursday works for us."),
    entry(0, .me, "Can we move the review to Thursday?"),
    entry(30, .me, "Great, I will send the invite."),
])
let bleed = "we shipped the importer on Monday and the error rate dropped by half"
let withEcho = notes([
    entry(0, .them, "We shipped the importer on Monday and the error rate dropped by half."),
    entry(1, .me, "We shipped the importer on Monday and the error rate dropped by half"),
    entry(12, .me, "That is good news."),
])
let echoFirst = notes([
    entry(1, .me, "We shipped the importer on Monday and the error rate dropped by half"),
    entry(0, .them, "We shipped the importer on Monday and the error rate dropped by half."),
])
let sameSpeaker = notes([
    entry(0, .me, "First point."),
    entry(11, .me, "Second point."),
    entry(200, .me, "Much later."),
])
// A long answer that happens to contain every word of a short reply.
let longAnswer = "I think the budget is fine, and that is what they said it would be. "
    + "The team would rather work on this in the spring, but it could work now."
let realReply = notes([
    entry(0, .them, longAnswer, length: 20),
    entry(18, .me, "I think that would work."),
])
// One echo, cut across two pieces of what the far end said.
let straddling = notes([
    entry(0, .them, "We shipped the importer on Monday"),
    entry(10.8, .them, "and the error rate dropped by half."),
    entry(1, .me, "We shipped the importer on Monday and the error rate dropped by half.", length: 19),
])
var cutMidSentence = notes([entry(0, .me, "So the plan is to move the", length: 28)])
cutMidSentence.add(NoteEntry(
    start: 28, end: 40, speaker: .me, text: "Review to Thursday.", continues: true))
var cutInsideWord = notes([entry(0, .them, "Then we can finally turn.", length: 28)])
cutInsideWord.add(NoteEntry(
    start: 28, end: 32, speaker: .them, text: "Turn off the old script on the laptop.",
    continues: true))
var withGaps = outOfOrder
var neverHeardThem = MeetingNotes(startedAt: Date(timeIntervalSince1970: 0))
neverHeardThem.lostSystemAudio = true
withGaps.lostMicrophone = true
withGaps.lostSeconds = 12.4

// MARK: - Notes on disk

let notesSandbox = FileManager.default.temporaryDirectory
    .appendingPathComponent("murmur-notes-\(ProcessInfo.processInfo.processIdentifier)")
let notesFolder = notesSandbox.appendingPathComponent("chosen")
let notesFallback = notesSandbox.appendingPathComponent("fallback")
/// A file where the folder should be, which is a folder nothing can be saved in.
let blockedFolder = notesSandbox.appendingPathComponent("blocked")
try! FileManager.default.createDirectory(at: notesSandbox, withIntermediateDirectories: true)
try! Data("x".utf8).write(to: blockedFolder)

func contents(_ url: URL?) -> String? { url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
func waited<T>(_ work: (@escaping (T) -> Void) -> Void) -> T {
    var value: T?
    work { value = $0 }
    while value == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    return value!
}
func saved(_ file: NotesFile, _ text: String) -> URL? { waited { file.write(text, completion: $0) } }

let firstMeeting = NotesFile(name: "Same minute", folder: notesFolder, fallback: notesFallback)
let secondMeeting = NotesFile(name: "Same minute", folder: notesFolder, fallback: notesFallback)
let firstURL = saved(firstMeeting, "first")
let secondURL = saved(secondMeeting, "second")
_ = saved(firstMeeting, "first, longer")

var notesProblems: [NotesFile.Problem] = []
let movedMeeting = NotesFile(name: "Moved", folder: blockedFolder, fallback: notesFallback)
movedMeeting.onProblem = { notesProblems.append($0) }
let movedURL = saved(movedMeeting, "kept")
let lostMeeting = NotesFile(name: "Lost", folder: blockedFolder, fallback: blockedFolder)
lostMeeting.onProblem = { notesProblems.append($0) }
let lostURL = saved(lostMeeting, "gone")
_ = saved(lostMeeting, "gone again")

let untouched = NotesFile(name: "Untouched", folder: notesFolder, fallback: notesFallback)
_ = saved(untouched, "transcript")
let untouchedURL: URL? = waited { untouched.finish(with: "transcript + summary", summary: "s", completion: $0) }
let edited = NotesFile(name: "Edited", folder: notesFolder, fallback: notesFallback)
let editedURL = saved(edited, "transcript")
try! Data("my own edits".utf8).write(to: editedURL!)
let besideURL: URL? = waited { edited.finish(with: "transcript + summary", summary: "the summary", completion: $0) }

// MARK: - Channels and streams

/// A stereo buffer with a voice on the right and nothing on the left.
let rightOnly: AVAudioPCMBuffer = {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
    buffer.frameLength = 4800
    for frame in 0..<4800 {
        buffer.floatChannelData![0][frame] = 0
        buffer.floatChannelData![1][frame] = sinf(Float(frame) * 0.05)
    }
    return buffer
}()
let mixedDown = MonoConverter.mono(rightOnly)
let resampled = MonoConverter(sampleRate: 48000)!.convert(mixedDown)

/// What a device made of a headset and a tap delivers: the headset's own
/// microphone first, then what the Mac is playing.
func lastStream(ofStreams streams: [[Float]]) -> [Float] {
    let list = AudioBufferList.allocate(maximumBuffers: streams.count)
    let stores = streams.map { samples -> UnsafeMutableBufferPointer<Float> in
        let store = UnsafeMutableBufferPointer<Float>.allocate(capacity: samples.count)
        _ = store.initialize(from: samples)
        return store
    }
    defer { stores.forEach { $0.deallocate() }; free(list.unsafeMutablePointer) }
    for (index, store) in stores.enumerated() {
        list[index] = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: UInt32(store.count * 4), mData: store.baseAddress)
    }
    return MonoConverter.lastStream(list.unsafePointer)
}

// MARK: - Pauses while the key is down

/// Frame levels: quiet at 0.002, speech at 0.05.
func levels(_ parts: (speech: Bool, frames: Int)...) -> AudioAnalysis.Profile {
    var energies: [Float] = []
    for part in parts {
        for index in 0..<part.frames {
            energies.append((part.speech ? 0.05 : 0.002) * (index % 2 == 0 ? 1 : 1.1))
        }
    }
    return AudioAnalysis.profile(fromEnergies: energies)
}

var summarized = outOfOrder
summarized.duration = 125
summarized.title = "Review moved to Thursday"
summarized.summary = "## Summary\nThe review moves to Thursday."
let utc = TimeZone(identifier: "UTC")!
let document = summarized.markdown(timeZone: utc)

var silentSystem = outOfOrder
silentSystem.duration = 125
silentSystem.capturedSystemAudio = true

let opusBody: [String: Any] = {
    let request = try! NotesSummarizer.buildRequest(
        transcript: "Me: hello", model: "claude-opus-5-5", credential: .apiKey("k"))
    return (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()))
        as? [String: Any] ?? [:]
}()
let haikuSummaryRequest = try! NotesSummarizer.buildRequest(
    transcript: "Me: hello", model: "claude-haiku-5-5", credential: .apiKey("k"))
let haikuSummaryBody =
    (try? JSONSerialization.jsonObject(with: haikuSummaryRequest.httpBody ?? Data()))
    as? [String: Any] ?? [:]

func response(_ json: String, status: Int = 200) -> Result<NotesSummarizer.Summary, NotesSummarizer.Failure> {
    NotesSummarizer.parseResponse(Data(json.utf8), status: status)
}

let llmChecks: [(name: String, pass: Bool)] = [
    ("text delta parses",
     LLMFormatter.parseEvent(deltaJSON) == .text("Hello")),
    ("stop reason parses",
     LLMFormatter.parseEvent(stopJSON) == .stop("stop_sequence")),
    ("stream error parses",
     LLMFormatter.parseEvent(errorJSON) == .apiError("Overloaded")),
    ("message_stop parses",
     LLMFormatter.parseEvent(#"{"type":"message_stop"}"#) == .done),
    ("junk payload is ignored",
     LLMFormatter.parseEvent("[DONE]") == nil),
    ("ping event is ignored",
     LLMFormatter.parseEvent(#"{"type":"ping"}"#) == nil),

    ("tagged response extracts",
     LLMFormatter.extractCleaned(from: "<cleaned>Please add a green button.</cleaned>")
        == "Please add a green button."),
    ("stop sequence eats the closing tag",
     LLMFormatter.extractCleaned(from: "<cleaned>Please add a green button.")
        == "Please add a green button."),
    ("preamble before the tag is dropped",
     LLMFormatter.extractCleaned(from: "Here you go: <cleaned>Done.</cleaned>") == "Done."),
    ("untagged response is refused",
     LLMFormatter.extractCleaned(from: "Please add a green button.") == nil),

    ("identity passes sanity",
     LLMFormatter.passesSanity(input: longInput, output: longInput)),
    ("self-correction collapse passes sanity",
     LLMFormatter.passesSanity(
        input: "please add a blue button no a green button",
        output: "Please add a green button.")),
    ("short input may halve",
     LLMFormatter.passesSanity(input: "blue no green", output: "Green.")),
    ("an answer instead of a cleanup is refused",
     !LLMFormatter.passesSanity(
        input: "what is two plus two",
        output: "Two plus two equals four. This is one of the first arithmetic facts "
            + "children learn, and it follows from the successor function.")),
    ("a gutted transcript is refused",
     !LLMFormatter.passesSanity(input: longInput, output: "Ok.")),
    ("empty output is refused",
     !LLMFormatter.passesSanity(input: longInput, output: "")),
    ("punctuation-only output is refused",
     !LLMFormatter.passesSanity(input: longInput, output: "...")),

    ("single words skip the pass",
     !LLMFormatter.isWorthCleaning("yes")),
    ("multi-word text takes the pass",
     LLMFormatter.isWorthCleaning("blue no green")),

    ("vocabulary rides in the prompt",
     LLMFormatter.systemPrompt(vocabularyPrompt: "Acme Freight, Kubernetes")
        .contains("Acme Freight")),
    ("empty vocabulary leaves no dangling rule",
     !LLMFormatter.systemPrompt(vocabularyPrompt: "  ").contains("spelled exactly")),

    ("Haiku 5.5 is sent no sampling parameters",
     requestBody(model: "claude-haiku-5-5")["temperature"] == nil),
    ("Haiku 5.5 has thinking switched off",
     (requestBody(model: "claude-haiku-5-5")["thinking"] as? [String: String])?["type"]
        == "disabled"),
    ("Haiku 5.5 runs at low effort",
     (requestBody(model: "claude-haiku-5-5")["output_config"] as? [String: String])?["effort"]
        == "low"),
    ("Haiku 4.5 keeps temperature 0 and gets no effort",
     (requestBody(model: "claude-haiku-4-5")["temperature"] as? Int) == 0
        && requestBody(model: "claude-haiku-4-5")["output_config"] == nil
        && requestBody(model: "claude-haiku-4-5")["thinking"] == nil),
    ("models that always think get room for it",
     requestBody(model: "claude-opus-5-5")["thinking"] == nil
        && requestBody(model: "claude-opus-5-5")["temperature"] == nil
        && (requestBody(model: "claude-opus-5-5")["max_tokens"] as? Int ?? 0)
            > (requestBody(model: "claude-haiku-5-5")["max_tokens"] as? Int ?? 0)),
    ("an API key goes in x-api-key",
     request(model: "claude-haiku-5-5", credential: .apiKey("k"))
        .value(forHTTPHeaderField: "x-api-key") == "k"),
    ("a sign-in token goes in Authorization and never in x-api-key",
     request(model: "claude-haiku-5-5", credential: .bearer("t"))
        .value(forHTTPHeaderField: "Authorization") == "Bearer t"
        && request(model: "claude-haiku-5-5", credential: .bearer("t"))
            .value(forHTTPHeaderField: "x-api-key") == nil),
    ("another tool's sign-in is never used unless switched on",
     !Config.default.llmUseCLISignIn
        && decoded(#"{"llmFormatting":true}"#)?.llmUseCLISignIn == false),
    ("the default cleanup model is the current Haiku",
     Config.default.llmModel == "claude-haiku-5-5"),

    ("the model is released after 15 idle minutes by default",
     Config.default.modelIdleMinutes == 15 && Config.default.unloadUnderMemoryPressure),
    ("an idle time too short to be useful is raised",
     decoded(#"{"modelIdleMinutes":1}"#)?.modelIdleMinutes == 2),
    ("zero idle minutes means never release",
     decoded(#"{"modelIdleMinutes":0}"#)?.modelIdleMinutes == 0
        && decoded(#"{"modelIdleMinutes":-5}"#)?.modelIdleMinutes == 0),
    ("an old config without the new fields still loads",
     decoded(#"{"hotkey":"rightOption","llmModel":"claude-haiku-4-5"}"#)?.modelIdleMinutes == 15
        && decoded(#"{"hotkey":"rightOption","llmModel":"claude-haiku-4-5"}"#)?.llmModel
            == "claude-haiku-4-5"),
    ("the default model lives in Application Support",
     Config.default.modelPath.contains("Application Support/Murmur/models/ggml-large-v3-turbo")),
    ("a new install downloads the compact model, and an old one keeps the file it has", {
        let folder = ModelStore.directory
        func has(_ index: Int) -> Bool {
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent(ModelStore.known[index].fileName).path)
        }
        let expected = !has(1) && has(0) ? ModelStore.known[0] : ModelStore.known[1]
        return (Config.default.modelPath as NSString).lastPathComponent == expected.fileName
            && ModelStore.standard.fileName == ModelStore.known[1].fileName
    }()),
    ("the default model is one Murmur knows how to fetch and verify",
     ModelStore.knownModel(forPath: Config.default.modelPath)?.sha256.count == 64),

    ("a mouse button can be the dictation key, named the way people count them",
     decoded(#"{"hotkey":"mouse","hotkeyMouseButton":4}"#)?.hotkeyDisplayName == "Mouse button 5"),
    ("with no button chosen yet, the next side button pressed is the one",
     decoded(#"{"hotkey":"mouse"}"#)?.isWaitingForMouseButton == true),
    ("left and right click are never accepted as the dictation key",
     decoded(#"{"hotkey":"mouse","hotkeyMouseButton":1}"#)?.hotkeyMouseButton == 0
        && decoded(#"{"hotkey":"mouse","hotkeyMouseButton":0}"#)?.isWaitingForMouseButton == true),
    ("a keyboard key keeps its own name and is not waiting on the mouse",
     Config.default.hotkeyDisplayName == "Right Option"
        && !Config.default.isWaitingForMouseButton),

    ("notes come out in the order things were said",
     outOfOrder.turns.map(\.speaker) == [.me, .them, .me]
        && outOfOrder.turns.first?.text == "Can we move the review to Thursday?"),
    ("the far end heard again through the microphone is dropped",
     withEcho.turns.map(\.speaker) == [.them, .me]
        && withEcho.turns.last?.text == "That is good news."),
    ("and dropped when the microphone copy arrived first",
     echoFirst.turns.count == 1 && echoFirst.turns.first?.speaker == .them),
    ("an echo cut across two pieces of the far end is still dropped",
     straddling.turns.map(\.speaker) == [.them]),
    ("a real reply made of words from a long answer is kept",
     realReply.turns.contains { $0.speaker == .me }),
    ("a turn cut for length is joined back into one sentence",
     cutMidSentence.turns.first?.text == "So the plan is to move the review to Thursday."),
    ("a word the cut fell inside is written once",
     cutInsideWord.turns.first?.text
        == "Then we can finally turn off the old script on the laptop."),
    ("notes say when part of the meeting is missing",
     withGaps.markdown(timeZone: utc).contains("The microphone stopped working for part")
        && withGaps.markdown(timeZone: utc).contains("About 12 seconds of speech")
        && outOfOrder.gapsNote == nil),
    ("notes say when the other side was never recorded",
     neverHeardThem.markdown(timeZone: utc).contains("only the microphone is here")),
    ("two meetings in the same minute get a file each",
     firstURL != secondURL && contents(firstURL) == "first, longer"
        && contents(secondURL) == "second"),
    ("notes that cannot go in the chosen folder are saved elsewhere, and it says so",
     contents(movedURL) == "kept" && movedURL.map { notesProblems.contains(.movedTo($0)) } == true),
    ("notes that cannot be saved at all say so once",
     lostURL == nil && notesProblems.filter {
        if case .cannotSave = $0 { return true } else { return false }
     }.count == 1),
    ("the summary goes into notes nobody has touched",
     contents(untouchedURL) == "transcript + summary"),
    ("notes edited before the summary arrived are left alone",
     contents(editedURL) == "my own edits" && contents(besideURL) == "the summary"
        && besideURL?.lastPathComponent == "Edited summary.md"),

    ("a voice on the right channel alone is heard",
     mixedDown.count == 4800 && (mixedDown.map(abs).max() ?? 0) > 0.45
        && (resampled.map(abs).max() ?? 0) > 0.4),
    ("the tap is told apart from a headset's own microphone",
     lastStream(ofStreams: [[0.9, 0.9], [0.1, 0.2]]) == [0.1, 0.2]),

    ("a quarter second of quiet after speech is a pause",
     AudioAnalysis.endsInPause(levels((false, 10), (true, 60), (false, 13)))),
    ("the gap between two words is not",
     !AudioAnalysis.endsInPause(levels((false, 10), (true, 60), (false, 8)))),
    ("quiet with nothing said before it is not",
     !AudioAnalysis.endsInPause(levels((false, 60)))
        && !AudioAnalysis.endsInPause(levels((false, 40), (true, 5), (false, 20)))),
    ("a click after a pause changes nothing",
     AudioAnalysis.sameSpeech(
        levels((false, 10), (true, 60), (false, 20), (true, 2), (false, 3)), endingAt: 83, or: 95)),
    ("another word after a pause does",
     !AudioAnalysis.sameSpeech(
        levels((false, 10), (true, 60), (false, 20), (true, 9), (false, 3)), endingAt: 83, or: 102)),

    ("two people agreeing at once is not an echo",
     !MeetingNotes.echoes("yeah okay", of: "yeah okay sounds good")),
    ("different words at the same moment are both kept",
     !MeetingNotes.echoes(
        "I think we should wait until the audit is finished", of: bleed)),
    ("one speaker's consecutive pieces read as one turn",
     sameSpeaker.turns.count == 2
        && sameSpeaker.turns.first?.text == "First point. Second point."),
    ("a long gap starts a new turn",
     sameSpeaker.turns.last?.text == "Much later."),
    ("blank pieces are ignored",
     notes([entry(0, .me, "   ")]).isEmpty),
    ("timestamps read as minutes and seconds, then hours",
     MeetingNotes.timestamp(75) == "01:15" && MeetingNotes.timestamp(3725) == "1:02:05"),
    ("the file name sorts by date and has no colons",
     MeetingNotes.fileName(for: Date(timeIntervalSince1970: 1_797_000_000), timeZone: utc)
        == "2026-12-11 14.40 Meeting notes.md"),
    ("the document leads with the title and the summary",
     document.hasPrefix("# Review moved to Thursday\n")
        && document.contains("## Summary\nThe review moves to Thursday.")
        && document.contains("2 minutes")),
    ("the transcript follows, speaker and time on each turn",
     document.contains("**Me** `00:00`  \nCan we move the review to Thursday?")
        && document.contains("**Them** `00:20`  \nThursday works for us.")),
    ("notes say the audio was not kept",
     document.contains("The audio was not saved.")),
    ("a meeting with no computer audio says how to allow it",
     silentSystem.markdown(timeZone: utc).contains("System Audio Recording Only")
        && !document.contains("System Audio Recording Only")),
    ("a live document says it is still recording",
     outOfOrder.markdown(live: true, timeZone: utc).contains("· recording")),
    ("the transcript sent for a summary names each speaker",
     outOfOrder.plainTranscript.hasPrefix("Me: Can we move the review to Thursday?")),

    ("the summary title is split from the notes",
     NotesSummarizer.split("Title: Review moved to Thursday\n\n## Summary\nDone.")
        == NotesSummarizer.Summary(title: "Review moved to Thursday", markdown: "## Summary\nDone.")),
    ("a reply without a title line is kept whole",
     NotesSummarizer.split("## Summary\nDone.")
        == NotesSummarizer.Summary(title: nil, markdown: "## Summary\nDone.")),
    ("summary text is read past thinking and fallback blocks",
     response(#"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":""},{"type":"fallback","from":{"model":"a"},"to":{"model":"b"}},{"type":"text","text":"Title: T\n\n## Summary\nOk."}]}"#)
        == .success(NotesSummarizer.Summary(title: "T", markdown: "## Summary\nOk."))),
    ("a refusal is reported as one",
     response(#"{"stop_reason":"refusal","content":[]}"#) == .failure(.refused)),
    ("an API error carries its message",
     response(#"{"type":"error","error":{"type":"invalid_request_error","message":"bad"}}"#, status: 400)
        == .failure(.request("bad"))),
    ("the summary runs on Opus 5.5 by default, with a fallback for refusals",
     Config.default.notesModel == "claude-opus-5-5"
        && opusBody["fallbacks"] as? String == "default"
        && opusBody["temperature"] == nil && opusBody["thinking"] == nil),
    ("Haiku is never sent the fallback parameter",
     haikuSummaryBody["fallbacks"] == nil
        && haikuSummaryRequest.value(forHTTPHeaderField: "anthropic-beta") == nil),
    ("notes are saved under Documents by default",
     Config.default.notesDirectoryURL.path.hasSuffix("/Documents/Murmur Notes")),
]

for check in llmChecks {
    if check.pass {
        passed += 1
        print("  ok   \(check.name)")
    } else {
        failed += 1
        print("  FAIL \(check.name)")
    }
}

// MARK: - Sentence mending
//
// Each broken case is a transcript as whisper wrote it for a recording with
// thinking pauses in it. The mender may only change punctuation and the capital
// that follows it; the last check holds it to that.

let mendCases: [(name: String, input: String, expected: String)] = [
    ("a sentence broken at every thinking pause",
     "The punctuation. Of murmur is terrible. It seems to get the words right. But for some reason. It adds periods and punctuation. All over the sentences.",
     "The punctuation of murmur is terrible. It seems to get the words right, but for some reason it adds periods and punctuation all over the sentences."),
    ("three sentences and a request, broken twelve times",
     "So I was thinking about the plan for next week. And I think we should start with the customer interviews. Before we touch the pricing page. The reason is pretty simple. We don't actually know. Which of the three plans. People are confused by. And guessing. Has cost us two weeks already. Can you send me. The list of people who signed up in November. And also the notes from the last call.",
     "So I was thinking about the plan for next week, and I think we should start with the customer interviews before we touch the pricing page. The reason is pretty simple. We don't actually know which of the three plans people are confused by, and guessing has cost us two weeks already. Can you send me the list of people who signed up in November, and also the notes from the last call."),
    ("a five-sentence message, broken fourteen times",
     "Hey Sam. Quick update on the site. The new landing page. Is live as of this morning. And the form. Now sends leads straight into the portal. I still need. The photos from the Denver job. Before I can finish the gallery. If you can get those to me by Friday. I will have the whole thing wrapped up. By early next week. Let me know. If that timing works for you.",
     "Hey Sam. Quick update on the site. The new landing page is live as of this morning, and the form now sends leads straight into the portal. I still need the photos from the Denver job before I can finish the gallery. If you can get those to me by Friday, I will have the whole thing wrapped up by early next week. Let me know if that timing works for you."),
    ("one long instruction with product names",
     "Push the fix. To the main branch. And then redeploy. The Next.js app on Vercel. Once the Supabase migration. Has finished running.",
     "Push the fix to the main branch, and then redeploy the Next.js app on Vercel once the Supabase migration has finished running."),
    ("a subject cut off from its verb, twice",
     "Okay, I want you to look at the checkout page. And figure out why the total. Is not updating when someone changes the quantity. I think the problem. Is in the cart reducer. But I'm not completely sure. Don't change anything yet. Just read the code. And tell me what you find.",
     "Okay, I want you to look at the checkout page, and figure out why the total is not updating when someone changes the quantity. I think the problem is in the cart reducer, but I'm not completely sure. Don't change anything yet. Just read the code, and tell me what you find."),
    ("a phrase after its sentence, and a list split in three",
     "Thanks for getting back to me so quickly. I looked over the contract last night. And everything looks fine. Except for the payment terms. We normally ask for half up front. And the rest. Within 30 days of delivery. Would that work on your end? Or do you need. To run it by your partner first?",
     "Thanks for getting back to me so quickly. I looked over the contract last night, and everything looks fine except for the payment terms. We normally ask for half up front and the rest within 30 days of delivery. Would that work on your end, or do you need to run it by your partner first?"),
    ("an infinitive and a past-tense verb cut loose",
     "Remind me tomorrow morning. To call the supplier. About the late shipment. Also, the invoice from last month. Still has the wrong address on it. So that needs to be fixed. Before we send anything else out. And one more thing. The team meeting. Moved to Thursday at 2.",
     "Remind me tomorrow morning to call the supplier about the late shipment. Also, the invoice from last month still has the wrong address on it. So that needs to be fixed before we send anything else out. And one more thing. The team meeting moved to Thursday at 2."),
    ("a trailing phrase that holds a verb of its own",
     "The build is failing on the main branch because of a type error in the settings component. It looks like someone renamed the user object without updating the places that read from it. Can you fix the type error? Run the tests. And then open a pull request. With a short summary of what changed?",
     "The build is failing on the main branch because of a type error in the settings component. It looks like someone renamed the user object without updating the places that read from it. Can you fix the type error, run the tests, and then open a pull request with a short summary of what changed?"),
    ("a relative clause and three stray prepositions",
     "I just got off the phone with the client. And they are happy with the first draft. Of the homepage. They did ask. If we could move the pricing section. Above the testimonials. Which I think is a good idea. The only thing they did not like. Was the stock photo. At the top of the page.",
     "I just got off the phone with the client, and they are happy with the first draft of the homepage. They did ask if we could move the pricing section above the testimonials which I think is a good idea. The only thing they did not like was the stock photo at the top of the page."),
    ("a when-clause that belongs to the next sentence",
     "Write a function that takes a list of orders and returns the total revenue for each customer. Make sure it skips any order that was refunded and round the result to two decimal places. When that is done. Add a test. For the empty list case.",
     "Write a function that takes a list of orders and returns the total revenue for each customer. Make sure it skips any order that was refunded and round the result to two decimal places. When that is done, add a test for the empty list case."),
    ("one-word lead-ins and a trailing time phrase",
     "My schedule next week is pretty open, except for Wednesday afternoon. If you want to meet in person, Tuesday morning would be the best time for me. Otherwise. We can just do a quick call. Whenever you are free. Either way. Send me the agenda. The day before.",
     "My schedule next week is pretty open, except for Wednesday afternoon. If you want to meet in person, Tuesday morning would be the best time for me. Otherwise, we can just do a quick call whenever you are free. Either way, send me the agenda the day before."),
    ("questions stay questions while a split subject is rejoined",
     "The site is live. Is Friday still good for the call. Sam called. Is that okay with you. The second plan. Was the best option. Done. Is everything ready.",
     "The site is live. Is Friday still good for the call. Sam called. Is that okay with you. The second plan was the best option. Done. Is everything ready."),
    ("short correct sentences are left alone",
     "Sounds good, see you at three. I'll bring the contract. Let me know if anything changes.",
     "Sounds good, see you at three. I'll bring the contract. Let me know if anything changes."),
    ("questions, openers and abbreviations are left alone",
     "The site is live. Send me the photos when you can. Is Friday still good for the call? After lunch we met with the whole team. For example, the form now works. Dr. White called at 3 p.m. about the U.S. order.",
     "The site is live. Send me the photos when you can. Is Friday still good for the call? After lunch we met with the whole team. For example, the form now works. Dr. White called at 3 p.m. about the U.S. order."),
    ("plain statements are left alone",
     "I talked to Sam yesterday. He wants the proposal by Monday. We should probably raise the price. That works for me. Thanks.",
     "I talked to Sam yesterday. He wants the proposal by Monday. We should probably raise the price. That works for me. Thanks."),
    ("sentences that open on a preposition or a conjunction are left alone",
     "We shipped it on Tuesday. After lunch we met with the whole team. Before the launch I want to test it again. If that works we can start Monday. Because we shipped late we lost the client. In the morning the team ships the update. At that point we stopped. Like I said, it is fine.",
     "We shipped it on Tuesday. After lunch we met with the whole team. Before the launch I want to test it again. If that works we can start Monday. Because we shipped late we lost the client. In the morning the team ships the update. At that point we stopped. Like I said, it is fine."),
    ("greetings, commands and two-word replies are left alone",
     "Good morning. Is the report ready. Send it over when you can. Then call Sam. Will do. Of course. No problem at all.",
     "Good morning. Is the report ready. Send it over when you can. Then call Sam. Will do. Of course. No problem at all."),
    ("noun-phrase subjects after a full sentence are left alone",
     "Thanks. The usual place works. I sent the invoice. The big one is still open. Otherwise we are fine. So what do you think? Next, open the settings page.",
     "Thanks. The usual place works. I sent the invoice. The big one is still open. Otherwise we are fine. So what do you think? Next, open the settings page."),
]

/// The words of a text with punctuation and case taken away.
func bareWords(_ text: String) -> [String] {
    text.lowercased()
        .components(separatedBy: CharacterSet.whitespacesAndNewlines)
        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,?!")) }
        .filter { !$0.isEmpty }
}

for mendCase in mendCases {
    let actual = SentenceMender.mend(mendCase.input)
    if actual == mendCase.expected {
        passed += 1
        print("  ok   mending: \(mendCase.name)")
    } else {
        failed += 1
        print("  FAIL mending: \(mendCase.name)")
        print("       in:       \(mendCase.input.debugDescription)")
        print("       expected: \(mendCase.expected.debugDescription)")
        print("       actual:   \(actual.debugDescription)")
    }
}

/// A recording as the cutter sees it: stretches of speech and silence, in seconds.
func energies(_ spans: [(seconds: Double, speech: Bool)]) -> [Float] {
    let framesPerSecond = Double(AudioAnalysis.sampleRate) / Double(AudioAnalysis.frameLength)
    return spans.flatMap { span in
        [Float](repeating: span.speech ? 0.1 : 0.0001, count: Int(span.seconds * framesPerSecond))
    }
}

func cutSeconds(_ spans: [(seconds: Double, speech: Bool)]) -> Double? {
    let profile = AudioAnalysis.profile(fromEnergies: energies(spans))
    return AudioAnalysis.streamingBoundary(profile: profile, fromFrame: 0)
        .map { Double($0) / Double(AudioAnalysis.sampleRate) }
}

let longPauseCut = cutSeconds([(3, true), (0.5, false), (3.5, true), (1, false), (4, true)])
let lateCut = cutSeconds([(8, true), (0.5, false), (6.5, true)])
let breathlessCut = cutSeconds([(12, true), (0.3, false), (10.7, true)])

// A dictation decoded in pieces. Whisper opens each piece with a capital and
// closes most with a mark, whether or not the speaker had finished.
let reviewNames = SentenceMender.names(inVocabulary: "Murmur, Brightwater, Supabase")
let pieceCases: [(name: String, pieces: [String], expected: String)] = [
    ("a question cut twice before it was over",
     ["Can you also add a feature monitoring?",
      "Murmur output on a heartbeat to look for obvious flaws to improve the", "Output."],
     "Can you also add a feature monitoring Murmur output on a heartbeat to look for obvious flaws to improve the output?"),
    ("a piece that continues a sentence loses its capital",
     ["The output of this", "Prompt is good evidence as to where it currently is."],
     "The output of this prompt is good evidence as to where it currently is."),
    ("a rise at a cut is not a question",
     ["The output of this?", "Prompt is good evidence as to where it currently is."],
     "The output of this prompt is good evidence as to where it currently is."),
    ("a verb at a cut joins what it follows",
     ["I think we should", "Start with the interviews."],
     "I think we should start with the interviews."),
    ("a name at a cut keeps its capital",
     ["I sent it to", "Brightwater on Monday."], "I sent it to Brightwater on Monday."),
    ("I at a cut stays I", ["and then", "I went home."], "and then I went home."),
    ("a comma at a cut carries on",
     ["If that works,", "We can start Monday."], "If that works, we can start Monday."),
    ("a question finished after the cut",
     ["Can we move the meeting?", "To Thursday at two."], "Can we move the meeting to Thursday at two?"),
    ("or carries a question on",
     ["Would that work on your end? Or do you need to ask first?"],
     "Would that work on your end, or do you need to ask first?"),
    ("three things asked for are one request",
     ["Could you pull the numbers? Check them against last month? Then send me the summary?"],
     "Could you pull the numbers, check them against last month, then send me the summary?"),
    ("and carries a question on",
     ["Can you send me the list? And also the notes from the last call?"],
     "Can you send me the list, and also the notes from the last call?"),
    ("a reply after a question is left alone",
     ["Is the report ready? Great news."], "Is the report ready? Great news."),
    ("a statement after a question is left alone",
     ["Are you coming? I am leaving."], "Are you coming? I am leaving."),
    ("thanks after a request is left alone", ["Can you send it? Thanks."], "Can you send it? Thanks."),
    ("a command after a question is left alone",
     ["Is it ready? Send it over when you can."], "Is it ready? Send it over when you can."),
    ("two questions stay two", ["Can you hear me? Is the audio working?"], "Can you hear me? Is the audio working?"),
    ("two sentences either side of a cut stay two",
     ["The site is live.", "Send me the photos."], "The site is live. Send me the photos."),
    ("a question and an answer either side of a cut stay two",
     ["Did the deploy finish?", "The build was green an hour ago."],
     "Did the deploy finish? The build was green an hour ago."),
    ("and after a question can start a statement",
     ["Is it ready? And I need the report by Friday."], "Is it ready? And I need the report by Friday."),
]

for pieceCase in pieceCases {
    let actual = SentenceMender.mend(pieces: pieceCase.pieces, names: reviewNames)
    if actual == pieceCase.expected {
        passed += 1
        print("  ok   pieces: \(pieceCase.name)")
    } else {
        failed += 1
        print("  FAIL pieces: \(pieceCase.name)")
        print("       expected: \(pieceCase.expected.debugDescription)")
        print("       actual:   \(actual.debugDescription)")
    }
}

func flawKinds(_ text: String) -> [OutputReview.Kind] {
    OutputReview.flaws(in: text, names: reviewNames).map(\.kind)
}

let reviewChecks: [(name: String, pass: Bool)] = [
    ("review: two dictations run together are seen",
     flawKinds("We need to improve the output.The next step is testing.").contains(.missingSpace)),
    ("review: a capital in the middle of a sentence is seen",
     flawKinds("The output of this Prompt is good evidence.") == [.strayCapital]
        && flawKinds("Text me when the Output is ready.") == [.strayCapital]),
    ("review: a product named with an ordinary word is not a stray capital",
     flawKinds("Open the Notion page and the Linear ticket. Email the client about the Stripe account.").isEmpty),
    ("review: a sentence with no verb after a question is seen",
     flawKinds("Can you also add a feature monitoring? Murmur output on a heartbeat to look for obvious flaws.")
        .contains(.fragment)),
    ("review: a verb with no subject is seen",
     flawKinds("The only thing they did not like. Was the stock photo at the top of the page.") == [.noSubject]),
    ("review: doubled words and marks are seen",
     Set(flawKinds("I sent the the invoice to Brightwater , and they paid.. Thanks."))
        == [.doubledWord, .doubledMark]),
    ("review: a sentence that stops on the is seen",
     flawKinds("I think we should start with the. Customer interviews before we touch pricing.")
        .contains(.unfinished)),
    ("review: a row of fragments is choppy",
     flawKinds("The punctuation. Of murmur is terrible. It seems to get the words right. But for some reason. It adds periods and punctuation. All over the sentences.")
        .contains(.choppy)),
    ("review: correct text raises nothing",
     ["Sounds good, see you at three. I'll bring the contract. Let me know if anything changes.",
      "Dr. White called at 3 p.m. about the U.S. order. Check the Next.js build and example.com after that.",
      "Is Friday still good for the call? After lunch we met with the whole team. You sent it already?",
      "Yes. No. Maybe. Okay then. Fine by me. See you. Bye now.",
      "Hey Sam. Quick update on the site. The new landing page is live as of this morning.",
      "Can you also add a feature monitoring Murmur output on a heartbeat to look for obvious flaws to improve the output?",
      "Post it in the Slack channel on Monday."].allSatisfy { flawKinds($0).isEmpty }),
    ("review: the tally and the log are on and off as documented",
     Config.default.outputReview && !Config.default.outputReviewLog),
    ("spacing: text after a full stop gets a space",
     SmartSpacing.needsLeadingSpace(before: "The next", preceding: .character("."), continuesLastPaste: false)),
    ("spacing: nothing is added at the start of a field, after a space or a new line",
     !SmartSpacing.needsLeadingSpace(before: "The next", preceding: .nothing, continuesLastPaste: true)
        && !SmartSpacing.needsLeadingSpace(before: "The next", preceding: .character(" "), continuesLastPaste: true)
        && !SmartSpacing.needsLeadingSpace(before: "The next", preceding: .character("\n"), continuesLastPaste: true)),
    ("spacing: nothing is added after an opening bracket or before a closing mark",
     !SmartSpacing.needsLeadingSpace(before: "see below", preceding: .character("("), continuesLastPaste: false)
        && !SmartSpacing.needsLeadingSpace(before: ", and then", preceding: .character("d"), continuesLastPaste: false)),
    ("spacing: an app that will not say is spaced only straight after Murmur's own paste",
     SmartSpacing.needsLeadingSpace(before: "The next", preceding: .unknown, continuesLastPaste: true)
        && !SmartSpacing.needsLeadingSpace(before: "The next", preceding: .unknown, continuesLastPaste: false)),
    ("spacing is on unless the config turns it off", Config.default.smartSpacing),
]

func bare(_ text: String, limit: Int = 4, field: ShortStatement.Field = .unknown) -> String {
    ShortStatement.withoutClosingStop(text, wordLimit: limit, field: field)
}

let stopChecks: [(name: String, pass: Bool)] = [
    ("short: a name said into a search box has no full stop", bare("MrBeast.") == "MrBeast"),
    ("short: two to four words have no full stop",
     bare("Sounds good.") == "Sounds good" && bare("On my way.") == "On my way"
        && bare("See you at three.") == "See you at three"),
    ("short: five words and up keep theirs",
     bare("I will send it tonight.") == "I will send it tonight."
        && bare("The new landing page is live as of this morning.")
            == "The new landing page is live as of this morning."),
    ("short: a question mark or an exclamation mark stays",
     bare("Is it ready?") == "Is it ready?" && bare("Great!") == "Great!"),
    ("short: two sentences keep both stops",
     bare("Yes. Thanks.") == "Yes. Thanks." && bare("Really? Okay.") == "Really? Okay."),
    ("short: a dot that belongs to the word stays",
     bare("At 3 p.m.") == "At 3 p.m." && bare("Ship to the U.S.") == "Ship to the U.S."
        && bare("Milk, eggs, etc.") == "Milk, eggs, etc." && bare("Wait...") == "Wait..."),
    ("short: a dot inside the last word is not mistaken for one",
     bare("Next.js.") == "Next.js" && bare("Version 3.5.") == "Version 3.5"
        && bare("example.com.") == "example.com"),
    ("short: a title is not a sentence end", bare("Dr. White.") == "Dr. White"),
    ("short: one sentence into a one-line field has no full stop at any length",
     bare("How do I fix a leaking kitchen faucet.", field: .singleLine)
        == "How do I fix a leaking kitchen faucet"
        && bare("How do I fix a leaking kitchen faucet.", field: .multiLine)
            == "How do I fix a leaking kitchen faucet."
        && bare("How do I fix a leaking kitchen faucet.") == "How do I fix a leaking kitchen faucet."),
    ("short: two sentences into a one-line field keep their stops",
     bare("It broke again this morning. Send help today please.", field: .singleLine)
        == "It broke again this morning. Send help today please."),
    ("short: a limit of zero keeps every full stop",
     bare("MrBeast.", limit: 0) == "MrBeast." && bare("MrBeast.", limit: 0, field: .singleLine) == "MrBeast."),
    ("short: search boxes, text fields and combo boxes are one line",
     ShortStatement.kind(role: "AXTextField", subrole: nil) == .singleLine
        && ShortStatement.kind(role: "AXComboBox", subrole: nil) == .singleLine
        && ShortStatement.kind(role: "AXGroup", subrole: "AXSearchField") == .singleLine
        && ShortStatement.kind(role: "AXTextArea", subrole: nil) == .multiLine
        && ShortStatement.kind(role: "AXWebArea", subrole: nil) == .unknown
        && ShortStatement.kind(role: nil, subrole: nil) == .unknown),
    ("short: the limit is four words unless the config changes it",
     Config.default.shortStatementWords == 4),
]

let mendChecks: [(name: String, pass: Bool)] = stopChecks + reviewChecks + [
    ("mending never changes a word",
     mendCases.allSatisfy { bareWords(SentenceMender.mend($0.input)) == bareWords($0.input) }
        && pieceCases.allSatisfy {
            bareWords(SentenceMender.mend(pieces: $0.pieces, names: reviewNames))
                == bareWords($0.pieces.joined(separator: " "))
        }),
    ("a name from the vocabulary keeps its capital when its sentence is joined",
     SentenceMender.mend(
        "I sent the invoice. To Brightwater on Monday.",
        names: SentenceMender.names(inVocabulary: "Brightwater, Supabase"))
        == "I sent the invoice to Brightwater on Monday."
        && SentenceMender.mend(
            "We moved the meeting. Brightwater asked for more time.",
            names: SentenceMender.names(inVocabulary: "Brightwater, Supabase"))
        == "We moved the meeting. Brightwater asked for more time."),
    ("a subject that carries a clause of its own still takes its verb",
     SentenceMender.mend("The only thing they did not like. Was the stock photo at the top of the page.")
        == "The only thing they did not like was the stock photo at the top of the page."
        && SentenceMender.mend("The client they hired left on Monday. Was the invoice paid?")
        == "The client they hired left on Monday. Was the invoice paid?"),
    ("paragraphs are mended one at a time",
     SentenceMender.mend("The new page. Is live.\n\nSend me the photos.")
        == "The new page is live.\n\nSend me the photos."),
    ("mending is on unless the config turns it off", Config.default.mendSentences),
    ("nothing is cut while less than ten seconds is waiting",
     cutSeconds([(4, true), (1, false), (4, true)]) == nil),
    ("with ten seconds waiting, the cut goes to the longest pause",
     longPauseCut.map { $0 > 7 && $0 < 8 } ?? false),
    ("a half-second pause is not enough until fourteen seconds are waiting",
     cutSeconds([(8, true), (0.5, false), (3.5, true)]) == nil
        && (lateCut.map { $0 > 8 && $0 < 8.5 } ?? false)),
    ("someone talking without a breath is cut at a gap between words",
     breathlessCut.map { $0 > 12 && $0 < 12.3 } ?? false),
]

// MARK: - Settings window

func settle(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

var savedByWindow: [Config] = []
let settingsModel = SettingsModel(config: .default)
settingsModel.onChange = { savedByWindow.append($0) }
settingsModel.config.notesDirectory = "~/a"
settingsModel.config.notesDirectory = "~/ab"
// The app hears of something else before the typing has been saved.
settingsModel.sync(.default)
let typingKept = settingsModel.config.notesDirectory == "~/ab"
settle(0.5)
let savedOnce = savedByWindow.map(\.notesDirectory) == ["~/ab"]

// Changing something else leaves the word list in the file exactly as it was.
let wordsLeftAlone = savedByWindow.last?.vocabularyPrompt == Config.default.vocabularyPrompt
    && savedByWindow.last?.vocabulary == Config.default.vocabulary

// The two lists in the file are one list on screen.
let shownWords = settingsModel.words.map(\.text)
let oneWordList = shownWords
    == ["GitHub", "macOS", "JavaScript", "Next.js", "API", "repo", "webhook"]
    && settingsModel.words[0].heard == ["Git Hub", "github"]

settingsModel.newWord = " Supabase , github,"
settingsModel.addNewWord()
settle(0.5)
let wordAdded = settingsModel.newWord.isEmpty
    && savedByWindow.last?.vocabularyPrompt
        == "github, macOS, JavaScript, Next.js, API, repo, webhook, Supabase."

settingsModel.words.removeAll { $0.text == "repo" || $0.text == "github" }
settle(0.5)
let wordRemoved = savedByWindow.last?.vocabularyPrompt
        == "macOS, JavaScript, Next.js, API, webhook, Supabase."
    && savedByWindow.last?.vocabulary["Git Hub"] == nil
    && savedByWindow.last?.vocabulary["Mac OS"] == "macOS"

// A wrong spelling is only a replacement once both halves are there.
let supabase = settingsModel.words.count - 1
settingsModel.words[supabase].heard = ["super base", ""]
settingsModel.words[supabase].text = ""
settle(0.5)
settingsModel.sync(settingsModel.config)
let halfRowKept = settingsModel.words[supabase].heard == ["super base", ""]
    && savedByWindow.last?.vocabulary["super base"] == nil
    && savedByWindow.last?.vocabulary[""] == nil
settingsModel.words[supabase].text = "Supabase"
settingsModel.newWord = "Vercel"
settingsModel.flush()
let finishedRowSaved = savedByWindow.last?.vocabulary["super base"] == "Supabase"
    && savedByWindow.last?.vocabularyPrompt.hasSuffix("Supabase, Vercel.") == true
let savesBefore = savedByWindow.count
settle(0.5)
let flushedOnce = savedByWindow.count == savesBefore

// One switch for Claude. It never says on while nothing could be sent.
let offWithoutKey = !settingsModel.usesClaude && settingsModel.config.llmFormatting
settingsModel.usesClaude = true
let asksForKey = settingsModel.isAskingForKey
settingsModel.keySource = "a key"
settingsModel.isAskingForKey = false
let onWithKey = settingsModel.usesClaude
settingsModel.usesClaude = false
let bothOff = !settingsModel.usesClaude && !settingsModel.config.llmFormatting
    && !settingsModel.config.notesSummary && !settingsModel.isAskingForKey

// The dictation key and the mouse button behind it are one menu.
settingsModel.key = .newMouse
let mouseWaits = settingsModel.config.isWaitingForMouseButton && settingsModel.key == .newMouse
settingsModel.config.hotkeyMouseButton = 4
let mouseChosen = settingsModel.key == .mouse
settingsModel.key = .keyboard(.fn)
let keyChosen = settingsModel.config.hotkey == .fn
settingsModel.flush()
let savesBeforeHandEdit = savedByWindow.count

var editedByHand = settingsModel.config
editedByHand.vocabulary = ["a": "b"]
editedByHand.vocabularyPrompt = "b"
settingsModel.sync(editedByHand)
settle(0.5)
let handEditShown = settingsModel.words.map(\.heard) == [["a"]]
    && savedByWindow.count == savesBeforeHandEdit

/// Runs the pill for a while and says how many points wide its body is.
func pillSettled(_ mode: Pill.Mode) -> Bool {
    let pill = Pill()
    pill.show(.recording)
    for _ in 0..<60 { pill.hear(0.5); pill.step(1.0 / 60) }
    pill.show(mode)
    for _ in 0..<60 { pill.step(1.0 / 60) }
    let up = !pill.isGone
    pill.leave()
    for _ in 0..<60 { pill.step(1.0 / 60) }
    return up && pill.isGone
}

/// The most and least the pill opens over six seconds of the same syllables,
/// said into a microphone whose stressed words come in at `peak` RMS.
func pillRange(peak: Float, floor: Float) -> (loud: CGFloat, quiet: CGFloat) {
    let pill = Pill()
    pill.show(.recording)
    var loud: CGFloat = 0, quiet: CGFloat = 1
    for tick in 0..<360 {
        // Four syllables a second, then a breath every two seconds.
        let time = Float(tick) / 60
        let breath = time.truncatingRemainder(dividingBy: 2) > 1.6
        let shape = breath ? 0 : pow(abs(sin(time * 4 * .pi)), 0.7)
        let rms = max(floor, peak * shape)
        if tick % 5 == 0 { pill.hear(min(1, max(0, (20 * log10(rms) + 50) / 50))) }
        pill.step(1.0 / 60)
        if tick > 120 { loud = max(loud, pill.reaction); quiet = min(quiet, pill.reaction) }
    }
    return (loud, quiet)
}
let quietMicrophone = pillRange(peak: 0.019, floor: 0.0025)
let loudMicrophone = pillRange(peak: 0.16, floor: 0.0034)
let emptyRoom = pillRange(peak: 0.0025, floor: 0.0025)

let windowChecks: [(name: String, pass: Bool)] = [
    ("the pill opens as far for a quiet microphone as for a loud one",
     quietMicrophone.loud > 0.6 && loudMicrophone.loud > 0.6
        && abs(quietMicrophone.loud - loudMicrophone.loud) < 0.25),
    ("the pill settles between phrases on both",
     quietMicrophone.quiet < 0.08 && loudMicrophone.quiet < 0.08),
    ("room noise does not move the pill", emptyRoom.loud < 0.05),
    ("typing in settings is not undone by the app", typingKept),
    ("typing is saved once, when it stops", savedOnce),
    ("changing one setting leaves the word list in the file untouched", wordsLeftAlone),
    ("names and corrections show up as one list", oneWordList),
    ("a word typed in the box is added once, in the spelling typed last", wordAdded),
    ("removing a word removes its corrections with it", wordRemoved),
    ("the Claude switch is off without a key, and asks for one", offWithoutKey && asksForKey),
    ("the Claude switch covers cleanup and summaries together", onWithKey && bothOff),
    ("choosing a key and choosing a mouse button are one menu",
     mouseWaits && mouseChosen && keyChosen),
    ("a half-typed correction stays on screen and out of the file", halfRowKept),
    ("closing the window saves the last thing typed, once", finishedRowSaved && flushedOnce),
    ("a hand edit shows up without being saved back", handEditShown),
    ("the pill comes and goes in every state",
     [.transcribing, .message("Nothing heard"), .done("3 words")].allSatisfy(pillSettled)),
]

print("  pill range: quiet mic \(quietMicrophone), loud mic \(loudMicrophone), room \(emptyRoom)")
for check in mendChecks + windowChecks {
    if check.pass {
        passed += 1
        print("  ok   \(check.name)")
    } else {
        failed += 1
        print("  FAIL \(check.name)")
    }
}

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
