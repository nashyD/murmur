import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Puts text into whatever app currently has focus.
///
/// Pasting is used rather than synthesizing keystrokes: it is instant regardless
/// of length and it survives apps that drop rapid synthetic key events. The
/// clipboard is restored afterwards so dictating never costs the user whatever
/// they had copied.
enum TextInjector {

    private static let virtualKeyV: CGKeyCode = 9

    enum Outcome {
        case pasted
        /// A password field or another secure-input client has the keyboard.
        /// Synthetic events are discarded there, so the text was left on the
        /// clipboard rather than silently dropped.
        case blockedBySecureInput
        case failed(String)
    }

    /// How long the target app is given to read the pasteboard before the user's
    /// own clipboard goes back.
    ///
    /// The old value was 0.25 s, which is fine for AppKit but not for Electron:
    /// Slack and VS Code both read the pasteboard a few hundred milliseconds
    /// after the keystroke, and a restore that landed first pasted whatever the
    /// user had copied earlier instead of what they had just said.
    private static let restoreDelay: TimeInterval = 0.7

    /// How long to wait for physically-held modifiers to clear before
    /// synthesizing the paste. A key still down when Command-V is posted turns
    /// it into Command-Option-V, which is a different command in most editors.
    private static let modifierSettleTimeout: TimeInterval = 0.35

    /// - Parameter smartSpacing: put a space in front when the text follows
    ///   other text directly. See `SmartSpacing`.
    @discardableResult
    static func insert(
        _ text: String, preserveClipboard: Bool = true, smartSpacing: Bool = false
    ) -> Outcome {
        guard !text.isEmpty else { return .failed("Nothing to insert") }

        if IsSecureEventInputEnabled() {
            // Leave the transcript on the clipboard: the user can paste it
            // themselves once they are out of the secure field.
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            Log.warn("secure input is active; left the transcript on the clipboard")
            return .blockedBySecureInput
        }

        let text = smartSpacing ? SmartSpacing.prepared(text) : text
        let pasteboard = NSPasteboard.general
        let snapshot = preserveClipboard ? capture(pasteboard) : nil

        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            // Pasting now would put the user's *previous* clipboard into their
            // document, which is worse than doing nothing.
            Log.error("could not write the transcript to the pasteboard")
            if let snapshot { restore(snapshot, to: pasteboard) }
            return .failed("Clipboard is unavailable")
        }
        let ourChangeCount = pasteboard.changeCount

        waitForModifiersToClear()
        paste()
        SmartSpacing.recordPaste(of: text)

        guard let snapshot else { return .pasted }

        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            // Only put the old clipboard back if ours is still the current
            // contents. Something else copying in the meantime (the user, or a
            // clipboard manager) owns the pasteboard now.
            guard pasteboard.changeCount == ourChangeCount else {
                Log.debug("clipboard changed after pasting; left it alone")
                return
            }
            restore(snapshot, to: pasteboard)
        }
        return .pasted
    }

    // MARK: - Clipboard preservation

    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private static func capture(_ pasteboard: NSPasteboard) -> PasteboardSnapshot {
        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var entry: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { entry[type] = data }
            }
            if !entry.isEmpty { captured.append(entry) }
        }
        return PasteboardSnapshot(items: captured)
    }

    private static func restore(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }

        let restored: [NSPasteboardItem] = snapshot.items.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(restored)
    }

    // MARK: - Synthetic paste

    /// Spins until the hotkey the user was holding is physically up.
    ///
    /// In hold mode the release event is what triggers the transcription, so the
    /// key is already up by the time this runs. In toggle mode it is not, and a
    /// held Option or Command turns the paste into a different shortcut.
    private static func waitForModifiersToClear() {
        let interesting: UInt64 = UInt64(
            CGEventFlags.maskAlternate.rawValue
                | CGEventFlags.maskControl.rawValue
                | CGEventFlags.maskShift.rawValue
                | CGEventFlags.maskCommand.rawValue
                | CGEventFlags.maskSecondaryFn.rawValue)

        let deadline = Date().addingTimeInterval(modifierSettleTimeout)
        while Date() < deadline {
            let held = CGEventSource.flagsState(.combinedSessionState).rawValue & interesting
            if held == 0 { return }
            // Short enough to be imperceptible, long enough not to spin a core.
            Thread.sleep(forTimeInterval: 0.01)
        }
        Log.debug("modifiers were still held at paste time; pasting anyway")
    }

    private static func paste() {
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return }

        // Suppress local keyboard state so a physically-held modifier (the Fn
        // key the user just released, for example) cannot contaminate the paste.
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval)

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKeyV, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKeyV, keyDown: false)

        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand

        keyDown?.post(tap: .cgAnnotatedSessionEventTap)
        keyUp?.post(tap: .cgAnnotatedSessionEventTap)
    }
}
