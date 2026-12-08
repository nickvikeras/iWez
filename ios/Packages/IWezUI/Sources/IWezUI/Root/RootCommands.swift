import Foundation
import IWezModel
import SwiftUI

/// The §7.6 shortcuts: one entry per menu command, with the title the menu, the iPadOS menu bar
/// and the Cmd-hold overlay show, and its keys.
///
/// Copy / Paste (Cmd+C / Cmd+V) are not in this table: they stay the system Edit menu's
/// responder-chain actions (`copy:`, `paste:`), sent to the first responder. A text field in a
/// sheet keeps Cut, Copy, Paste and Select All; while the terminal's key-input view is first
/// responder, it pastes and its host view copies the visible rows (§7.3).
enum IWezCommand: Hashable, Sendable {
    case palette
    case workspaces
    case defaultWorkspace
    case board
    /// Cmd+Shift+T: the most recently viewed pane outside the displayed tab (§7.12).
    case lastViewedTab
    case previousTab
    case nextTab
    /// Cmd+1…9: `number` is 1-based.
    case tab(number: Int)
    case previousPane
    case nextPane
    /// Cmd+Shift+\: the workspace overview (§10.5).
    case overview
    case composer
    /// Cmd+Shift+S: the saved-commands sheet (§7.11).
    case savedCommands
    case increaseFontSize
    case decreaseFontSize
    case resetFontSize
    case newTab
    case splitRight
    case splitDown
    case closePane

    /// What a command acts on: the scene's root navigation, or the terminal screen on display.
    enum Scope: Sendable, Hashable {
        case root
        case terminal
    }

    static let tabNumbers = 1...9

    static let allCases: [IWezCommand] = [.palette, .workspaces, .defaultWorkspace, .board, .lastViewedTab, .previousTab, .nextTab]
        + tabNumbers.map { .tab(number: $0) }
        + [.previousPane, .nextPane, .overview, .composer, .savedCommands, .increaseFontSize, .decreaseFontSize,
           .resetFontSize, .newTab, .splitRight, .splitDown, .closePane]

    var scope: Scope {
        switch self {
        case .palette, .workspaces, .defaultWorkspace, .board, .lastViewedTab: .root
        default: .terminal
        }
    }

    /// §7.6's action names; a command that asks first ends with an ellipsis.
    var title: String {
        switch self {
        case .palette: "Palette"
        case .workspaces: "Workspaces"
        case .defaultWorkspace: "Default workspace"
        case .board: "Back to the Board"
        case .lastViewedTab: "Last viewed tab"
        case .previousTab: "Previous tab"
        case .nextTab: "Next tab"
        case let .tab(number): "Tab \(number)"
        case .previousPane: "Previous pane"
        case .nextPane: "Next pane"
        case .overview: "Workspace overview"
        case .composer: "Composer"
        case .savedCommands: "Saved commands…"
        case .increaseFontSize: "Increase font size"
        case .decreaseFontSize: "Decrease font size"
        case .resetFontSize: "Reset font size"
        case .newTab: "New tab"
        case .splitRight: "Split right"
        case .splitDown: "Split down"
        case .closePane: "Close pane…"
        }
    }

    var key: KeyEquivalent {
        switch self {
        case .palette: "k"
        case .workspaces: "w"
        case .defaultWorkspace: "y"
        case .board: "b"
        case .lastViewedTab: "t"
        case .previousTab: "["
        case .nextTab: "]"
        case let .tab(number): KeyEquivalent(Character(String(number)))
        case .previousPane: .leftArrow
        case .nextPane: .rightArrow
        case .overview: "\\"
        case .composer: .return
        case .savedCommands: "s"
        case .increaseFontSize: "="
        case .decreaseFontSize: "-"
        case .resetFontSize: "0"
        case .newTab: "t"
        case .splitRight, .splitDown: "d"
        case .closePane: "w"
        }
    }

    var modifiers: EventModifiers {
        switch self {
        case .workspaces, .defaultWorkspace, .board, .lastViewedTab, .previousTab, .nextTab, .overview, .composer,
             .savedCommands, .splitDown:
            [.command, .shift]
        case .previousPane, .nextPane:
            [.command, .option]
        default:
            .command
        }
    }

