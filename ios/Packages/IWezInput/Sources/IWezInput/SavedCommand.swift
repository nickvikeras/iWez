import Foundation

/// A saved command (§7.11): text you define, with `{placeholders}` the app asks for, sent to the
/// pane you are viewing as a paste followed by Enter. The app never interprets the text.
public struct SavedCommand: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var template: String

    public init(id: UUID = UUID(), name: String, template: String) {
        self.id = id
        self.name = name
        self.template = template
    }
}

/// A saved command's template (§7.11), parsed once:
/// - `{name}` is a placeholder when `name` is an identifier (`[A-Za-z_][A-Za-z0-9_]*`) and the
///   `{` does not follow a `$` (RUN-36).
/// - `{{name}}` is the literal text `{name}`.
/// - Every other brace is literal, so shell and awk text such as `${HOME}`, `awk '{print $1}'`
///   or `{a,b}` is sent as written.
///
/// Rendering puts each value in verbatim: a value's braces are never parsed again.
public struct SavedCommandTemplate: Sendable, Hashable {
    enum Segment: Sendable, Hashable {
        case literal(String)
        case placeholder(String)
    }

    let segments: [Segment]

    /// The placeholder names, each once, in order of first appearance: what the app asks for.
    public let placeholders: [String]

    public init(_ template: String) {
        let characters = Array(template)
        var segments: [Segment] = []
        var literal = ""
        var index = 0
        while index < characters.count {
            if case let (name, end)? = Self.braced(characters, at: index, braces: 2) {
                literal += "{" + name + "}"
                index = end
            } else if index == 0 || characters[index - 1] != "$",
                      case let (name, end)? = Self.braced(characters, at: index, braces: 1) {
                if !literal.isEmpty { segments.append(.literal(literal)) }
                literal = ""
                segments.append(.placeholder(name))
                index = end
            } else {
                literal.append(characters[index])
                index += 1
            }
        }
        if !literal.isEmpty { segments.append(.literal(literal)) }
        self.segments = segments

        var seen: Set<String> = []
        placeholders = segments.compactMap { segment in
            guard case let .placeholder(name) = segment, seen.insert(name).inserted else { return nil }
            return name
        }
    }

    /// An identifier between `braces` opening and `braces` closing braces starting at `start`: the
    /// identifier and the index after the last closing brace; nil when the text there is not one.
    private static func braced(_ characters: [Character], at start: Int, braces: Int) -> (String, Int)? {
        let nameStart = start + braces
        guard nameStart < characters.count, characters[start..<nameStart].allSatisfy({ $0 == "{" }),
              isIdentifierHead(characters[nameStart])
        else { return nil }
        var nameEnd = nameStart + 1
        while nameEnd < characters.count, isIdentifierTail(characters[nameEnd]) {
            nameEnd += 1
        }
        let end = nameEnd + braces
        guard end <= characters.count, characters[nameEnd..<end].allSatisfy({ $0 == "}" }) else { return nil }
        return (String(characters[nameStart..<nameEnd]), end)
    }

    private static func isIdentifierHead(_ character: Character) -> Bool {
        character == "_" || character.isASCII && character.isLetter
    }

    private static func isIdentifierTail(_ character: Character) -> Bool {
        isIdentifierHead(character) || character.isASCII && character.isNumber
    }

    /// The text to send, with each placeholder replaced by its value; a placeholder with no value
    /// (or an empty one) renders as empty.
    public func render(values: [String: String]) -> String {
        var text = ""
        for segment in segments {
            switch segment {
            case let .literal(literal):
                text += literal
            case let .placeholder(name):
                text += values[name] ?? ""
            }
        }
        return text
    }
}
