import Foundation

/// When a paste asks first (§6.6): longer than 5 lines or 2 KB. Composer sends are not pastes and
/// are never checked.
public enum PasteGuard {
    public static let maximumLines = 5
    public static let maximumBytes = 2048

    /// Lines are counted as the terminal shows them (``lineCount(_:)``).
    public static func needsConfirmation(_ text: String) -> Bool {
        text.utf8.count > maximumBytes || lineCount(text) > maximumLines
    }

    /// Lines as the terminal shows them: a final line break does not start a line.
    public static func lineCount(_ text: String) -> Int {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        if text.last?.isNewline == true { lines -= 1 }
        return lines
    }
}
