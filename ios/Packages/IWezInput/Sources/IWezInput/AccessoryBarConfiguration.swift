import Foundation
import IWezModel

/// What an accessory bar key does (§7.5).
public enum AccessoryKeyAction: Sendable, Hashable {
    /// Sends this input, with the latched modifiers added to a key.
    case send(InputItem)
    /// Taps a latched modifier (one-shot, double-tap to lock).
    case modifier(LatchModifier)
    /// Opens the composer (§6.6).
    case composer
    /// The D-pad key: a drag sends arrow repeats, a swipe one arrow, a tap nothing (`DPadTracker`).
    case dPad
    /// The paste key: shows the system edit menu at the key, whose Paste pastes as Cmd+V does
    /// (§6.6), without iOS asking for permission.
    case paste

    /// The input a tap sends, given the latch's consumed modifiers: `ctrl` latched plus `←` sends
    /// Control+Left; a character key is formed as the soft keyboard forms it (`ctrl` plus `-`
    /// sends Control+`-`). Modifier, composer, D-pad and paste keys send nothing on a tap.
    public func items(adding modifiers: TerminalKeyModifiers) -> [InputItem] {
        guard case let .send(item) = self else { return [] }
        guard case let .key(key, keyModifiers) = item else { return [item] }
        let combined = keyModifiers.union(modifiers)
        if case let .character(text) = key {
            return SoftKeyboardMapper.items(forInsertText: text, modifiers: combined)
        }
        return [.key(key, combined)]
    }
}

/// A key the accessory bar can hold (§7.5). Settings offers every case, in this order.
public enum AccessoryBarKey: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case escape
    case control, option, shift
    case tab, shiftTab
    case left, down, up, right
    case dPad
    case enter, shiftEnter
    case space, backspace
    case pipe, tilde, slash, hyphen
    case underscore, backslash, ampersand, backtick
    case colon, semicolon, singleQuote, doubleQuote
    case asterisk, dollar, lessThan, greaterThan, equals, plus, hash, exclamation, question, at, percent, caret
    case leftParenthesis, rightParenthesis, leftBracket, rightBracket, leftBrace, rightBrace
    case pageUp, pageDown, home, end
    case controlC
    /// Shows the edit menu's Paste instead of sending a key.
    case paste
    /// Opens the composer instead of sending.
    case composer

    public var id: String { rawValue }

    /// The key cap; a character key's cap is the character it types.
    public var label: String {
        switch self {
        case .escape: "esc"
        case .control: "ctrl"
        case .option: "alt"
        case .shift: "shift"
        case .tab: "tab"
        case .shiftTab: "⇧tab"
        case .left: "←"
        case .down: "↓"
        case .up: "↑"
        case .right: "→"
        case .dPad: "✥"
        case .enter: "⏎"
        case .shiftEnter: "⇧⏎"
        case .space: "space"
        case .backspace: "⌫"
        case .pipe: "|"
        case .tilde: "~"
        case .slash: "/"
        case .hyphen: "-"
        case .underscore: "_"
        case .backslash: "\\"
        case .ampersand: "&"
        case .backtick: "`"
        case .colon: ":"
        case .semicolon: ";"
        case .singleQuote: "'"
        case .doubleQuote: "\""
        case .asterisk: "*"
        case .dollar: "$"
        case .lessThan: "<"
        case .greaterThan: ">"
        case .equals: "="
        case .plus: "+"
        case .hash: "#"
        case .exclamation: "!"
        case .question: "?"
        case .at: "@"
        case .percent: "%"
        case .caret: "^"
        case .leftParenthesis: "("
        case .rightParenthesis: ")"
        case .leftBracket: "["
        case .rightBracket: "]"
        case .leftBrace: "{"
        case .rightBrace: "}"
        case .pageUp: "pgup"
        case .pageDown: "pgdn"
        case .home: "home"
        case .end: "end"
        case .controlC: "^C"
        case .paste: "paste"
        case .composer: "✎"
        }
    }

    /// What VoiceOver reads, and what Settings lists.
    public var accessibilityLabel: String {
        switch self {
        case .escape: "Escape"
        case .control: "Control"
        case .option: "Option"
        case .shift: "Shift"
        case .tab: "Tab"
        case .shiftTab: "Shift Tab"
        case .left: "Left arrow"
        case .down: "Down arrow"
        case .up: "Up arrow"
        case .right: "Right arrow"
        case .dPad: "Arrow pad"
        case .enter: "Return"
        case .shiftEnter: "Shift Return"
        case .space: "Space"
        case .backspace: "Backspace"
        case .pipe: "Vertical bar"
        case .tilde: "Tilde"
        case .slash: "Slash"
        case .hyphen: "Hyphen"
        case .underscore: "Underscore"
        case .backslash: "Backslash"
        case .ampersand: "Ampersand"
        case .backtick: "Backtick"
        case .colon: "Colon"
        case .semicolon: "Semicolon"
        case .singleQuote: "Single quote"
        case .doubleQuote: "Double quote"
        case .asterisk: "Asterisk"
        case .dollar: "Dollar"
        case .lessThan: "Less than"
        case .greaterThan: "Greater than"
        case .equals: "Equals"
        case .plus: "Plus"
        case .hash: "Hash"
        case .exclamation: "Exclamation mark"
        case .question: "Question mark"
        case .at: "At sign"
        case .percent: "Percent"
        case .caret: "Caret"
        case .leftParenthesis: "Left parenthesis"
        case .rightParenthesis: "Right parenthesis"
        case .leftBracket: "Left bracket"
        case .rightBracket: "Right bracket"
        case .leftBrace: "Left brace"
        case .rightBrace: "Right brace"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        case .home: "Home"
        case .end: "End"
        case .controlC: "Control C"
        case .paste: "Paste"
        case .composer: "Composer"
        }
    }

    /// What the key does on a tap.
    public var action: AccessoryKeyAction {
        switch self {
        case .pipe, .tilde, .slash, .hyphen, .underscore, .backslash, .ampersand, .backtick, .colon,
             .semicolon, .singleQuote, .doubleQuote, .asterisk, .dollar, .lessThan, .greaterThan, .equals,
             .plus, .hash, .exclamation, .question, .at, .percent, .caret, .leftParenthesis,
             .rightParenthesis, .leftBracket, .rightBracket, .leftBrace, .rightBrace:
            .send(.key(.character(label), []))
        case .escape: .send(.key(.escape, []))
        case .control: .modifier(.control)
        case .option: .modifier(.option)
        case .shift: .modifier(.shift)
        case .tab: .send(.key(.tab, []))
        case .shiftTab: .send(.key(.tab, [.shift]))
        case .left: .send(.key(.left, []))
        case .down: .send(.key(.down, []))
        case .up: .send(.key(.up, []))
        case .right: .send(.key(.right, []))
        case .dPad: .dPad
        case .enter: .send(.key(.enter, []))
        case .shiftEnter: .send(.key(.enter, [.shift]))
        case .space: .send(.key(.character(" "), []))
        case .backspace: .send(.key(.backspace, []))
        case .pageUp: .send(.key(.pageUp, []))
        case .pageDown: .send(.key(.pageDown, []))
        case .home: .send(.key(.home, []))
        case .end: .send(.key(.end, []))
        case .controlC: .send(.key(.character("c"), [.control]))
        case .paste: .paste
        case .composer: .composer
        }
    }

    /// Whether the key sends input on a tap. Only such keys can carry a swipe-up alternate, and
    /// only such keys can be one: a modifier, the composer, the D-pad and the paste key have their
    /// own gestures.
    public var sendsInput: Bool {
        if case .send = action { true } else { false }
    }
}

