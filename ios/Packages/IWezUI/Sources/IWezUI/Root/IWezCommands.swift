#if canImport(UIKit)
import SwiftUI

/// The §7.6 hardware-keyboard shortcuts as the app's menu commands. SwiftUI inserts them into the
/// main menu through `buildMenu(with:)` as `UIKeyCommand`s whose discoverability titles are the
/// button titles, so they show in the iPadOS menu bar and in the overlay shown while Cmd is held.
///
/// Root commands act on the focused scene's `RootCommandTarget`, terminal commands on its
/// `TerminalScreenCommands`; each is disabled while its target is missing (the app lock is up, or
/// no terminal is on display). Copy and Paste stay the system Edit menu's (`IWezCommand`). The app
/// adds them with `.commands { IWezCommands() }` on its `WindowGroup`.
public struct IWezCommands: Commands {
    @FocusedValue(\.rootCommands) private var root
    @FocusedValue(\.terminalCommands) private var terminal
    @FocusedValue(\.workspaceOverview) private var overview

    public init() {}

    public var body: some Commands {
        CommandMenu("Go") {
            buttons([.palette, .workspaces, .defaultWorkspace, .board, .lastViewedTab])
            Divider()
            buttons([.overview, .previousTab, .nextTab])
            buttons(IWezCommand.tabNumbers.map { .tab(number: $0) })
            Divider()
            buttons([.previousPane, .nextPane])
        }
        CommandMenu("Terminal") {
            buttons([.composer, .savedCommands])
            Divider()
            buttons([.increaseFontSize, .decreaseFontSize, .resetFontSize])
        }
        CommandMenu("Pane") {
            buttons([.newTab, .splitRight, .splitDown])
            Divider()
            buttons([.closePane])
        }
    }

    private func buttons(_ commands: [IWezCommand]) -> some View {
        ForEach(commands, id: \.self) { command in
            Button(command.title) { perform(command) }
                .keyboardShortcut(command.key, modifiers: command.modifiers)
                .disabled(!command.isEnabled(hasRoot: root != nil, hasTerminal: terminal != nil))
        }
    }

    private func perform(_ command: IWezCommand) {
        switch command {
        case .palette: root?.showPalette()
        case .workspaces: root?.showWorkspaces()
        case .defaultWorkspace: root?.showDefaultWorkspace()
        case .board: root?.showBoard()
        case .lastViewedTab: root?.showLastViewedTab()
        case .previousTab: terminal?.previousTab()
        case .nextTab: terminal?.nextTab()
        case let .tab(number): terminal?.showTab(number: number)
        case .previousPane: terminal?.previousPane()
        case .nextPane: terminal?.nextPane()
        case .overview: overview?.open()
        case .composer: terminal?.openComposer()
        case .savedCommands: terminal?.openSavedCommands()
        case .increaseFontSize: terminal?.increaseFontSize()
        case .decreaseFontSize: terminal?.decreaseFontSize()
        case .resetFontSize: terminal?.resetFontSize()
        case .newTab: terminal?.newTab()
        case .splitRight: terminal?.splitRight()
        case .splitDown: terminal?.splitDown()
        case .closePane: terminal?.closePane()
        }
    }
}
#endif
