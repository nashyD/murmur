import AppKit

/// The first-run window: the three things Murmur needs before it can type for
/// you, each with its state and the one button that fixes it.
///
/// It exists because the alternative is two system permission dialogs landing
/// on top of each other at launch and a menu-bar icon that does nothing until
/// a 1.6 GB file the user was never told about has arrived.
final class SetupWindowController: NSObject, NSWindowDelegate {
    enum ModelState: Equatable {
        case ready
        /// Not on disk. `megabytes` is nil for a path Murmur cannot fetch.
        case missing(megabytes: Int?)
        case downloading(Double)
        case loading
        case failed(String)
    }

    enum MicrophoneState { case granted, undetermined, denied }

    struct State {
        var model: ModelState
        var microphone: MicrophoneState
        var accessibility: Bool
        var hotkeyName: String
        var modelPath: String

        var isComplete: Bool {
            model == .ready && microphone == .granted && accessibility
        }
    }

    var onDownload: (() -> Void)?
    var onCancelDownload: (() -> Void)?
    var onMicrophone: (() -> Void)?
    var onAccessibility: (() -> Void)?
    var onClosed: (() -> Void)?

    private var window: NSWindow?
    private let modelRow = Row(title: "Speech model")
    private let microphoneRow = Row(title: "Microphone")
    private let accessibilityRow = Row(title: "Accessibility")
    private let progress = NSProgressIndicator()
    private let footer = NSTextField(wrappingLabelWithString: "")
    private let doneButton = NSButton(title: "Done", target: nil, action: nil)
    private var modelAction: (() -> Void)?

    var isVisible: Bool { window?.isVisible ?? false }

