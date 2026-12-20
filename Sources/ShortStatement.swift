import ApplicationServices
import Foundation

/// Leaves the full stop off a dictation that is only a few words.
///
/// A name said into a search box, "sounds good" in a chat, two words dropped
/// into the middle of a line: none of these is a sentence in running prose,
/// and the full stop the recognizer and the formatter put on the end reads as
/// a mistake. This takes it back off. Question marks and exclamation marks
/// stay, since those were said on purpose.
enum ShortStatement {
    /// The kind of field the text is going into.
    enum Field: Equatable {
        /// One line: a search box, an address bar, a form field.
        case singleLine
        case multiLine
        /// The app would not say.
        case unknown
    }

    /// - Parameters:
    ///   - wordLimit: a single sentence of this many words or fewer loses its
    ///     full stop. Zero keeps every full stop.
    ///   - field: asked for only when the text is longer than the limit. A
    ///     single sentence going into a one-line field loses its full stop at
    ///     any length.
    static func withoutClosingStop(
        _ text: String, wordLimit: Int, field: @autoclosure () -> Field = .unknown
    ) -> String {
        guard wordLimit > 0 else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("."), !trimmed.hasSuffix(".."), !trimmed.contains("\n")
        else { return text }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let last = tokens.last, !isAbbreviation(last) else { return text }

        // More than one sentence is prose, and prose keeps its punctuation.
        for token in tokens.dropLast() {
            guard let mark = token.last else { continue }
            if "?!…".contains(mark) { return text }
            if mark == ".", !isAbbreviation(token) { return text }
        }

        let words = tokens.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }.count
        guard words > 0 else { return text }
        guard words <= wordLimit || field() == .singleLine else { return text }
        return String(trimmed.dropLast())
    }

    /// "p.m.", "U.S.", "etc.": the dot belongs to the word.
    private static func isAbbreviation(_ token: String) -> Bool {
        guard token.hasSuffix(".") else { return false }
        let body = token.dropLast().lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'()[]\u{201C}\u{201D}\u{2018}\u{2019}"))
        if abbreviations.contains(body) { return true }
        // Letters in ones and twos with dots between: "p.m", "u.s", "e.g", "ph.d".
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1
            && parts.allSatisfy { (1...2).contains($0.count) && $0.allSatisfy(\.isLetter) }
    }

    private static let abbreviations: Set<String> = [
        "etc", "inc", "ltd", "co", "corp", "llc", "jr", "sr", "st", "ave", "blvd", "rd",
        "vs", "no", "mr", "mrs", "ms", "dr", "prof", "approx", "dept", "est",
    ]

    /// Asks the focused field what kind it is. An app that is busy or will not
    /// answer gives `.unknown`, and the word limit alone decides.
    static func focusedField() -> Field {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)

        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
            let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return .unknown }
        let element = focused as! AXUIElement

        func string(_ attribute: String) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
            else { return nil }
            return value as? String
        }

        let role = string(kAXRoleAttribute as String)
        let subrole = string(kAXSubroleAttribute as String)
        let field = kind(role: role, subrole: subrole)
        Log.debug("short statement: field role \(role ?? "none"), subrole \(subrole ?? "none")")
        return field
    }

    static func kind(role: String?, subrole: String?) -> Field {
        if subrole == (kAXSearchFieldSubrole as String) { return .singleLine }
        switch role {
        case (kAXTextFieldRole as String)?, (kAXComboBoxRole as String)?:
            return .singleLine
        case (kAXTextAreaRole as String)?:
            return .multiLine
        default:
            return .unknown
        }
    }
}
