import AppKit
import SwiftUI

/// What the settings window shows and changes.
///
/// It edits a copy of the config and hands each change to the app, which saves
/// it and puts it into effect. Nothing here needs an OK button, or a restart.
///
/// The window has five things in it. Everything else the config file can hold
/// is something Murmur decides for itself, and a new option has to earn its
/// place here by being one that people go looking for.
final class SettingsModel: ObservableObject {
    /// A name or term to spell right, with whatever Murmur writes in its place.
    ///
    /// The config keeps these apart: `vocabularyPrompt` is what whisper is told
    /// to listen for and `vocabulary` is what gets replaced afterwards. Nobody
    /// should have to know that, so here they are one list.
    struct Word: Identifiable, Equatable {
        let id = UUID()
        var text: String
        /// Wrong spellings to replace with `text`.
        var heard: [String] = []
        /// In `vocabularyPrompt`, and not only on the right of a replacement.
        var isListenedFor = true
    }

    @Published var config: Config { didSet { if config != oldValue { changed() } } }
    @Published var words: [Word] { didSet { if words != oldValue { storeWords() } } }
    /// Typed in the box and not yet added.
    @Published var newWord = ""
    /// Why the config file could not be read, or nil. Nothing can be saved until
    /// it is fixed, since saving would write over what the user typed there.
    @Published var problem: String?
    @Published var globeKeyIsTaken = false
    /// Where the Anthropic key in use comes from, or nil when there is none.
    @Published var keySource: String?
    @Published var hasSavedKey = false
    /// The switch was turned on and there is no key yet.
    @Published var isAskingForKey = false

    /// A change made in the window, a moment after the last keystroke.
    var onChange: ((Config) -> Void)?
    var onSaveKey: ((String) -> Bool)?
    var onRemoveKey: (() -> Void)?
    var onOpenConfig: (() -> Void)?
    var onReload: (() -> Void)?
    var onKeyboardSettings: (() -> Void)?

    private var pending: DispatchWorkItem?
    private var isSyncing = false

    init(config: Config) {
        self.config = config
        words = Self.words(in: config)
    }

    /// The app changed something itself, or the file was edited by hand.
    func sync(_ config: Config) {
        guard pending == nil, config != self.config else { return }
        isSyncing = true
        if config.vocabulary != self.config.vocabulary
            || config.vocabularyPrompt != self.config.vocabularyPrompt {
            words = Self.words(in: config)
        }
        self.config = config
        isSyncing = false
    }

    /// Puts a change still waiting for its moment into effect now.
    func flush() {
        addNewWord()
        guard let pending else { return }
        pending.perform()
        pending.cancel()
    }

