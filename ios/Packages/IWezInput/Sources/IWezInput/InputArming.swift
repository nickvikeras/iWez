import Foundation
import IWezModel

/// When input is armed, and for which pane (§6.6 Arming and Disarming, §4.6). Input is armed for
/// the focused pane while the session is live, the scene is in the foreground, and either
/// - the soft keyboard or the accessory bar is up, or
/// - the terminal is focused and a hardware key has been pressed since it was focused on this
///   pane (the first press arms input and is itself sent).
///
/// A hardware key press is itself the proof that a hardware keyboard is attached: what the system
/// reports about attached keyboards (`HardwareKeyboardMonitor`) can arrive after the first key, or
/// change between keys, so it neither arms nor disarms. Once a press has armed input, the hardware
/// condition holds until the terminal loses focus, the pane changes, the scene leaves the
/// foreground or the session stops being live; the soft keyboard and the accessory bar coming and
/// going around hardware presses do not disarm it.
///
/// Every change returns the commands that move the `InputGrant`: the old pane's `disarm` before
/// the new pane's `arm`. A pane change always disarms the old pane; the new pane is armed only if
/// a condition still holds, and the hardware condition then needs a fresh key press.
public struct InputArming: Sendable, Hashable {
    public enum Command: Sendable, Hashable {
        /// Arm `PaneRef` because `Condition` holds.
        case arm(PaneRef, Condition)
        /// Disarm `PaneRef`; `Event` is the change after which no condition held for it.
        case disarm(PaneRef, Event)
    }

    /// The arming condition that holds, for the log (`input-arm … reason=`).
    public enum Condition: String, Sendable, Hashable {
        case hardwareKey = "hardware-key"
        case softKeyboard = "soft-keyboard"
        case accessoryBar = "accessory-bar"
    }

    public enum Event: Sendable, Hashable {
        case softKeyboard(up: Bool)
        case accessoryBar(up: Bool)
        case terminalFocus(Bool)
        case focusedPane(PaneRef?)
        case sceneForeground(Bool)
        /// §4.6: input stays off until the host's session is live.
        case sessionLive(Bool)
        /// A hardware key press the key-input view is about to send.
        case hardwareKeyPressed

        /// The event as a log token (`input-disarm … reason=`).
        public var logName: String {
            switch self {
            case let .softKeyboard(up): up ? "soft-keyboard-up" : "soft-keyboard-down"
            case let .accessoryBar(up): up ? "accessory-bar-up" : "accessory-bar-down"
            case let .terminalFocus(focused): focused ? "terminal-focused" : "terminal-unfocused"
            case .focusedPane: "pane-changed"
            case let .sceneForeground(foreground): foreground ? "foreground" : "background"
            case let .sessionLive(live): live ? "live" : "not-live"
            case .hardwareKeyPressed: "hardware-key"
            }
        }
    }

    public private(set) var softKeyboardUp = false
    public private(set) var accessoryBarUp = false
    public private(set) var terminalFocused = false
    public private(set) var focusedPane: PaneRef?
    public private(set) var sceneForeground: Bool
    public private(set) var sessionLive: Bool
    /// A hardware key was pressed since the terminal was focused on this pane.
    public private(set) var hardwareKeyPressedSinceFocus = false
    public private(set) var armedPane: PaneRef?

    public init(sceneForeground: Bool = true, sessionLive: Bool = false) {
        self.sceneForeground = sceneForeground
        self.sessionLive = sessionLive
    }

    public mutating func handle(_ event: Event) -> [Command] {
        switch event {
        case let .softKeyboard(up): softKeyboardUp = up
        case let .accessoryBar(up): accessoryBarUp = up
        case let .terminalFocus(focused):
            terminalFocused = focused
            if !focused { hardwareKeyPressedSinceFocus = false }
        case let .focusedPane(pane):
            if pane != focusedPane { hardwareKeyPressedSinceFocus = false }
            focusedPane = pane
        case let .sceneForeground(foreground):
            sceneForeground = foreground
            if !foreground { hardwareKeyPressedSinceFocus = false }
        case let .sessionLive(live):
            sessionLive = live
            if !live { hardwareKeyPressedSinceFocus = false }
        case .hardwareKeyPressed:
            if terminalFocused, sceneForeground, sessionLive, focusedPane != nil {
                hardwareKeyPressedSinceFocus = true
            }
        }
        return rearm(after: event)
    }

    /// The condition input is armed by, or nil when none holds.
    public var condition: Condition? {
        guard sceneForeground, sessionLive, focusedPane != nil else { return nil }
        if terminalFocused && hardwareKeyPressedSinceFocus { return .hardwareKey }
        if softKeyboardUp { return .softKeyboard }
        if accessoryBarUp { return .accessoryBar }
        return nil
    }

    private mutating func rearm(after event: Event) -> [Command] {
        let condition = condition
        let target = condition == nil ? nil : focusedPane
        guard target != armedPane else { return [] }
        var commands: [Command] = []
        if let armedPane { commands.append(.disarm(armedPane, event)) }
        if let target, let condition { commands.append(.arm(target, condition)) }
        armedPane = target
        return commands
    }
}
