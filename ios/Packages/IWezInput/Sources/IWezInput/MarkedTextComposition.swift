import Foundation

/// The key-input view's only local text (§6.6, §10.5 "dictation at the cursor"): marked text,
/// meaning dictation's interim results and multi-stage input such as CJK composition. Marked text
/// is never sent; only committed text leaves, once, through the §6.6 soft-keyboard mapping
/// (`SoftKeyboardMapper`). Offsets and ranges are in UTF-16 code units, the unit of `UITextInput`.
public struct MarkedTextComposition: Sendable, Hashable {
    /// The marked text; nil while nothing is marked (never empty).
    public private(set) var markedText: String?
    /// The selection within the marked text; empty at 0 while nothing is marked.
    public private(set) var selectedRange = NSRange(location: 0, length: 0)

    public init() {}

    /// The local document's length: the marked text's, or 0.
    public var length: Int { markedText?.utf16.count ?? 0 }

    /// `setMarkedText(_:selectedRange:)`: replaces the marked text and sends nothing. Nil or empty
    /// text ends the marking without committing anything.
    public mutating func setMarkedText(_ text: String?, selectedRange: NSRange) {
        guard let text, !text.isEmpty else {
            discard()
            return
        }
        markedText = text
        self.selectedRange = Self.clamp(selectedRange, to: text.utf16.count)
    }

    /// `unmarkText()`: returns the marked text to commit; nil when nothing is marked.
    public mutating func unmarkText() -> String? {
        defer { discard() }
        return markedText
    }

    /// `insertText(_:)`: the text replaces any marked text, and all of it is committed.
    public mutating func insertText(_ text: String) -> String {
        discard()
        return text
    }

    /// `replace(_:withText:)`: inside marked text the result stays marked and nothing is
    /// committed (nil); with nothing marked the document is empty, so the text is committed as if
    /// inserted (nil when empty).
    public mutating func replace(_ range: NSRange, with text: String) -> String? {
        guard let markedText else { return text.isEmpty ? nil : text }
        let marked = markedText as NSString
        let target = Self.clamp(range, to: marked.length)
        let replaced = marked.replacingCharacters(in: target, with: text)
        setMarkedText(replaced, selectedRange: NSRange(location: target.location + text.utf16.count, length: 0))
        return nil
    }

    /// `deleteBackward()`: with marked text, deletes the selection or the character before the
    /// caret locally and returns true; with nothing marked returns false, so the key goes to the
    /// pane as Backspace.
    public mutating func deleteBackward() -> Bool {
        guard let markedText else { return false }
        let marked = markedText as NSString
        var target = selectedRange
        if target.length == 0 {
            guard target.location > 0 else { return true }
            target = marked.rangeOfComposedCharacterSequence(at: target.location - 1)
        }
        let remaining = marked.replacingCharacters(in: target, with: "")
        setMarkedText(remaining, selectedRange: NSRange(location: target.location, length: 0))
        return true
    }

    /// `selectedTextRange`'s setter: moves the selection within the marked text.
    public mutating func select(_ range: NSRange) {
        selectedRange = Self.clamp(range, to: length)
    }

    /// Drops the marked text without committing it.
    public mutating func discard() {
        markedText = nil
        selectedRange = NSRange(location: 0, length: 0)
    }

    static func clamp(_ range: NSRange, to length: Int) -> NSRange {
        guard range.location != NSNotFound else { return NSRange(location: length, length: 0) }
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }
}