/// One key on the accessory bar, with its optional swipe-up alternate (§7.5, `ux.md` §3): an
/// upward swipe on the key sends the alternate instead, and the key cap shows it small.
public struct AccessoryBarItem: Sendable, Hashable, Codable, Identifiable {
    public var key: AccessoryBarKey
    public var alternate: AccessoryBarKey?

    public var id: AccessoryBarKey { key }

    public init(_ key: AccessoryBarKey, alternate: AccessoryBarKey? = nil) {
        self.key = key
        self.alternate = alternate
    }

    /// What a touch on the key that moved by `translation` from touch-down (y grows downward)
    /// sends when it lifts: the alternate for an upward swipe (`AccessoryKeySwipe`), otherwise the
    /// key itself if the touch lifted on the key, otherwise nothing.
    public func action(afterTouchMovedBy translation: CGPoint, liftedOnKey: Bool) -> AccessoryKeyAction? {
        if let alternate, AccessoryKeySwipe.selectsAlternate(translation: translation) {
            return alternate.action
        }
        return liftedOnKey ? key.action : nil
    }
}

/// The swipe-up gesture on an accessory bar key (§7.5): at least `minimumRise` points up, and
/// more up than sideways.
public enum AccessoryKeySwipe {
    public static let minimumRise: CGFloat = 16

    /// Whether a touch that moved by `translation` (y grows downward) selects the alternate.
    public static func selectsAlternate(translation: CGPoint) -> Bool {
        let rise = -translation.y
        return rise >= minimumRise && abs(translation.x) < rise
    }
}

