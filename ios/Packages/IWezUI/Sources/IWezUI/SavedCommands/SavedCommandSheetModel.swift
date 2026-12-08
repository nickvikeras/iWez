import Foundation
import IWezInput
import IWezModel
import Observation

/// The saved-commands sheet for one pane (§7.11): the command picked, the values typed for its
/// placeholders, and why the last Send sent nothing. `TerminalInputController` owns it while the
/// sheet is open; the sheet (and the agent-run exercise) drives it. A Send that sends nothing
/// keeps the sheet and its values open and says why, as the composer does; Send is off while the
/// host is not live.
@MainActor
@Observable
final class SavedCommandSheetModel {
    let pane: PaneRef
    /// The command whose values the sheet asks for; nil while the sheet lists the commands.
    var picked: SavedCommand? {
        didSet {
            guard picked?.id != oldValue?.id else { return }
            values = [:]
            failure = nil
        }
    }
    /// The values typed so far, by placeholder name.
    var values: [String: String] = [:] {
        didSet { failure = nil }
    }
    /// Why the last Send sent nothing, until the values or the command change.
    private(set) var failure: String?

    @ObservationIgnored private let isLive: @MainActor () -> Bool
    @ObservationIgnored private let deliver: @MainActor (String) -> String?

    /// - Parameters:
    ///   - pane: The pane the sheet opened for.
    ///   - isLive: Whether the pane's host is live now.
    ///   - deliver: Sends the text; nil when it went out, else why it did not.
    init(pane: PaneRef, isLive: @escaping @MainActor () -> Bool, deliver: @escaping @MainActor (String) -> String?) {
        self.pane = pane
        self.isLive = isLive
        self.deliver = deliver
    }

    /// Why Send is off (the host is not live), nil while it is on.
    var unavailableReason: String? {
        isLive() ? nil : SavedCommandText.notLive
    }

    /// The picked command's text with the values typed so far, a placeholder with no value yet
    /// as empty; nil while no command is picked.
    var text: String? {
        guard let picked else { return nil }
        return SavedCommandTemplate(picked.template).render(values: values)
    }

    /// Picks `command` from the list: one with placeholders asks for their values; one without
    /// sends at once.
    func pick(_ command: SavedCommand) {
        picked = command
        if SavedCommandTemplate(command.template).placeholders.isEmpty { send() }
    }

    /// Sends the picked command's text; true when it went out. Otherwise `failure` says why and
    /// the values stay.
    @discardableResult
    func send() -> Bool {
        guard let text else { return false }
        if let reason = unavailableReason ?? deliver(text) {
            failure = reason
            return false
        }
        return true
    }
}

/// Why a saved command was not sent (§7.11).
enum SavedCommandText {
    static let notLive = "The host is not connected. The values stay here."
    static let heldElsewhere = "Not sent: another window is typing into this pane. The values stay here."
    static let notSent = "Not sent: the host did not take the input. The values stay here."
}
