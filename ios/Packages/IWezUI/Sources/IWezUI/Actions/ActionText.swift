import Foundation
import IWezModel

/// Texts of the §7.10 action menus, confirmations and failure alert.
enum ActionText {
    static func closePaneTitle(paneTitle: String) -> String {
        paneTitle.isEmpty ? "Close pane?" : "Close pane \(paneTitle)?"
    }

    static let closePaneMessage = "Its program ends."

    /// A create command's new tab opened, but its text could not be typed into it (§7.12).
    static let createNotTyped = "The new tab opened, but the command was not typed into it: the host did not take the input."
    /// No reply to a place's spawn within the follow-up timeout (§7.12).
    static let placeNoReply = "The host did not answer in time, so the new tab, if it opened, was not titled."
    /// No reply to a create command's spawn within the follow-up timeout (§7.12).
    static let createNoReply = "The host did not answer in time, so the command was not typed into the new tab."

    static func closeTabTitle(tabName: String) -> String {
        tabName.isEmpty ? "Close tab?" : "Close tab \(tabName)?"
    }

    static func closeTabMessage(paneCount: Int) -> String {
        paneCount > 1 ? "Its \(paneCount) panes close and their programs end." : "Its program ends."
    }

    /// The failure alert's title: the action, and the host it was sent to when known.
    static func failureTitle(_ action: PaneAction, hostAlias: String?) -> String {
        let name = switch action {
        case .spawnTab: "New tab"
        case .spawnWorkspace: "New workspace"
        case .split: "Split"
        case .killPane: "Close"
        case .renameTab: "Rename tab"
        case .renameWorkspace: "Rename workspace"
        case .showOnDesktop: "Show on desktop"
        case .resizeToPhone: "Resize to phone"
        case .restorePaneSize: "Restore desktop size"
        }
        guard let hostAlias, !hostAlias.isEmpty else { return "\(name) failed" }
        return "\(name) failed on \(hostAlias)"
    }

    /// Why a close or rename the user answered was not sent (`outcome` says what did not happen):
    /// the host is not connected, or it reconnected since the question was asked, so its ids may
    /// name other panes and tabs.
    static func answerNotSent(hostIsLive: Bool, outcome: String) -> String {
        (hostIsLive ? "The host reconnected after you were asked." : "The host is not connected.") + " " + outcome
    }

    // MARK: Resize to phone (§10.6)

    static let resizeToPhoneItem = "Resize to phone"
    static let restoreDesktopSizeItem = "Restore desktop size"
    static let resizeToPhoneTitle = "Resize to this device?"
    static let resizeToPhoneConfirm = "Resize"

    /// Why the pane menu does not offer the resize.
    static func resizeToPhoneRefusal(_ refusal: ActionPlanner.PhoneSizeRefusal) -> String {
        switch refusal {
        case .notActivePane: "Only the tab's active pane"
        case .tabIsZoomed: "The tab is zoomed on the desktop"
        }
    }

    /// The question before a resize to phone (U11): the new size and the desktop's, that every
    /// client sees it (F5), the scrollback risk in general terms (E6, no program named: §1.4), and
    /// when the size is restored, naming the header chip first.
    static func resizeToPhoneMessage(phone: TerminalSize, desktop: TerminalSize) -> String {
        "The pane becomes \(size(phone)); the desktop has it at \(size(desktop)). "
            + "The desktop sees the pane zoomed and resized to \(size(phone)) too: a pane has one size for every client. "
            + "Some programs duplicate their output in the scrollback on every resize, so the desktop's scrollback "
            + "can gain copies; restoring resizes again. "
            + "The desktop size is restored when you tap the phone-size chip, or Restore desktop size in the pane menu, "
            + "and when you leave this pane or the app; while the host is not connected, the restore waits for it."
    }

    /// `C×R`.
    static func size(_ size: TerminalSize) -> String {
        "\(size.cols)×\(size.rows)"
    }
}

/// The Terminal header's chip while the viewed pane has a phone-size record (§10.6): its state,
/// and whether a tap restores the desktop size.
struct PhoneSizeChipLabel: Hashable {
    let text: String
    /// The state in as few words as the phone icon beside it allows, for a header too narrow for
    /// `text` (an iPhone in portrait).
    let compactText: String
    let offersRestore: Bool

    init(_ record: PhoneSizeStore.Record) {
        let phone = ActionText.size(record.phoneSize)
        (text, compactText) = if record.restoreWaitsForHost {
            ("Restores the desktop size once connected", "Restore waits")
        } else {
            switch record.state {
            case .resizing: ("Resizing to \(phone)…", "\(phone)…")
            case .phoneSized: ("Phone size \(phone)", phone)
            case let .desktopResized(size):
                ("The desktop changed the size to \(ActionText.size(size))", "Desktop \(ActionText.size(size))")
            case .zoomedOnly: ("Zoomed, not resized", "Zoomed")
            case .restoring: ("Restoring the desktop size…", "Restoring…")
            }
        }
        offersRestore = record.offersRestore
    }

    /// The whole state for VoiceOver, sizes read as "C by R", and the restore it offers:
    /// "Phone size 54 by 43, restore desktop size".
    var accessibilityText: String {
        let state = text.replacingOccurrences(of: "×", with: " by ")
        return offersRestore ? "\(state), \(ActionText.restoreDesktopSizeItem.lowercased())" : state
    }
}

/// The new-workspace sheet's fields (§7.10): a name that gets the host's prefix, and a directory
/// that is either empty (the mux decides) or an absolute path on the host.
struct NewWorkspaceForm: Hashable {
    var name = ""
    var directory = ""
    /// The host record's workspace prefix (§6.3).
    let prefix: String?

    /// The raw workspace name the mux will get, prefix included; nil while the name is empty.
    var rawName: String? {
        guard case let .spawnWorkspace(workspace, _, _, _) = ActionPlanner.newWorkspace(
            name: name, prefix: prefix, cwd: nil, hostWorkspaces: []
        ) else { return nil }
        return workspace
    }

    /// The prefix to show before the name field; nil when the host has none.
    var shownPrefix: String? {
        guard let prefix, !prefix.isEmpty else { return nil }
        return prefix
    }

    var trimmedDirectory: String {
        directory.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A directory that is neither empty nor absolute.
    var directoryIsInvalid: Bool {
        !trimmedDirectory.isEmpty && !trimmedDirectory.hasPrefix("/")
    }

    var canCreate: Bool {
        rawName != nil && !directoryIsInvalid
    }
}

/// The rename sheet's rule: Save is offered only when it would send a rename.
enum RenameTarget: Hashable {
    case tab(ShownTab)
    case workspace(ShownWorkspace, prefix: String?)

    var host: UUID {
        switch self {
        case let .tab(tab): tab.host
        case let .workspace(workspace, _): workspace.host
        }
    }

    /// The name the field starts with: the shown name (§7.1).
    var shownName: String {
        switch self {
        case let .tab(tab): tab.name
        case let .workspace(workspace, _): workspace.name
        }
    }

    /// Whether `text` renames anything. For a tab, an unchanged shown name does not (an untitled
    /// tab would otherwise get its directory name as a title); an empty text clears a title. For
    /// a workspace, the name must be non-empty and change the raw name.
    func canSave(_ text: String) -> Bool {
        switch self {
        case let .tab(tab):
            text.trimmingCharacters(in: .whitespacesAndNewlines) != tab.name
                && ActionPlanner.renameTab(tab, title: text) != nil
        case let .workspace(workspace, prefix):
            ActionPlanner.renameWorkspace(workspace, to: text, prefix: prefix) != nil
        }
    }
}
