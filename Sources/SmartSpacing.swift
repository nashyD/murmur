import AppKit
import ApplicationServices
import Foundation

/// Decides whether a dictation needs a space in front of it.
///
/// Two dictations one after the other land in the same field with nothing
/// between them: "to improve the output.The output of this". The text being
/// pasted cannot know what it follows, so this looks.
///
/// It asks the focused field for the character before the insertion point.
/// Many apps answer. Where one will not, there is a second way to know: if
/// Murmur's own last paste went into this app and no key or mouse button has
/// been pressed since, the insertion point is still sitting right after it.
enum SmartSpacing {
    /// What sits just before the insertion point.
    enum Preceding: Equatable {
        /// The field is empty, or the insertion point is at its start.
        case nothing
        case character(Character)
        /// The app would not say.
        case unknown
    }

    // MARK: - The rule

    /// - Parameter continuesLastPaste: nothing has been typed or clicked since
    ///   Murmur last pasted into this same app, and that paste ended on text.
    static func needsLeadingSpace(
        before text: String, preceding: Preceding, continuesLastPaste: Bool
    ) -> Bool {
        guard let first = text.first, !first.isWhitespace, !attachesBackward.contains(first)
        else { return false }

        switch preceding {
        case .nothing:
            return false
        case .character(let character):
            return !character.isWhitespace && !attachesForward.contains(character)
        case .unknown:
            return continuesLastPaste
        }
    }

    /// Marks that sit against the word before them.
    private static let attachesBackward: Set<Character> = [
        ".", ",", ";", ":", "!", "?", ")", "]", "}", "%", "\u{2019}", "\u{201D}",
    ]
    /// Marks the next word sits against.
    private static let attachesForward: Set<Character> = [
        "(", "[", "{", "<", "\"", "'", "\u{201C}", "\u{2018}", "/", "\\", "@", "#", "$", "_", "-",
    ]

    // MARK: - Looking

    private struct LastPaste {
        var at: Date
        var processIdentifier: pid_t?
        var endedOnText: Bool
    }

    private static var lastPaste: LastPaste?

    /// The text as it should be pasted: itself, or itself after a space.
    static func prepared(_ text: String) -> String {
        let preceding = characterBeforeInsertionPoint()
        let continues = preceding == .unknown && continuesLastPaste()
        guard needsLeadingSpace(before: text, preceding: preceding, continuesLastPaste: continues)
        else { return text }
        Log.debug(continues
            ? "spacing: added a space, this follows the last dictation"
            : "spacing: added a space, the field had text before the insertion point")
        return " " + text
    }

    /// Call once the paste keystroke has been sent.
    static func recordPaste(of text: String) {
        lastPaste = LastPaste(
            at: Date(),
            processIdentifier: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            endedOnText: text.last.map { !$0.isWhitespace } ?? false)
    }

    /// True when the insertion point has to be where the last paste left it.
    ///
    /// The system keeps the time of the last key press and the last click
    /// without anyone having to listen for them, so this reads two clocks and
    /// never sees what was typed. The dictation key itself does not count: a
    /// modifier or a side mouse button is neither a key press nor a click.
    private static func continuesLastPaste() -> Bool {
        guard let last = lastPaste, last.endedOnText,
              let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              frontmost == last.processIdentifier else { return false }

        let sincePaste = Date().timeIntervalSince(last.at)
        guard sincePaste < 600 else { return false }

        func since(_ type: CGEventType) -> TimeInterval {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
        }
        // The paste was itself a key press, a moment before `last.at`.
        let typed = since(.keyDown) < sincePaste - 0.3
        let clicked = since(.leftMouseDown) < sincePaste || since(.rightMouseDown) < sincePaste
        return !typed && !clicked
    }

    private static func characterBeforeInsertionPoint() -> Preceding {
        let system = AXUIElementCreateSystemWide()
        // An app that is busy must not hold up a paste.
        AXUIElementSetMessagingTimeout(system, 0.15)

        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
            let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return .unknown }
        let element = focused as! AXUIElement

        var selection: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &selection) == .success,
            let selection, CFGetTypeID(selection) == AXValueGetTypeID()
        else { return .unknown }

        var range = CFRange()
        guard AXValueGetValue(selection as! AXValue, .cfRange, &range), range.location >= 0
        else { return .unknown }
        guard range.location > 0 else { return .nothing }

        var before = CFRange(location: range.location - 1, length: 1)
        if let parameter = AXValueCreate(.cfRange, &before) {
            var string: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &string)
                == .success, let character = (string as? String)?.last {
                return .character(character)
            }
        }

        // Some fields give their whole value and nothing finer.
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let whole = value as? NSString, whole.length >= range.location,
              let character = whole.substring(with: NSRange(location: range.location - 1, length: 1)).last
        else { return .unknown }
        return .character(character)
    }
}