    /// Root commands need the scene's root (published only while the app lock shows the content);
    /// terminal commands need a terminal screen on display.
    func isEnabled(hasRoot: Bool, hasTerminal: Bool) -> Bool {
        switch scope {
        case .root: hasRoot
        case .terminal: hasRoot && hasTerminal
        }
    }
}

/// Cmd+Shift+Y (§7.6): the current host's `default` workspace, else its first. The model's
/// workspaces are in §7.1 order, which puts `default` first, so the target is the first one.
enum DefaultWorkspace {
    /// The current host: the displayed pane's, else the most recently viewed pane's, else the
    /// first in Board order.
    static func host(displayed: PaneRef?, recent: [PaneRef], order: [UUID]) -> UUID? {
        if let host = displayed?.host, order.contains(host) { return host }
        if let host = recent.first(where: { order.contains($0.host) })?.host { return host }
        return order.first
    }

    /// The pane to open in the first workspace with panes (the workspaces in §7.1 order, `default`
    /// first): its most recently viewed pane, else its first tab's first pane. Nil when there is
    /// none, or when the displayed pane is already in that workspace.
    static func pane(in workspaces: [ShownWorkspace], recent: [PaneRef], displayed: PaneRef?) -> PaneRef? {
        guard let workspace = workspaces.first(where: { !$0.panes.isEmpty }) else { return nil }
        if let displayed, workspace.panes.contains(where: { $0.ref == displayed }) { return nil }
        return recent.first { pane in workspace.panes.contains { $0.ref == pane } } ?? workspace.panes.first?.ref
    }
}

/// Cmd+Shift+T (§7.12): back to the tab viewed before the displayed one.
enum LastViewedTab {
    /// The first of `recent` (most recent first) that the model shows (`tabOf` is not nil) in a
    /// tab other than `displayedTab`; nil when there is none.
    static func pane(recent: [PaneRef], displayedTab: String?, tabOf: (PaneRef) -> String?) -> PaneRef? {
        recent.first { pane in
            guard let tab = tabOf(pane) else { return false }
            return tab != displayedTab
        }
    }
}

/// The scene root's commands (palette, workspaces, default workspace, Board). `IWezRootView`
/// publishes it with `.focusedSceneValue(\.rootCommands, …)` while the app lock shows its content.
@MainActor
final class RootCommandTarget {
    private let router: AppRouter
    private let directory: HostDirectory

    init(router: AppRouter, directory: HostDirectory) {
        self.router = router
        self.directory = directory
    }

    /// Cmd+K.
    func showPalette() {
        router.isPaletteShown = true
    }

    /// Cmd+Shift+W: the palette, whose search covers workspaces.
    func showWorkspaces() {
        router.isPaletteShown = true
    }

    /// Cmd+Shift+Y: nothing when the host has no pane to show or the displayed pane is already in
    /// that workspace.
    func showDefaultWorkspace() {
        let stores = directory.stores
        let recent = stores.recentPanes.panes
        let displayed = router.displayedPane
        guard let host = DefaultWorkspace.host(displayed: displayed, recent: recent, order: stores.hosts.order),
              let pane = DefaultWorkspace.pane(in: stores.model.workspaces(host: host), recent: recent, displayed: displayed)
        else { return }
        router.open(pane: pane)
    }

    /// Cmd+Shift+B.
    func showBoard() {
        router.showBoard()
    }

    /// Cmd+Shift+T: nothing when no other live tab was viewed.
    func showLastViewedTab() {
        let model = directory.stores.model
        let displayedTab = router.displayedPane.flatMap { model.location(of: $0)?.tab.id }
        guard let pane = LastViewedTab.pane(
            recent: directory.stores.visits.panesByRecency, displayedTab: displayedTab,
            tabOf: { model.location(of: $0)?.tab.id })
        else { return }
        router.open(pane: pane)
    }
}

struct RootCommandsKey: FocusedValueKey {
    typealias Value = RootCommandTarget
}

extension FocusedValues {
    /// The focused scene's root, while the app lock shows its content.
    var rootCommands: RootCommandTarget? {
        get { self[RootCommandsKey.self] }
        set { self[RootCommandsKey.self] = newValue }
    }
}
