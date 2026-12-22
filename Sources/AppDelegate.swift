import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var config = Config.load()
    private var statusItem: NSStatusItem!
    private var engine: WhisperEngine!
    private var recorder = AudioRecorder()
    private var hotkey: HotkeyMonitor?
    private var accessibilityPoll: Timer?
    private var overlay = OverlayWindow()
    private var formatter: TextFormatter!
    private var llm: LLMFormatter!
    private var history: History!
    private let reviewer = OutputReviewer()

    private var modelReady = false
    private var statusLine = "Loading model…"
    private var tapRecoveries = 0

    private let setup = SetupWindowController()
    private var setupPoll: Timer?
    private var modelState: SetupWindowController.ModelState = .loading
    private var downloader: ModelDownloader?
    private var lastMenuPercent = -1

    private lazy var settings = SettingsWindowController(config: config)

    private let meeting = MeetingRecorder()
    private var notesFile: NotesFile?
    private var latestNotesFile: URL?

    // MARK: - Dictation state

    /// One dictation, from key-down to text landing in a window.
    ///
    /// Held as an object rather than a set of fields on the delegate because a
    /// decode that is still running when the user starts talking again belongs
    /// to the *old* dictation. Reading the delegate's current state from those
    /// completions is what used to let a finished transcription hide the live
    /// recording overlay of the one that replaced it.
    private final class Session {
        let id: Int
        let startedAt = Date()
        /// Raw transcripts, in the order they were spoken. Streaming produces
        /// several per dictation, and one that has to be decoded a second time
        /// can finish after the one that follows it.
        var pieces: [String] { texts.sorted { $0.key < $1.key }.map(\.value) }
        var texts: [Int: String] = [:]
        var piecesSent = 0
        var pendingDecodes = 0
        /// Set once the final piece of audio has been handed over, so the
        /// session knows there is nothing more coming.
        var tailEnqueued = false
        /// At least one decode found something that looked like speech. Drives
        /// whether the formatter applies the aggressive half of the
        /// hallucination blocklist, and nothing more than that.
        var heardSpeech = false
        /// At least one decode had audio above the threshold of audibility in
        /// it. The only condition under which a transcript is thrown away.
        var heardAudio = false
        var audioSeconds: Double = 0
        var cancelled = false
        /// Hybrid mode: a tap latched recording on, so the key coming up is not
        /// the end of the dictation.
        var latched = false
        /// A decode begun at a pause, in case the pause is the end.
        var headStart: HeadStart?
        /// When the key came up, for knowing how long the user then waited.
        var releasedAt: Date?
        var usedHeadStart = false

        init(id: Int) { self.id = id }
    }

    private var sessionCounter = 0
    /// The dictation currently capturing audio, if any.
    private var capturing: Session?
    /// Every dictation not yet finished, including ones still decoding after
    /// their key came up. Retained here so their text is never dropped just
    /// because a newer dictation started.
    private var openSessions: [Session] = []

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        WhisperEngine.captureLibraryLogging()
        Log.info("murmur starting up")
        notePowerState()
        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in self?.notePowerState() }

        formatter = TextFormatter(config: config)
        llm = LLMFormatter(config: config)
        configureReview()
        engine = makeEngine()
        history = History(limit: config.historyLimit, persists: config.persistHistory)
        overlay.isEnabled = config.showOverlay

        buildStatusItem()
        wireRecorder()
        wireSetup()
        wireSettings()
        buildMainMenu()
        CredentialStore.shared.refresh(config: config) { [weak self] in self?.refreshMenu() }

        if setupIsNeeded {
            // Something is missing, so say what in one window. The system
            // permission dialogs wait for the buttons in it, where they come
            // with an explanation, and are not stacked on the screen at launch.
            loadModel()
            startHotkey(prompt: false)
            presentSetup()
        } else {
            loadModel()
            AudioRecorder.requestPermission { [weak self] granted in
                guard let self else { return }
                if !granted {
                    self.statusLine = "Microphone access denied"
                    self.refreshMenu()
                }
            }
            startHotkey()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Log.info("murmur shutting down")
        stopPollingForAccessibility()
        hotkey?.stop()
        if recorder.isRecording { recorder.stop() }
        if meeting.isBusy {
            // No time left to decode the tail. Save what was transcribed.
            var notes = meeting.abandon()
            notes.summaryNote =
                "Murmur quit before this meeting was finished, so the last moments are missing."
            notesFile?.write(notes.markdown())
        }
        notesFile?.flush()
        engine?.shutdown()
    }

    // MARK: - Setup

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon(.idle)
        refreshMenu()
    }

    private enum IconState { case idle, recording, working, error }

    private func setIcon(_ state: IconState) {
        guard let button = statusItem.button else { return }
        let name: String
        switch state {
        case .idle: name = meeting.isRecording ? "record.circle" : "mic"
        case .recording: name = "mic.fill"
        case .working: name = "waveform"
        case .error: name = "mic.slash"
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Murmur")
        image?.isTemplate = true
        button.image = image
    }

    private func wireRecorder() {
        recorder.onLevel = { [weak self] level in
            self?.overlay.update(level: level)
        }

        // An abandoned recording used to leave the overlay showing a level
        // meter for a recorder that was no longer running, so the dictation
        // just ended in silence. Say what happened instead.
        recorder.onInterrupted = { [weak self] reason in
            guard let self else { return }
            Log.warn("recording interrupted: \(reason)")
            self.abandonCapture()
            self.overlay.set(state: .message(reason))
            self.statusLine = reason
            self.setIcon(.error)
            self.refreshMenu()
        }

        // Speech finalized at a pause. Decoding it now is what keeps a two
        // minute dictation from becoming a ten second wait at the end of it.
        recorder.onSegment = { [weak self] samples, pause in
            guard let self, let session = self.capturing else { return }
            self.decode(samples, for: session, isTail: false, pause: pause)
        }

        // A pause may be the end of the dictation. Start on it now, and if it
        // was the end most of the wait is already over. Left out while a
        // meeting is being taken down, which has its own use for the decoder.
        recorder.onPause = { [weak self] pause, samples in
            guard let self, let session = self.capturing, session.pendingDecodes == 0,
                  !self.meeting.isBusy else { return }
            session.headStart?.abandon()
            let context = session.pieces.joined(separator: " ")
            session.headStart = HeadStart(
                pause: pause, samples: samples, continuing: context.isEmpty ? nil : context,
                engine: self.engine)
        }
        recorder.onPauseEnded = { [weak self] pause in
            guard let session = self?.capturing, session.headStart?.pause == pause else { return }
            session.headStart?.abandon()
            session.headStart = nil
        }

        recorder.onDurationLimit = { [weak self] in
            guard let self else { return }
            Log.warn("dictation reached the length ceiling; finishing it")
            self.finishCapture(reason: .durationLimit)
        }
    }

    private func makeEngine() -> WhisperEngine {
        let engine = WhisperEngine(config: config)
        // The menu says whether the model is in memory, so it has to hear
        // about it coming and going.
        engine.onLoadedChange = { [weak self] _ in self?.refreshMenu() }
        return engine
    }

    private func loadModel() {
        // A missing file is not an error to report, it is a step the user has
        // not taken yet. The setup window is where it gets taken.
        guard FileManager.default.fileExists(atPath: config.modelPath) else {
            modelReady = false
            modelState = .missing(
                megabytes: ModelStore.knownModel(forPath: config.modelPath)?.megabytes)
            statusLine = "Speech model needed"
            setIcon(.error)
            refreshMenu()
            refreshSetup()
            return
        }

        modelState = .loading
        refreshSetup()
        engine.load { [weak self] result in
            guard let self else { return }
            defer { self.refreshSetup() }
            switch result {
            case .success:
                self.modelReady = true
                self.modelState = .ready
                // Don't claim readiness while the hotkey is still blocked, since
                // that message would hide the thing the user has to act on.
                if self.hotkey != nil {
                    self.statusLine = self.readyLine
                    self.setIcon(.idle)
                }
            case .failure(let error):
                self.modelReady = false
                self.modelState = .failed(error.message)
                self.statusLine = error.message
                self.setIcon(.error)
            }
            self.refreshMenu()
        }
    }

    // MARK: - First-run setup

    private var microphoneState: SetupWindowController.MicrophoneState {
        switch AudioRecorder.authorizationStatus {
        case .authorized: return .granted
        case .notDetermined: return .undetermined
        default: return .denied
        }
    }

    private var setupState: SetupWindowController.State {
        SetupWindowController.State(
            model: modelState,
            microphone: microphoneState,
            accessibility: HotkeyMonitor.hasAccessibilityPermission(prompt: false),
            hotkeyName: config.hotkeyDisplayName,
            modelPath: config.modelPath)
    }

    private var setupIsNeeded: Bool {
        !FileManager.default.fileExists(atPath: config.modelPath)
            || microphoneState != .granted
            || !HotkeyMonitor.hasAccessibilityPermission(prompt: false)
    }

    private func wireSetup() {
        setup.onDownload = { [weak self] in self?.downloadModel() }
        setup.onCancelDownload = { [weak self] in
            guard let self else { return }
            self.downloader?.cancel()
            self.downloader = nil
            self.loadModel()
        }
        setup.onMicrophone = { [weak self] in
            guard let self else { return }
            if self.microphoneState == .undetermined {
                AudioRecorder.requestPermission { [weak self] _ in self?.refreshSetup() }
            } else {
                self.openMicrophoneSettings()
            }
        }
        setup.onAccessibility = { [weak self] in
            // The prompting form is what adds Murmur to the list in System
            // Settings, so the user only has to flip its switch.
            _ = HotkeyMonitor.hasAccessibilityPermission(prompt: true)
            self?.openAccessibilitySettings()
        }
        setup.onClosed = { [weak self] in
            self?.setupPoll?.invalidate()
            self?.setupPoll = nil
        }
    }

    @objc private func presentSetup() {
        setup.show(setupState)
        guard setupPoll == nil else { return }
        // Permissions are granted in another app, so the only way to notice is
        // to look again.
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshSetup()
        }
        RunLoop.main.add(timer, forMode: .common)
        setupPoll = timer
    }

    private func refreshSetup() {
        guard setup.isVisible else { return }
        setup.update(setupState)
    }

    private func downloadModel() {
        guard downloader == nil,
              let model = ModelStore.knownModel(forPath: config.modelPath) else { return }

        let downloader = ModelDownloader(
            model: model, destination: URL(fileURLWithPath: config.modelPath))
        downloader.onProgress = { [weak self] fraction in
            guard let self else { return }
            self.modelState = .downloading(fraction)
            self.statusLine = String(format: "Downloading model… %.0f%%", fraction * 100)
            self.refreshSetup()
            // Rebuilding the menu on every progress tick would fight a user
            // who has it open, so it only changes on whole percents.
            let percent = Int(fraction * 100)
            if percent != self.lastMenuPercent {
                self.lastMenuPercent = percent
                self.refreshMenu()
            }
        }
        downloader.onFinish = { [weak self] result in
            guard let self else { return }
            self.downloader = nil
            switch result {
            case .success:
                self.statusLine = "Loading model…"
                self.loadModel()
            case .failure(let failure):
                self.modelState = .failed(failure.message)
                self.statusLine = failure.message
                self.refreshMenu()
                self.refreshSetup()
            }
        }
        self.downloader = downloader
        modelState = .downloading(0)
        refreshSetup()
        downloader.start()
    }

    /// The line at the top of the menu, which is also the instructions.
    private var readyLine: String {
        let key = config.hotkeyDisplayName
        if config.isWaitingForMouseButton { return "Press the mouse button you want to use" }
        switch config.hotkeyMode {
        case .hold: return "Ready. Hold \(key) and talk"
        case .toggle: return "Ready. Press \(key) and talk"
        case .hybrid: return "Ready. Hold or press \(key) and talk"
        }
    }

    private func startHotkey(prompt: Bool = true) {
        if HotkeyMonitor.hasAccessibilityPermission(prompt: prompt) {
            installHotkey()
        } else {
            statusLine = "Waiting for Accessibility access…"
            setIcon(.error)
            refreshMenu()
            pollForAccessibility()
        }
    }

    /// A CGEventTap can only be created while the process is trusted, and the
    /// check happens once at startup. Granting access later used to leave the
    /// app sitting there doing nothing until it was manually relaunched, with
    /// no indication that a restart was what it needed.
    private func installHotkey() {
        hotkey?.stop()

        let monitor = HotkeyMonitor(
            hotkey: config.hotkey, mouseButton: config.hotkeyMouseButton)
        monitor.onMouseButtonChosen = { [weak self] button in
            guard let self else { return }
            self.config.hotkeyMouseButton = button
            self.config.save()
            if self.modelReady { self.statusLine = self.readyLine }
            self.refreshMenu()
        }
        monitor.onPress = { [weak self] in self?.hotkeyPressed() }
        monitor.onRelease = { [weak self] in self?.hotkeyReleased() }
        monitor.onCancelKey = { [weak self] in self?.cancelEverything() }
        monitor.onTapRecovered = { [weak self] in
            guard let self else { return }
            self.tapRecoveries += 1
            self.refreshMenu()
        }

        if monitor.start() {
            hotkey = monitor
            stopPollingForAccessibility()
            statusLine = modelReady ? readyLine : "Loading model…"
            setIcon(modelReady ? .idle : .working)
        } else {
            hotkey = nil
            statusLine = "Waiting for Accessibility access…"
            setIcon(.error)
            pollForAccessibility()
        }
        refreshMenu()
    }

    private func pollForAccessibility() {
        guard accessibilityPoll == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.hotkey == nil else { return }
            // prompt: false, because the prompt was already shown once at launch, and
            // re-raising it every two seconds would be hostile.
            guard HotkeyMonitor.hasAccessibilityPermission(prompt: false) else { return }
            self.installHotkey()
        }
        RunLoop.main.add(timer, forMode: .common)
        accessibilityPoll = timer
    }

    private func stopPollingForAccessibility() {
        accessibilityPoll?.invalidate()
        accessibilityPoll = nil
    }

    // MARK: - Hotkey gestures

    private func hotkeyPressed() {
        switch config.hotkeyMode {
        case .hold:
            beginCapture()

        case .toggle:
            if capturing != nil {
                finishCapture(reason: .userEnded)
            } else {
                beginCapture()
            }

        case .hybrid:
            // A press while latched is the user tapping to stop.
            if let session = capturing, session.latched {
                finishCapture(reason: .userEnded)
            } else {
                beginCapture()
            }
        }
    }

    private func hotkeyReleased() {
        guard let session = capturing else { return }

        switch config.hotkeyMode {
        case .toggle:
            return  // only presses matter

        case .hold:
            finishCapture(reason: .userEnded)

        case .hybrid:
            guard !session.latched else { return }
            // A tap too short to be speech is read as "start recording and keep
            // going" rather than as an accident, which is what makes a two
            // minute dictation possible without holding a key for two minutes.
            if Date().timeIntervalSince(session.startedAt) < config.minimumDurationSeconds {
                session.latched = true
                Log.debug("hybrid tap latched recording on")
                overlay.set(state: .recording)
            } else {
                finishCapture(reason: .userEnded)
            }
        }
    }

    /// Escape. Throws away whatever is in flight without inserting anything.
    private func cancelEverything() {
        guard capturing != nil || !openSessions.isEmpty else { return }

        Log.info("cancelled by Escape")
        for session in openSessions {
            session.cancelled = true
            session.headStart?.abandon()
        }
        openSessions.removeAll()
        capturing = nil
        if recorder.isRecording { recorder.stop() }
        engine.cancelDictation()

        overlay.set(state: .message("Cancelled"))
        setIcon(.idle)
    }

    // MARK: - Dictation

    private func beginCapture() {
        guard modelReady else {
            overlay.set(state: .message("Still loading…"))
            return
        }
        guard capturing == nil, !recorder.isRecording else { return }

        // First thing, before the microphone: if the model is resting or has
        // gone cold, the seconds the user spends talking are the seconds it
        // has to get ready.
        engine.prepare()

        sessionCounter += 1
        let session = Session(id: sessionCounter)

        recorder.maxDuration = config.maxRecordingSeconds
        recorder.streamingEnabled = config.streamingEnabled

        do {
            try recorder.start()
        } catch {
            presentRecorderFailure(error)
            return
        }

        capturing = session
        openSessions.append(session)
        overlay.set(state: .recording)
        setIcon(.recording)
        if config.soundFeedback { NSSound(named: "Tink")?.play() }
    }

    private enum FinishReason {
        case userEnded
        case durationLimit
    }

    private func finishCapture(reason: FinishReason) {
        guard let session = capturing else { return }
        capturing = nil

        let (tail, duration, pause) = recorder.stop()
        session.releasedAt = Date()
        if config.soundFeedback { NSSound(named: "Pop")?.play() }
        session.audioSeconds = duration

        // A quick tap of the key is almost always accidental, but only when
        // nothing has already been transcribed for this dictation.
        let nothingCaptured = session.pieces.isEmpty
            && session.pendingDecodes == 0
            && tail.isEmpty
        let tooShort = duration < config.minimumDurationSeconds && session.pieces.isEmpty
            && session.pendingDecodes == 0

        if nothingCaptured || tooShort {
            drop(session)
            overlay.set(state: .hidden)
            setIcon(.idle)
            return
        }

        if reason == .durationLimit {
            overlay.set(state: .message("Reached the \(Int(config.maxRecordingSeconds))s limit"))
        } else {
            overlay.set(state: .transcribing)
        }
        setIcon(.working)
        decode(tail, for: session, isTail: true, pause: pause)
    }

    /// The recorder gave up mid-dictation. Nothing usable is left.
    private func abandonCapture() {
        guard let session = capturing else { return }
        capturing = nil
        session.cancelled = true
        drop(session)
    }

    private func drop(_ session: Session) {
        session.headStart?.abandon()
        session.headStart = nil
        openSessions.removeAll { $0 === session }
    }

    /// - Parameter pause: the pause this audio says nothing more than, if any. A
    ///   decode begun there is the decode of this.
    private func decode(
        _ samples: [Float], for session: Session, isTail: Bool, pause: Int? = nil
    ) {
        if isTail { session.tailEnqueued = true }

        // A tail that is pure trailing silence after a streamed segment has
        // nothing left to say, and decoding it only risks a hallucination.
        let tailIsNegligible = isTail
            && !session.pieces.isEmpty
            && Double(samples.count) / Double(AudioAnalysis.sampleRate) < 0.35

        guard !samples.isEmpty, !tailIsNegligible else {
            if isTail, session.pendingDecodes == 0 { complete(session) }
            return
        }

        session.pendingDecodes += 1
        let context = session.pieces.joined(separator: " ")

        let place = session.piecesSent
        session.piecesSent += 1
        let finished: (Result<Transcription, MurmurError>) -> Void = { [weak self] result in
            guard let self else { return }
            guard !session.cancelled else { return }

            session.pendingDecodes -= 1

            switch result {
            case .success(let transcription):
                let text = transcription.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { session.texts[place] = text }
                if !transcription.likelySilent { session.heardSpeech = true }
                if !transcription.definitelySilent { session.heardAudio = true }

            case .failure(.cancelled):
                return

            case .failure(let error):
                Log.error("decode failed: \(error.message)")
                if self.mayDrive(session) {
                    self.overlay.set(state: .message(error.message))
                    self.setIcon(.idle)
                }
            }

            if session.tailEnqueued, session.pendingDecodes == 0 {
                self.complete(session)
            }
        }

        let headStart = session.headStart
        session.headStart = nil
        guard let headStart, headStart.pause == pause else {
            headStart?.abandon()
            engine.transcribe(
                samples: samples, continuing: context.isEmpty ? nil : context,
                completion: finished)
            return
        }
        headStart.claim { [weak self] result in
            guard let self else { return }
            if case .success = result {
                session.usedHeadStart = true
                finished(result)
            } else if !session.cancelled {
                self.engine.transcribe(
                    samples: samples, continuing: context.isEmpty ? nil : context,
                    completion: finished)
            }
        }
    }

    private func complete(_ session: Session) {
        guard !session.cancelled else {
            drop(session)
            return
        }

        // Whisper ends a sentence wherever the speaker stopped to think. The
        // mender puts those back together before anything else reads the text.
        let raw = config.mendSentences
            ? SentenceMender.mend(
                pieces: session.pieces,
                names: SentenceMender.names(inVocabulary: config.vocabularyPrompt))
            : session.pieces.joined(separator: " ")
        let text = formatter.format(raw, likelySilent: !session.heardSpeech)

        // Nothing audible was recorded, so nothing whisper returned came from
        // the user. Fed a quiet room, whisper does not return nothing. It
        // returns a fluent sentence, and a phrase blocklist only catches the
        // wordings someone thought to write down.
        //
        // The bar for this is deliberately the *absolute* one: no frame in the
        // clip reached audibility. An earlier version discarded on the dynamic
        // measurement instead and threw away real dictations, six in one
        // session, 17 to 29 characters each, every one of them decoded from
        // audio the user had actually spoken into. A heuristic that can be
        // wrong in that direction does not get to delete text; it only gets to
        // narrow the hallucination blocklist, which is what `likelySilent`
        // still does inside the formatter.
        //
        // It still goes into history either way, so a false positive costs a
        // menu click rather than the dictation.
        if !session.heardAudio, !text.isEmpty {
            drop(session)
            Log.warn("discarded \(text.count) chars decoded from inaudible audio")
            history.record(
                text: text,
                application: History.frontmostApplicationName,
                audioSeconds: session.audioSeconds)
            if mayDrive(session) {
                setIcon(.idle)
                overlay.set(state: .message("Nothing heard"))
            }
            refreshMenu()
            return
        }

        guard !text.isEmpty else {
            drop(session)
            Log.info("dictation produced nothing usable (\(String(format: "%.1f", session.audioSeconds))s)")
            if mayDrive(session) {
                setIcon(.idle)
                overlay.set(state: .message("Nothing heard"))
            }
            return
        }

        // The AI pass runs only on text that survived every gate above, and
        // any failure inside it falls back to `text`, so the worst case is
        // exactly what would have pasted without it. The session stays in
        // openSessions while the call is in flight so Escape can still kill
        // the paste; the overlay keeps its spinner from finishCapture.
        if config.llmFormatting, llm.isConfigured, LLMFormatter.isWorthCleaning(text) {
            llm.cleanup(text) { [weak self] cleaned in
                DispatchQueue.main.async {
                    self?.deliver(cleaned ?? text, for: session)
                }
            }
        } else {
            deliver(text, for: session)
        }
    }

    /// The paste itself, once the text is final.
    private func deliver(_ text: String, for session: Session) {
        drop(session)
        guard !session.cancelled else { return }

        if mayDrive(session) { setIcon(.idle) }

        // A few words are not a sentence: no full stop on a search term or a
        // two-word reply. See `ShortStatement`.
        let text = ShortStatement.withoutClosingStop(
            text, wordLimit: config.shortStatementWords, field: ShortStatement.focusedField())

        history.record(
            text: text,
            application: History.frontmostApplicationName,
            audioSeconds: session.audioSeconds)
        if config.outputReview {
            reviewer.note(
                text, application: History.frontmostApplicationName, pieces: session.pieces.count)
        }

        let outcome = TextInjector.insert(
            text, preserveClipboard: config.preserveClipboard, smartSpacing: config.smartSpacing)
        let elapsed = Date().timeIntervalSince(session.startedAt)
        Log.info(String(
            format: "dictation done: %.1fs audio, %.2fs total, wait %.2fs%@, %d chars, "
                + "%d segment(s)",
            session.audioSeconds, elapsed,
            session.releasedAt.map { Date().timeIntervalSince($0) } ?? 0,
            session.usedHeadStart ? " (head start)" : "", text.count, session.pieces.count))

        if mayDrive(session) {
            switch outcome {
            case .pasted:
                overlay.set(state: .done(summary(of: text)))
            case .blockedBySecureInput:
                overlay.set(state: .message("Copied — secure field"))
            case .failed(let detail):
                overlay.set(state: .message(detail))
            }
        }
        refreshMenu()
    }

    /// Whether this session is still the one the user is watching. A dictation
    /// that finished after a newer one started keeps its text but stops driving
    /// the overlay and the icon.
    private func mayDrive(_ session: Session) -> Bool {
        capturing == nil || capturing === session
    }

    private func summary(of text: String) -> String {
        let words = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count
        return words == 1 ? "1 word" : "\(words) words"
    }

    private func presentRecorderFailure(_ error: Error) {
        let detail = (error as? RecorderError)?.errorDescription ?? error.localizedDescription
        Log.error("could not start recording: \(detail)")
        overlay.set(state: .message(detail))
        statusLine = detail
        setIcon(.error)
        refreshMenu()

        // A missing grant is the common case and is one click to fix, so
        // put the user in front of the right pane instead of a dead end.
        guard let recorderError = error as? RecorderError else { return }
        switch recorderError {
        case .microphoneDenied:
            openMicrophoneSettings()
        case .microphoneUndetermined:
            AudioRecorder.requestPermission { [weak self] granted in
                guard let self else { return }
                self.statusLine = granted ? self.readyLine : "Microphone access denied"
                self.setIcon(granted ? .idle : .error)
                self.refreshMenu()
            }
        default:
            break
        }
    }

    // MARK: - Menu

    private func refreshMenu() {
        let menu = NSMenu()

        addNote(to: menu, statusLine)

        // One line that leads to the fix, and only while there is something to fix.
        if setupIsNeeded || hotkey == nil {
            addItem(to: menu, "Finish Setup…", #selector(presentSetup))
        }
        // A settings file the app could not read is the one thing that silently
        // changes every other setting, so it gets said out loud.
        if Config.loadIssue != nil {
            addItem(to: menu, "Settings File Has a Mistake…", #selector(openSettings))
        }

        menu.addItem(.separator())
        if !history.isEmpty { menu.addItem(historyMenuItem()) }
        if meeting.isRecording {
            addItem(to: menu, "Stop Meeting Notes", #selector(toggleMeetingNotes))
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            addNote(to: menu, "Taking notes since \(formatter.string(from: meeting.notes.startedAt))")
            if let problem = meeting.microphoneProblem { addNote(to: menu, problem) }
            if let problem = meeting.systemAudioProblem {
                addNote(to: menu, "Microphone only: \(problem)")
            }
        } else if meeting.isFinishing {
            addNote(to: menu, "Finishing meeting notes…")
        } else {
            addItem(to: menu, "Start Meeting Notes", #selector(toggleMeetingNotes))
        }
        addItem(to: menu, "Past Meeting Notes", #selector(openMeetingNotes))

        menu.addItem(.separator())
        addItem(to: menu, "Settings…", #selector(openSettings), key: ",")
        menu.addItem(troubleshootingMenuItem())
        addItem(to: menu, "Quit Murmur", #selector(quit), key: "q")

        statusItem.menu = menu
        refreshSettings()
    }

    /// A menu-bar app never shows this menu, but macOS still sends Command-V and
    /// the rest through it. Without one, a key could not be pasted into settings.
    private func buildMainMenu() {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title)
            for (name, action, key) in items {
                menu.addItem(NSMenuItem(title: name, action: action, keyEquivalent: key))
            }
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        add("Murmur", [("Quit Murmur", #selector(NSApplication.terminate(_:)), "q")])
        add("Edit", [
            ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"),
            ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v"),
            ("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w")])
        NSApp.mainMenu = main
    }

    @discardableResult
    private func addItem(
        to menu: NSMenu, _ title: String, _ action: Selector, key: String = ""
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    /// A line that says something and does nothing.
    private func addNote(to menu: NSMenu, _ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    /// Takes the place of Settings… while Option is held, the way macOS tucks
    /// away the parts of its own menus that hardly anyone needs.
    private func troubleshootingMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Troubleshooting", action: nil, keyEquivalent: ",")
        parent.keyEquivalentModifierMask = [.command, .option]
        parent.isAlternate = true
        let submenu = NSMenu()
        addItem(to: submenu, "Check Permissions…", #selector(presentSetup))
        addItem(to: submenu, "Copy Diagnostics", #selector(copyDiagnostics))
        addItem(to: submenu, "Copy Mistake Report", #selector(copyOutputReview))
        addItem(to: submenu, "Open Settings File", #selector(openConfig))
        addItem(to: submenu, "Reload Settings File", #selector(reloadConfig))
        addItem(to: submenu, "Restart Murmur", #selector(restartApp))
        parent.submenu = submenu
        return parent
    }

    private func historyMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        addNote(to: submenu, "Click one to copy it")

        for (index, entry) in history.entries.prefix(10).enumerated() {
            let preview = entry.text.count > 52
                ? String(entry.text.prefix(52)) + "…"
                : entry.text
            let item = NSMenuItem(
                title: preview.replacingOccurrences(of: "\n", with: " "),
                action: #selector(copyHistoryEntry(_:)),
                keyEquivalent: index == 0 ? "c" : "")
            item.target = self
            item.tag = index
            item.toolTip = entry.application.map { "\($0) · \(entry.text)" } ?? entry.text
            submenu.addItem(item)
        }

        submenu.addItem(.separator())
        let clear = NSMenuItem(
            title: "Clear", action: #selector(clearHistory), keyEquivalent: "")
        clear.target = self
        submenu.addItem(clear)

        parent.submenu = submenu
        return parent
    }

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        guard sender.tag >= 0, sender.tag < history.entries.count else { return }
        let entry = history.entries[sender.tag]
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.text, forType: .string)
        overlay.set(state: .done("Copied"))
    }

    @objc private func clearHistory() {
        history.clear()
        refreshMenu()
    }

    // MARK: - Settings

    /// Whether the AI pass is on, for the diagnostics. Having no key is a state
    /// and never an error: the app is fully usable without one.
    private var aiCleanupStatus: String {
        guard config.llmFormatting else { return "off" }
        return llm.credentialSource.map { "on, key from \($0.rawValue)" } ?? "waiting for a key"
    }

    /// The same for the settings window, in a sentence.
    private var keySourceNote: String? {
        switch llm.credentialSource {
        case nil: return nil
        case .keychain: return "API key saved in your Keychain."
        case .config: return "Using the API key in the settings file."
        case .environment: return "Using the API key from your shell."
        case .cli: return "Using your Anthropic command line sign-in."
        }
    }

    @objc private func openSettings() {
        // The file may have been edited by hand since it was last read, and the
        // first change made in the window writes all of it.
        if !settings.isVisible { reloadConfig() }
        settings.show()
        refreshSettings()
    }

    private func wireSettings() {
        let model = settings.model
        model.onChange = { [weak self] changed in
            guard let self else { return }
            changed.save()
            self.apply(changed)
        }
        model.onOpenConfig = { [weak self] in self?.openConfig() }
        model.onReload = { [weak self] in self?.reloadConfig() }
        model.onKeyboardSettings = { [weak self] in self?.openKeyboardSettings() }
        model.onSaveKey = { [weak self] key in self?.saveAPIKey(key) ?? false }
        model.onRemoveKey = { [weak self] in
            CredentialStore.shared.deleteKey()
            self?.credentialsChanged()
        }
    }

    private func refreshSettings() {
        guard settings.isVisible else { return }
        let model = settings.model
        model.sync(config)
        model.problem = Config.loadIssue
        model.keySource = keySourceNote
        if model.keySource != nil { model.isAskingForKey = false }
        model.hasSavedKey = CredentialStore.shared.hasKeychainKey
        model.globeKeyIsTaken = !HotkeyMonitor.globeKeyIsFree()
    }

    /// The key is typed in the settings window by its owner and goes straight to
    /// the Keychain. It never touches the config file, the log or the pasteboard.
    private func saveAPIKey(_ key: String) -> Bool {
        guard CredentialStore.shared.saveKey(key) else { return false }
        // A key that was sitting in the config file in plain text has a better
        // home now.
        if !config.llmApiKey.isEmpty {
            config.llmApiKey = ""
            config.save()
        }
        credentialsChanged()
        return true
    }

    private func credentialsChanged() {
        llm = LLMFormatter(config: config)
        CredentialStore.shared.refresh(config: config) { [weak self] in self?.refreshMenu() }
        refreshMenu()
    }

    @objc private func openConfig() {
        let url = Config.configURL
        if !FileManager.default.fileExists(atPath: url.path) { config.save() }
        NSWorkspace.shared.open(url)
    }

    /// Low Power Mode slows the chip the model runs on, so the log says when
    /// it is on. Without this line a slow decode looks like a slow app.
    private func notePowerState() {
        Log.info("low power mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")
    }

    @objc private func copyDiagnostics() {
        var report = ["Murmur diagnostics", "—"]
        report.append("hotkey: \(config.hotkey.rawValue) (\(config.hotkeyMode.rawValue))")
        report.append("tap installed: \(hotkey != nil), healthy: \(hotkey?.isHealthy ?? false)")
        report.append("tap re-arms this session: \(tapRecoveries)")
        report.append("model ready: \(modelReady) — \(config.modelPath)")
        report.append("model in memory: \(engine?.isLoaded ?? false), "
            + (config.modelIdleMinutes > 0
                ? "released after \(config.modelIdleMinutes) min idle"
                : "kept loaded"))
        report.append("beam: \(config.beamSize), streaming: \(config.streamingEnabled)")
        report.append(
            "low power mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")")
        report.append("mending: \(config.mendSentences), spacing: \(config.smartSpacing), "
            + "no full stop at \(config.shortStatementWords) words or fewer")
        report.append(reviewer.summary)
        report.append("ai cleanup: \(aiCleanupStatus), model: \(config.llmModel)")
        report.append("config issue: \(Config.loadIssue ?? "none")")
        report.append("log: \(Log.fileURL.path)")
        report.append("—")
        report.append(Log.recentText(150))

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report.joined(separator: "\n"), forType: .string)
        overlay.set(state: .done("Diagnostics copied"))
    }

    /// The heartbeat that reads finished dictations for flaws. See `OutputReview`.
    private func configureReview() {
        reviewer.names = SentenceMender.names(inVocabulary: config.vocabularyPrompt)
        reviewer.writesLog = config.outputReviewLog
        if config.outputReview {
            reviewer.start(everyMinutes: config.outputReviewMinutes)
        } else {
            reviewer.stop()
        }
    }

    @objc private func copyOutputReview() {
        // Read whatever is waiting first, so the report is current.
        reviewer.beat()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reviewer.report, forType: .string)
        overlay.set(state: .done(reviewer.summary))
    }

    @objc private func reloadConfig() {
        apply(Config.load())
        Log.info("config reloaded\(Config.loadIssue.map { " with an error: \($0)" } ?? "")")
    }

    /// Puts a changed config into effect, redoing only what the change touches.
    private func apply(_ changed: Config) {
        let previous = config
        config = changed
        formatter = TextFormatter(config: config)
        llm = LLMFormatter(config: config)
        overlay.isEnabled = config.showOverlay
        if config.vocabularyPrompt != previous.vocabularyPrompt
            || config.outputReview != previous.outputReview
            || config.outputReviewLog != previous.outputReviewLog
            || config.outputReviewMinutes != previous.outputReviewMinutes {
            configureReview()
        }
        if config.llmApiKey != previous.llmApiKey
            || config.llmUseCLISignIn != previous.llmUseCLISignIn {
            CredentialStore.shared.refresh(config: config) { [weak self] in self?.refreshMenu() }
        }
        if config.historyLimit != previous.historyLimit
            || config.persistHistory != previous.persistHistory {
            history = History(limit: config.historyLimit, persists: config.persistHistory)
        }
        if config.hotkey != previous.hotkey
            || config.hotkeyMouseButton != previous.hotkeyMouseButton {
            hotkey?.stop()
            startHotkey()
        }
        if config.modelPath != previous.modelPath, meeting.isBusy {
            // The meeting is being decoded by the engine that is about to be
            // thrown away. The new model can wait until it ends.
            config.modelPath = previous.modelPath
            overlay.set(state: .message("Change the model after the meeting"))
            engine.apply(config)
        } else if config.modelPath != previous.modelPath {
            modelReady = false
            statusLine = "Loading model…"
            engine.shutdown()
            engine = makeEngine()
            loadModel()
        } else {
            engine.apply(config)
            if modelReady, hotkey != nil { statusLine = readyLine }
        }
        refreshMenu()
    }

    // MARK: - Meeting notes

    @objc private func toggleMeetingNotes() {
        if meeting.isRecording {
            stopMeetingNotes()
        } else {
            startMeetingNotes()
        }
    }

    private func startMeetingNotes() {
        guard modelReady else {
            overlay.set(state: .message(statusLine))
            return
        }
        let names = SentenceMender.names(inVocabulary: config.vocabularyPrompt)
        do {
            try meeting.start(
                engine: engine, formatter: formatter,
                mender: config.mendSentences ? { SentenceMender.mend($0, names: names) } : nil,
                captureSystemAudio: config.notesCaptureSystemAudio)
        } catch {
            overlay.set(state: .message(
                (error as? MeetingRecorder.StartError)?.message ?? "Could not start meeting notes"))
            return
        }

        let name = MeetingNotes.fileName(for: meeting.notes.startedAt)
        let file = NotesFile(
            name: (name as NSString).deletingPathExtension,
            folder: config.notesDirectoryURL, fallback: NotesFile.fallbackFolder)
        file.onProblem = { [weak self] problem in
            switch problem {
            case .movedTo: self?.overlay.set(state: .message("Notes folder blocked, saving elsewhere"))
            case .cannotSave: self?.overlay.set(state: .message("Notes cannot be saved"))
            }
        }
        notesFile = file
        // Written from the first moment and after every piece, so a crash or a
        // dead battery costs the last few seconds and not the meeting.
        file.write(meeting.notes.markdown(live: true))
        meeting.onUpdate = { [weak file] notes in file?.write(notes.markdown(live: true)) }
        meeting.onProblemChange = { [weak self] in
            guard let self else { return }
            if let problem = self.meeting.microphoneProblem ?? self.meeting.systemAudioProblem {
                self.overlay.set(state: .message(problem))
            } else {
                self.overlay.set(state: .done("Recording again"))
            }
            self.refreshMenu()
        }

        overlay.set(state: .done(
            meeting.systemAudioProblem == nil ? "Taking notes" : "Notes: microphone only"))
        if capturing == nil { setIcon(.idle) }
        refreshMenu()
    }

    private func stopMeetingNotes() {
        overlay.set(state: .message("Finishing notes…"))
        guard let file = notesFile else { return }
        meeting.stop { [weak self] finished in
            guard let self else { return }
            if self.capturing == nil { self.setIcon(.idle) }

            guard !finished.isEmpty || finished.gapsNote != nil else {
                // Started and stopped with nothing said. No file is better than
                // an empty one. One that says what went wrong is not empty.
                file.discard()
                self.overlay.set(state: .message("Nothing was said"))
                self.refreshMenu()
                return
            }

            file.write(finished.markdown()) { [weak self] saved in
                guard let self else { return }
                self.refreshMenu()
                // `onProblem` has already said why.
                guard let saved else { return }
                self.latestNotesFile = saved
                self.overlay.set(state: finished.gapsNote == nil
                    ? .done("Notes saved") : .message("Notes saved, with something missing"))
                self.refreshMenu()
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            }
            if self.config.notesSummary { self.addSummary(to: finished, in: file) }
        }
        refreshMenu()
    }

    private func addSummary(to finished: MeetingNotes, in file: NotesFile) {
        NotesSummarizer(config: config).summarize(finished) { [weak self] result in
            var notes = finished
            var summary: String?
            switch result {
            case .success(let answer):
                notes.summary = answer.markdown
                notes.title = answer.title
                summary = "# \(answer.title ?? "Meeting notes")\n\n\(answer.markdown)\n"
            case .failure(let failure):
                notes.summaryNote = failure.note
            }
            file.finish(with: notes.markdown(), summary: summary) { [weak self] _ in
                if summary != nil { self?.overlay.set(state: .done("Summary added")) }
            }
        }
    }

    /// The notes folder, with this session's newest notes picked out in it.
    @objc private func openMeetingNotes() {
        if let file = latestNotesFile, FileManager.default.fileExists(atPath: file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
            return
        }
        let folder = config.notesDirectoryURL
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    /// Relaunches in place. Kept as a guaranteed escape hatch in case a future
    /// macOS stops reporting a freshly granted trust change to a live process.
    @objc private func restartApp() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", path]
        // Give this process time to exit so the relaunch is not deduplicated.
        task.environment = ProcessInfo.processInfo.environment
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { try? task.run() }
        NSApp.terminate(nil)
    }

    @objc private func openMicrophoneSettings() {
        let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openKeyboardSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
        NSWorkspace.shared.open(url)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