    private func changed() {
        guard !isSyncing else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pending != nil else { return }
            self.pending = nil
            self.onChange?(self.config)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    // MARK: Words

    static func words(in config: Config) -> [Word] {
        var words = terms(in: config.vocabularyPrompt).map { Word(text: $0) }
        for (heard, wanted) in config.vocabulary.sorted(by: { $0.key < $1.key }) {
            if let index = words.firstIndex(where: { $0.text == wanted }) {
                words[index].heard.append(heard)
            } else {
                words.append(Word(text: wanted, heard: [heard], isListenedFor: false))
            }
        }
        return words
    }

    private static func terms(in prompt: String) -> [String] {
        var text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        // The full stop that ends the list belongs to no word in it.
        if text.hasSuffix(".") { text.removeLast() }
        return text.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func storeWords() {
        guard !isSyncing else { return }
        var changed = config
        var listened: [String] = []
        var replaced: [String: String] = [:]
        for word in words {
            let text = word.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            if word.isListenedFor { listened.append(text) }
            for heard in word.heard {
                let heard = heard.trimmingCharacters(in: .whitespaces)
                if !heard.isEmpty { replaced[heard] = text }
            }
        }
        // Written only when the words differ, so a list somebody laid out by
        // hand keeps its layout.
        if listened != Self.terms(in: config.vocabularyPrompt) {
            changed.vocabularyPrompt = listened.isEmpty ? "" : listened.joined(separator: ", ") + "."
        }
        changed.vocabulary = replaced
        config = changed
    }

    func addNewWord() {
        let typed = newWord.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        newWord = ""
        guard !typed.isEmpty else { return }
        var words = words
        for text in typed {
            if let index = words.firstIndex(where: {
                $0.text.caseInsensitiveCompare(text) == .orderedSame
            }) {
                words[index].text = text
                words[index].isListenedFor = true
            } else {
                words.append(Word(text: text))
            }
        }
        self.words = words
    }

    // MARK: Claude

    /// One switch for both things Claude does. It is on only when something is
    /// really being sent, so without a key it shows as off.
    var usesClaude: Bool {
        get { isAskingForKey || (keySource != nil && (config.llmFormatting || config.notesSummary)) }
        set {
            isAskingForKey = newValue && keySource == nil
            var changed = config
            changed.llmFormatting = newValue
            changed.notesSummary = newValue
            config = changed
        }
    }

    // MARK: Dictation key

    enum Key: Hashable {
        case keyboard(HotkeyChoice)
        case mouse
        /// The next side button pressed becomes the key.
        case newMouse
    }

    var key: Key {
        get {
            guard config.hotkey == .mouse else { return .keyboard(config.hotkey) }
            return config.isWaitingForMouseButton ? .newMouse : .mouse
        }
        set {
            var changed = config
            switch newValue {
            case .keyboard(let choice): changed.hotkey = choice
            case .mouse: changed.hotkey = .mouse
            case .newMouse:
                changed.hotkey = .mouse
                changed.hotkeyMouseButton = 0
            }
            config = changed
        }
    }
}

// MARK: - Window

final class SettingsWindowController: NSObject, NSWindowDelegate {
    let model: SettingsModel
    private var window: NSWindow?

    init(config: Config) { model = SettingsModel(config: config) }

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if window == nil { build() }
        NSApp.activate(ignoringOtherApps: true)
        if !isVisible { window?.center() }
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let host = NSHostingController(rootView: SettingsPage(model: model))
        host.sizingOptions = [.preferredContentSize]
        // The sky runs up behind the title bar.
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        let window = NSWindow(contentViewController: host)
        window.title = "Murmur Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        // A field still being edited gives up its text when it loses focus.
        window?.makeFirstResponder(nil)
        model.flush()
        model.isAskingForKey = false
    }
}

private struct SettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            TalkHeader(model: model).disabled(model.problem != nil)
            VStack(spacing: 12) {
                if let problem = model.problem { mistake(problem) }
                Group {
                    WordsCard(model: model)
                    Card {
                        SwitchRow("Sounds", isOn: $model.config.soundFeedback)
                        Divider()
                        notesFolder
                    }
                    ClaudeCard(model: model)
                }
                .disabled(model.problem != nil)
            }
            .padding(20)
        }
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func mistake(_ problem: String) -> some View {
        Card {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("The settings file has a mistake in it").fontWeight(.medium)
                    Note("\(problem) Settings can be changed again once it is fixed.")
                }
                Button("Open File") { model.onOpenConfig?() }
                Button("Try Again") { model.onReload?() }
            }
        }
    }

    private var notesFolder: some View {
        HStack(spacing: 10) {
            Text("Meeting notes")
            Spacer(minLength: 16)
            Text(model.config.notesDirectoryURL.pathComponents.suffix(2).joined(separator: " › "))
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help((model.config.notesDirectory as NSString).abbreviatingWithTildeInPath)
            Button("Change…", action: chooseFolder)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Notes Here"
        panel.directoryURL = model.config.notesDirectoryURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.config.notesDirectory = (url.path as NSString).abbreviatingWithTildeInPath
    }
}

// MARK: - Parts

private struct Card<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content() }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045)))
    }
}

private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SwitchRow: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch).controlSize(.small)
    }
}

