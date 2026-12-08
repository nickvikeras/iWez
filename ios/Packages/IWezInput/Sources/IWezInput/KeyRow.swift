import Foundation
import IWezModel

/// A key the key row can hold (§6.6, §7.5). Settings offers every case.
public enum KeyRowKey: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case digit1, digit2, digit3, digit4, digit5, digit6, digit7, digit8, digit9, digit0
    case enter
    case escape
    case tab
    case shiftTab
    case space
    case up, down, left, right
    case pageUp, pageDown
    case home, end
    case controlC
    /// Opens the composer instead of sending.
    case composer

    public var id: String { rawValue }

    /// The key cap.
    public var label: String {
        switch self {
        case .digit1: "1"
        case .digit2: "2"
        case .digit3: "3"
        case .digit4: "4"
        case .digit5: "5"
        case .digit6: "6"
        case .digit7: "7"
        case .digit8: "8"
        case .digit9: "9"
        case .digit0: "0"
        case .enter: "⏎"
        case .escape: "esc"
        case .tab: "tab"
        case .shiftTab: "⇧tab"
        case .space: "space"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .pageUp: "pgup"
        case .pageDown: "pgdn"
        case .home: "home"
        case .end: "end"
        case .controlC: "^C"
        case .composer: "✎"
        }
    }

    /// What VoiceOver reads, and what Settings lists.
    public var accessibilityLabel: String {
        switch self {
        case .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9, .digit0: label
        case .enter: "Return"
        case .escape: "Escape"
        case .tab: "Tab"
        case .shiftTab: "Shift Tab"
        case .space: "Space"
        case .up: "Up arrow"
        case .down: "Down arrow"
        case .left: "Left arrow"
        case .right: "Right arrow"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        case .home: "Home"
        case .end: "End"
        case .controlC: "Control C"
        case .composer: "Composer"
        }
    }

    /// What a tap sends; nil for the composer key, which opens the composer.
    public var item: InputItem? {
        switch self {
        case .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9, .digit0:
            .key(.character(label), [])
        case .enter: .key(.enter, [])
        case .escape: .key(.escape, [])
        case .tab: .key(.tab, [])
        case .shiftTab: .key(.tab, [.shift])
        case .space: .key(.character(" "), [])
        case .up: .key(.up, [])
        case .down: .key(.down, [])
        case .left: .key(.left, [])
        case .right: .key(.right, [])
        case .pageUp: .key(.pageUp, [])
        case .pageDown: .key(.pageDown, [])
        case .home: .key(.home, [])
        case .end: .key(.end, [])
        case .controlC: .key(.character("c"), [.control])
        case .composer: nil
        }
    }
}

/// When the key row shows (§7.5).
public enum KeyRowVisibility: String, Sendable, Hashable, Codable, CaseIterable {
    /// On every pane, even while input is off (the default).
    case everyPane
    /// Only while input is armed.
    case whileTyping
}

/// The key row's keys and visibility, as chosen in Settings (§6.6, §7.5).
public struct KeyRowConfiguration: Sendable, Hashable, Codable {
    /// `[1] [2] [3] [⏎] [esc] [⇧tab] [✎]`, on every pane.
    public static let `default` = KeyRowConfiguration(
        keys: [.digit1, .digit2, .digit3, .enter, .escape, .shiftTab, .composer],
        visibility: .everyPane
    )

    public var keys: [KeyRowKey]
    public var visibility: KeyRowVisibility

    public init(keys: [KeyRowKey], visibility: KeyRowVisibility) {
        self.keys = keys
        self.visibility = visibility
    }
}

/// When the key row shows and which taps it takes (§6.6). The row shows only while the app is in
/// the foreground, the device is unlocked (`isProtectedDataAvailable`), and the pane has been on
/// screen for at least 0.5 s. A tap that starts during a scroll or page gesture, or within 0.3 s
/// after one ends, is ignored, so a swipe never sends a key. Times come from the caller.
public struct KeyRowTapGate: Sendable, Hashable {
    public static let minimumTimeOnScreen: Duration = .milliseconds(500)
    public static let gestureQuietPeriod: Duration = .milliseconds(300)

    public private(set) var paneAppearedAt: ContinuousClock.Instant?
    public private(set) var gestureActive = false
    public private(set) var gestureEndedAt: ContinuousClock.Instant?

    public init() {}

    /// The pane the row belongs to came on screen (a page to another pane counts).
    public mutating func paneAppeared(at instant: ContinuousClock.Instant) {
        paneAppearedAt = instant
    }

    public mutating func paneDisappeared() {
        paneAppearedAt = nil
    }

    public mutating func scrollOrPageGestureChanged(active: Bool, at instant: ContinuousClock.Instant) {
        if gestureActive, !active { gestureEndedAt = instant }
        gestureActive = active
    }

    /// When the row becomes visible, for scheduling a redraw; nil while no pane is on screen.
    public var visibleFrom: ContinuousClock.Instant? {
        paneAppearedAt.map { $0 + Self.minimumTimeOnScreen }
    }

    public func isVisible(at instant: ContinuousClock.Instant, foreground: Bool, unlocked: Bool) -> Bool {
        guard foreground, unlocked, let visibleFrom else { return false }
        return instant >= visibleFrom
    }

    /// Whether a tap that started at `instant` sends its key.
    public func accepts(tapAt instant: ContinuousClock.Instant) -> Bool {
        if gestureActive { return false }
        guard let gestureEndedAt else { return true }
        return instant - gestureEndedAt >= Self.gestureQuietPeriod
    }
}
