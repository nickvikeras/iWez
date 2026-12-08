import Foundation
import IWezModel
import Observation

/// A modifier the accessory bar can latch (§7.5).
public enum LatchModifier: Sendable, Hashable, CaseIterable {
    case control
    case option
    case shift

    var terminalModifier: TerminalKeyModifiers {
        switch self {
        case .control: .control
        case .option: .option
        case .shift: .shift
        }
    }
}

/// The state of one latched modifier.
public enum LatchState: Sendable, Hashable {
    case off
    /// Applies to the next key only (shown highlighted).
    case oneShot
    /// Applies to every key until tapped again (shown underlined).
    case locked
}

/// The accessory bar's modifiers (§7.5, Moshi's model in `ux.md` §3): tap once for a one-shot,
/// double-tap (a second tap within 0.4 s) to lock, tap again to release. Latched modifiers apply to
/// the next soft-keyboard key and to bar keys. One latch is shared by the key-input view and the
/// accessory bar, so it is a main-actor observable object.
@MainActor
@Observable
public final class ModifierLatch {
    /// The longest gap between two taps that locks a modifier.
    public static let doubleTapWindow: Duration = .milliseconds(400)

    public private(set) var states: [LatchModifier: LatchState] = [:]
    @ObservationIgnored private var lastTaps: [LatchModifier: ContinuousClock.Instant] = [:]

    public init() {}

    public func state(of modifier: LatchModifier) -> LatchState {
        states[modifier] ?? .off
    }

    /// The modifiers the next key gets.
    public var active: TerminalKeyModifiers {
        states.reduce(into: []) { active, entry in
            if entry.value != .off { active.insert(entry.key.terminalModifier) }
        }
    }

    public func tap(_ modifier: LatchModifier, at instant: ContinuousClock.Instant) {
        let previousTap = lastTaps[modifier]
        lastTaps[modifier] = instant
        switch state(of: modifier) {
        case .off:
            states[modifier] = .oneShot
        case .oneShot:
            let isDoubleTap = previousTap.map { instant - $0 < Self.doubleTapWindow } ?? false
            states[modifier] = isDoubleTap ? .locked : .off
        case .locked:
            states[modifier] = .off
        }
    }

    /// Returns the active modifiers for a key being sent and releases the one-shots; locked
    /// modifiers stay.
    public func consume() -> TerminalKeyModifiers {
        let modifiers = active
        for (modifier, state) in states where state == .oneShot { states[modifier] = .off }
        return modifiers
    }
}