// MARK: - Which key, and how

/// The instructions, with the two words that can be changed as pop-up menus.
private struct TalkHeader: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            PillDemo()
                .frame(width: Pill.canvas.width, height: Pill.canvas.height)
                .frame(height: 78)
                .accessibilityHidden(true)
            HStack(spacing: 8) {
                Picker("How to use the key", selection: $model.config.hotkeyMode) {
                    Text("Hold").tag(HotkeyMode.hold)
                    Text("Press").tag(HotkeyMode.toggle)
                    if model.config.hotkeyMode == .hybrid {
                        Text("Hold or press").tag(HotkeyMode.hybrid)
                    }
                }
                Picker("Dictation key", selection: $model.key) {
                    Text("Right Option").tag(SettingsModel.Key.keyboard(.rightOption))
                    Text("Right Command").tag(SettingsModel.Key.keyboard(.rightCommand))
                    Text("Globe (fn)").tag(SettingsModel.Key.keyboard(.fn))
                    if model.key == .mouse {
                        Text("Mouse button \(model.config.hotkeyMouseButton + 1)")
                            .tag(SettingsModel.Key.mouse)
                        Text("Another mouse button…").tag(SettingsModel.Key.newMouse)
                    } else {
                        Text("A mouse button…").tag(SettingsModel.Key.newMouse)
                    }
                }
                Text("and talk").font(.system(size: 20, weight: .semibold))
            }
            .labelsHidden().pickerStyle(.menu).controlSize(.large).fixedSize()
            hint.padding(.top, 10)
        }
        .foregroundStyle(.white)
        .padding(.top, 30).padding(.bottom, 20)
        .frame(maxWidth: .infinity)
        .background(Dusk())
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var hint: some View {
        if model.config.isWaitingForMouseButton {
            Text("Now press the mouse button you want.").fontWeight(.semibold)
        } else if model.config.hotkey == .fn, model.globeKeyIsTaken {
            HStack(spacing: 8) {
                Text("macOS uses this key too.")
                Button("Set It to Do Nothing…") { model.onKeyboardSettings?() }
            }
        } else {
            Text(ending).foregroundStyle(.white.opacity(0.85))
        }
    }

    private var ending: String {
        switch model.config.hotkeyMode {
        case .hold: return "Let go, and it’s typed for you."
        case .toggle: return "Press again, and it’s typed for you."
        case .hybrid: return "Let go or press again, and it’s typed for you."
        }
    }
}

/// The evening sky from the app icon.
private struct Dusk: View {
    var body: some View {
        LinearGradient(stops: [
            .init(color: Color(red: 0.10, green: 0.10, blue: 0.24), location: 0),
            .init(color: Color(red: 0.31, green: 0.17, blue: 0.40), location: 0.42),
            .init(color: Color(red: 0.62, green: 0.24, blue: 0.38), location: 0.76),
            .init(color: Color(red: 0.84, green: 0.38, blue: 0.33), location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }
}

/// The pill itself, talking to nobody.
private struct PillDemo: NSViewRepresentable {
    func makeNSView(context: Context) -> PillView {
        let view = PillView(frame: NSRect(origin: .zero, size: Pill.canvas))
        view.demo()
        return view
    }

    func updateNSView(_ view: PillView, context: Context) {}

    static func dismantleNSView(_ view: PillView, coordinator: ()) { view.stop() }
}

// MARK: - Words

private struct WordsCard: View {
    @ObservedObject var model: SettingsModel
    @State private var height: CGFloat = 0

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 3) {
                Text("Spell these right")
                if !model.words.isEmpty { Note("Still misspelled? Click the word.") }
            }
            HStack(spacing: 8) {
                TextField("Add a name or word", text: $model.newWord)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(model.addNewWord)
                Button("Add", action: model.addNewWord)
                    .disabled(model.newWord.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !model.words.isEmpty {
                ScrollView(.vertical) {
                    Flow(spacing: 6) {
                        ForEach($model.words) { $word in
                            Chip(word: $word) { model.words.removeAll { $0.id == word.id } }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
                }
                // Grows with the list, then scrolls. Half a row shows that there is more.
                .frame(height: min(max(height, 24), 189))
            }
        }
    }
}

private struct Chip: View {
    @Binding var word: SettingsModel.Word
    let remove: () -> Void
    @State private var isOpen = false

    var body: some View {
        HStack(spacing: 5) {
            Button { isOpen = true } label: {
                Text(word.text.isEmpty ? " " : word.text).lineLimit(1)
            }
            .accessibilityHint("Shows how Murmur gets it wrong")
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 18).contentShape(Rectangle())
            }
            .accessibilityLabel("Remove \(word.text)")
        }
        .buttonStyle(.plain)
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(isOpen ? 0.16 : 0.08)))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            WordEditor(word: $word).onDisappear {
                if word.text.trimmingCharacters(in: .whitespaces).isEmpty { remove() }
            }
        }
    }
}