    func show(_ state: State) {
        if window == nil { build() }
        update(state)
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func update(_ state: State) {
        guard window != nil else { return }

        switch state.model {
        case .ready:
            modelRow.set(done: true, detail: "Loaded from \(Self.abbreviated(state.modelPath)).")
            modelRow.setButton(nil)
            progress.isHidden = true
        case .missing(let megabytes):
            if let megabytes {
                let size = megabytes >= 1000
                    ? String(format: "%.1f GB", Double(megabytes) / 1000)
                    : "\(megabytes) MB"
                modelRow.set(
                    done: false,
                    detail: "Whisper large-v3-turbo, \(size), from Hugging Face. It runs on this "
                        + "Mac; your audio is never uploaded.")
                modelRow.setButton("Download")
                modelAction = { [weak self] in self?.onDownload?() }
            } else {
                modelRow.set(
                    done: false,
                    detail: "Nothing at \(Self.abbreviated(state.modelPath)). Put a ggml whisper "
                        + "model there, or change modelPath in the config.")
                modelRow.setButton(nil)
            }
            progress.isHidden = true
        case .downloading(let fraction):
            modelRow.set(
                done: false,
                detail: String(format: "Downloading… %.0f%%", fraction * 100))
            modelRow.setButton("Cancel")
            modelAction = { [weak self] in self?.onCancelDownload?() }
            progress.isHidden = false
            progress.doubleValue = fraction * 100
        case .loading:
            modelRow.set(done: false, detail: "Loading into memory…")
            modelRow.setButton(nil)
            progress.isHidden = true
        case .failed(let message):
            let ended = message.hasSuffix(".") || message.hasSuffix("!") || message.hasSuffix("?")
            modelRow.set(done: false, problem: true, detail: ended ? message : message + ".")
            modelRow.setButton("Try Again")
            modelAction = { [weak self] in self?.onDownload?() }
            progress.isHidden = true
        }

        switch state.microphone {
        case .granted:
            microphoneRow.set(done: true, detail: "Allowed.")
            microphoneRow.setButton(nil)
        case .undetermined:
            microphoneRow.set(done: false, detail: "Murmur listens only while you hold the key.")
            microphoneRow.setButton("Allow")
        case .denied:
            microphoneRow.set(
                done: false, problem: true,
                detail: "Turned off for Murmur. Switch it on in System Settings.")
            microphoneRow.setButton("Open Settings")
        }

        if state.accessibility {
            accessibilityRow.set(done: true, detail: "Allowed.")
            accessibilityRow.setButton(nil)
        } else {
            accessibilityRow.set(
                done: false,
                detail: "Lets Murmur see the dictation key and paste into the app you are in. "
                    + "Add Murmur in System Settings, then come back.")
            accessibilityRow.setButton("Open Settings")
        }

        footer.stringValue = state.isComplete
            ? "Ready. Hold \(state.hotkeyName), talk, and let go."
            : "Murmur lives in the menu bar. You can reopen this from its menu."
        doneButton.keyEquivalent = state.isComplete ? "\r" : ""
    }

    // MARK: - Building

    private func build() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "Set Up Murmur"
        window.isReleasedWhenClosed = false
        window.delegate = self

        let heading = NSTextField(labelWithString: "Three things before you dictate")
        heading.font = .systemFont(ofSize: 17, weight: .semibold)

        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 100
        progress.isHidden = true
        progress.translatesAutoresizingMaskIntoConstraints = false

        modelRow.button.target = self
        modelRow.button.action = #selector(modelButton)
        microphoneRow.button.target = self
        microphoneRow.button.action = #selector(microphoneButton)
        accessibilityRow.button.target = self
        accessibilityRow.button.action = #selector(accessibilityButton)

        footer.font = .systemFont(ofSize: 12)
        footer.textColor = .secondaryLabelColor
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        doneButton.target = self
        doneButton.action = #selector(done)
        doneButton.bezelStyle = .rounded

        let bottom = NSStackView(views: [footer, doneButton])
        bottom.orientation = .horizontal
        bottom.distribution = .fill
        bottom.alignment = .centerY
        bottom.spacing = 12
        doneButton.setContentHuggingPriority(.required, for: .horizontal)
        doneButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        footer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [
            heading, modelRow.view, progress, separator(),
            microphoneRow.view, separator(), accessibilityRow.view, separator(), bottom,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.setCustomSpacing(18, after: heading)
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 480),
        ])
        for view in stack.arrangedSubviews where view !== heading {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true
        }

        window.contentView = content
        self.window = window
    }

    private func separator() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    /// Draws the window into a PNG. Used to check the layout of every state,
    /// and for the pictures in the README. The window is put on screen far
    /// outside any display first, because text and buttons are drawn by the
    /// window server and a window that was never shown has none of them.
    func renderPNG(_ state: State, dark: Bool = false, to url: URL) -> Bool {
        if window == nil { build() }
        guard let window, let view = window.contentView else { return false }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        update(state)
        view.layoutSubtreeIfNeeded()
        window.setContentSize(view.fittingSize)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let scale: CGFloat = 2
        let size = view.bounds.size
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
            pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)
        else { return false }
        // Set before the context is made: this is what gives it a 2x scale.
        bitmap.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return false }

        var drawn = false
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: size).fill()
            if let layer = view.layer {
                // Layer-backed views keep their pixels in the layer tree.
                layer.render(in: context.cgContext)
                drawn = true
            } else {
                view.displayIgnoringOpacity(view.bounds, in: context)
                drawn = true
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        window.orderOut(nil)
        guard drawn, let data = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }
        return (try? data.write(to: url)) != nil
    }

    @objc private func modelButton() { modelAction?() }
    @objc private func microphoneButton() { onMicrophone?() }
    @objc private func accessibilityButton() { onAccessibility?() }
    @objc private func done() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        onClosed?()
    }

    // MARK: - One line of the checklist

    private final class Row {
        let view: NSStackView
        let button = NSButton(title: "", target: nil, action: nil)
        private let icon = NSImageView()
        private let detail = NSTextField(wrappingLabelWithString: "")

        init(title: String) {
            let titleLabel = NSTextField(labelWithString: title)
            titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)

            detail.font = .systemFont(ofSize: 12)
            detail.textColor = .secondaryLabelColor
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let text = NSStackView(views: [titleLabel, detail])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 3
            // The text column is the one that stretches, which is what puts
            // every row's button on the same trailing edge.
            text.setContentHuggingPriority(.init(1), for: .horizontal)
            detail.setContentHuggingPriority(.init(1), for: .horizontal)

            icon.setContentHuggingPriority(.required, for: .horizontal)
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
            icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

            button.bezelStyle = .rounded
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)

            view = NSStackView(views: [icon, text, button])
            view.orientation = .horizontal
            view.distribution = .fill
            view.alignment = .top
            view.spacing = 12
        }

        func set(done: Bool, problem: Bool = false, detail text: String) {
            let symbol = done
                ? "checkmark.circle.fill"
                : (problem ? "exclamationmark.triangle.fill" : "circle")
            icon.image = NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: done ? "Done" : (problem ? "Needs attention" : "Not done"))
            icon.contentTintColor = done
                ? .systemGreen
                : (problem ? .systemOrange : .tertiaryLabelColor)
            detail.stringValue = text
        }

        func setButton(_ title: String?) {
            button.isHidden = title == nil
            if let title { button.title = title }
        }
    }
}