/// The two parts of the accessory bar (§7.5).
public enum AccessoryBarGroup: String, Sendable, Hashable, CaseIterable {
    /// Keys that share the bar's width on the left.
    case fixed
    /// Keys that scroll horizontally on the right.
    case scrollable
}

/// The accessory bar's keys as chosen in Settings (§7.5 milestone M2 customization): a fixed
/// group, then a scrolling group; each key at most once.
public struct AccessoryBarConfiguration: Sendable, Hashable, Codable {
    /// The §7.5 bar `[esc] [ctrl] [alt] [tab] [←][↓][↑][→] [⇧⏎] [|] [~] [/] [-]`, then scrolling
    /// `[✥] [paste] [pgup] [pgdn] [home] [end] [^C] [✎]`, with the `ux.md` §3 swipe-up alternates
    /// `-`→`_`, `/`→`\`, `|`→`&`, `~`→`` ` ``, `pgup`→`pgdn` and `tab`→`⇧tab`. `paste` comes second
    /// so it shows beside `✥` without scrolling. `^C` scrolls so a stray tap does not interrupt the
    /// pane's program.
    public static let `default` = AccessoryBarConfiguration(
        fixed: [
            AccessoryBarItem(.escape),
            AccessoryBarItem(.control),
            AccessoryBarItem(.option),
            AccessoryBarItem(.tab, alternate: .shiftTab),
            AccessoryBarItem(.left),
            AccessoryBarItem(.down),
            AccessoryBarItem(.up),
            AccessoryBarItem(.right),
            AccessoryBarItem(.shiftEnter),
            AccessoryBarItem(.pipe, alternate: .ampersand),
            AccessoryBarItem(.tilde, alternate: .backtick),
            AccessoryBarItem(.slash, alternate: .backslash),
            AccessoryBarItem(.hyphen, alternate: .underscore),
        ],
        scrollable: [
            AccessoryBarItem(.dPad),
            AccessoryBarItem(.paste),
            AccessoryBarItem(.pageUp, alternate: .pageDown),
            AccessoryBarItem(.pageDown),
            AccessoryBarItem(.home),
            AccessoryBarItem(.end),
            AccessoryBarItem(.controlC),
            AccessoryBarItem(.composer),
        ]
    )

    public var fixed: [AccessoryBarItem]
    public var scrollable: [AccessoryBarItem]

    public init(fixed: [AccessoryBarItem], scrollable: [AccessoryBarItem]) {
        self.fixed = fixed
        self.scrollable = scrollable
    }

    public subscript(group: AccessoryBarGroup) -> [AccessoryBarItem] {
        get {
            switch group {
            case .fixed: fixed
            case .scrollable: scrollable
            }
        }
        set {
            switch group {
            case .fixed: fixed = newValue
            case .scrollable: scrollable = newValue
            }
        }
    }

    /// The group holding `key`, or nil when the bar does not have it.
    public func group(of key: AccessoryBarKey) -> AccessoryBarGroup? {
        AccessoryBarGroup.allCases.first { group in self[group].contains { $0.key == key } }
    }

    /// The catalogue keys not on the bar, in catalogue order: what "Add key" offers.
    public var addableKeys: [AccessoryBarKey] {
        AccessoryBarKey.allCases.filter { group(of: $0) == nil }
    }

    /// Appends `key` to `group`; does nothing when the bar already has it.
    public mutating func add(_ key: AccessoryBarKey, to group: AccessoryBarGroup) {
        guard self.group(of: key) == nil else { return }
        self[group].append(AccessoryBarItem(key))
    }

    public mutating func remove(_ key: AccessoryBarKey) {
        fixed.removeAll { $0.key == key }
        scrollable.removeAll { $0.key == key }
    }

    /// Moves `key`, with its alternate, into `group` at the edge the two groups share: the end of
    /// the fixed keys, or the start of the scrolling keys.
    public mutating func move(_ key: AccessoryBarKey, to group: AccessoryBarGroup) {
        guard let from = self.group(of: key), from != group,
              let index = self[from].firstIndex(where: { $0.key == key })
        else { return }
        let item = self[from].remove(at: index)
        switch group {
        case .fixed: fixed.append(item)
        case .scrollable: scrollable.insert(item, at: 0)
        }
    }

    /// Sets or clears (nil) the swipe-up alternate of `key`. Only a key that sends input takes an
    /// alternate, and the alternate must itself send input and differ from the key.
    public mutating func setAlternate(_ alternate: AccessoryBarKey?, for key: AccessoryBarKey) {
        guard key.sendsInput, let group = group(of: key),
              let index = self[group].firstIndex(where: { $0.key == key })
        else { return }
        if let alternate, !alternate.sendsInput || alternate == key { return }
        self[group][index].alternate = alternate
    }
}