struct WordEditor: View {
    @Binding var word: SettingsModel.Word
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("When Murmur writes")
            TextField("", text: Binding(
                get: { word.heard.joined(separator: ", ") },
                set: { typed in
                    word.heard = typed.isEmpty ? [] : typed.components(separatedBy: ",")
                        .map { String($0.drop(while: \.isWhitespace)) }
                }),
                prompt: Text("the wrong spelling"))
            Text("change it to")
            TextField("", text: $word.text, prompt: Text("the right spelling"))
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .textFieldStyle(.roundedBorder).labelsHidden()
        .padding(16).frame(width: 260)
    }
}

/// Lays its views out like words on a page.
private struct Flow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        for (view, point) in zip(subviews, arrange(subviews, width: bounds.width).points) {
            view.place(
                at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                proposal: ProposedViewSize(width: bounds.width, height: nil))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += row + spacing
                row = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        // All of the width on offer. Asking for only what the widest row needs
        // leaves the last word in it a rounding error short of room.
        return (points, CGSize(width: width.isFinite ? width : widest, height: y + row))
    }
}

// MARK: - Claude

private struct ClaudeCard: View {
    @ObservedObject var model: SettingsModel
    @State private var key = ""
    @State private var keyFailed = false

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 3) {
                SwitchRow("Claude fixes grammar and sums up meetings", isOn: $model.usesClaude)
                Note("Only text is sent. Your voice never leaves this Mac.")
            }
            if model.isAskingForKey, model.keySource == nil {
                HStack(spacing: 8) {
                    SecureField("API key", text: $key, prompt: Text("Paste your Anthropic API key"))
                        .textFieldStyle(.roundedBorder).labelsHidden()
                        .onSubmit(save)
                    Button("Save", action: save)
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if keyFailed {
                    Text("The key could not be saved to your Keychain.")
                        .font(.callout).foregroundStyle(.red)
                }
                Link("Get a key", destination: URL(string: "https://platform.claude.com/settings/keys")!)
                    .font(.callout)
            } else if model.usesClaude, let source = model.keySource {
                HStack {
                    Note(source)
                    Spacer()
                    if model.hasSavedKey { Button("Remove API Key") { model.onRemoveKey?() } }
                }
            }
        }
    }

    private func save() {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        keyFailed = !(model.onSaveKey?(typed) ?? false)
        if !keyFailed { key = "" }
    }
}

// MARK: - Pictures

extension SettingsWindowController {
    /// Draws the window to a PNG, for checking the layout.
    func renderPNG(to url: URL, dark: Bool) -> Bool {
        if window == nil { build() }
        guard let window else { return false }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        defer { window.orderOut(nil) }
        guard let frame = window.contentView?.superview,
              let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)
        else { return false }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        print("wrote \(url.lastPathComponent) \(Int(frame.bounds.width))x\(Int(frame.bounds.height))")
        return (try? bitmap.representation(using: .png, properties: [:])?.write(to: url)) != nil
    }
}
