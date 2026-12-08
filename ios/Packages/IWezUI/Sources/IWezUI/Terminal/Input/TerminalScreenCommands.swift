#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI
import UIKit

/// The terminal screen's §7.6 commands, published with `.focusedSceneValue(\.terminalCommands, …)`;
/// the app's menu commands (`IWezCommands`) call them. Palette, workspaces and the Board are root
/// commands (`RootCommandTarget`). Copy and Paste are the system Edit menu's responder-chain
/// actions, which the terminal's key-input responder takes (`IWezCommand`).
///
/// Tab and pane moves are local navigation only (never `SetFocusedPane`, §7.7); the font size is
/// a local zoom of the pane view (§7.3); new tab, split and close go through the scene's
/// `ActionController` (§7.10, close asks first). It also owns the screen's copy sheet model
/// (§7.3), which Cmd+C shares, and its image paste (§10.5).
@MainActor
final class TerminalScreenCommands {
    let session: TerminalSession
    let input: TerminalInputController
    let paneView: TerminalPaneViewLink
    /// The scene's action controller, from the environment once the screen appears.
    weak var actions: ActionController?
    /// The copy sheet's state and copies, reading the current pane and the rows its view shows.
    let copySheet: CopySheetModel
    /// Image paste into the focused pane (§10.5): Cmd+V with an image, the accessory bar's paste
    /// key, the pane menu.
    let imagePaste: ImagePasteController
    /// The size of the screen's content area (`TerminalSplitArea`), where a pane shows alone; on
    /// iPad it holds all of a tab's splits (§7.7). Zero before layout.
    var contentAreaSize: CGSize = .zero

    init(session: TerminalSession, input: TerminalInputController, paneView: TerminalPaneViewLink) {
        self.session = session
        self.input = input
        self.paneView = paneView
        copySheet = CopySheetModel(
            store: { session.currentFeed.store },
            rowsOnScreen: { [weak paneView] in
                // During a page transition the link may still hold the outgoing pane's view.
                guard let view = paneView?.view, view.feed === session.currentFeed else { return nil }
                return view.rowsOnScreen
            },
            fetchScrollback: { session.currentFeed.fetchScrollback(beforeRow: $0, count: $1) },
            writePasteboard: { UIPasteboard.general.string = $0 })
        imagePaste = ImagePasteController(input: input)
    }

    /// Cmd+Shift+[ / ]: the first pane of the previous or next tab in the workspace.
    func previousTab() { _ = pageTab(.previous) }
    func nextTab() { _ = pageTab(.next) }

    /// Cmd+1…9: the first pane of tab `number` (1-based) in the workspace.
    func showTab(number: Int) {
        guard let pane = session.sequence?.entries.first(where: { $0.tabIndex == number - 1 })?.pane else { return }
        session.go(to: pane)
    }

    /// Cmd+Shift+[ / ] and the 2-finger tab swipe (§7.3): the first pane of the previous or next
    /// tab; returns the tab-boundary haptic, nil when there is no such tab.
    func pageTab(_ direction: PageDirection) -> PageHaptic? {
        session.pageTab(direction)
    }

    /// Cmd+Opt+← / →: the previous or next pane in the tab-major sequence (§7.3).
    func previousPane() { _ = session.page(.previous) }
    func nextPane() { _ = session.page(.next) }

    /// Cmd+Shift+Return.
    func openComposer() { input.openComposer() }

    /// Cmd+Shift+S and the pane menu (§7.11): the saved-commands sheet for the pane on screen.
    func openSavedCommands() { input.openSavedCommands() }

    /// Cmd+V and the edit menu's Paste with an image and no text on the pasteboard (§10.5).
    func pasteImage() { imagePaste.pasteFromPasteboard() }

    /// The pane menu's image paste control (§10.5).
    func pasteImage(from providers: [NSItemProvider]) { imagePaste.paste(from: providers) }

    /// Cmd+= / Cmd+- / Cmd+0: local font size only (§7.3 visual zoom).
    func increaseFontSize() { paneView.view?.stepFontSize(larger: true) }
    func decreaseFontSize() { paneView.view?.stepFontSize(larger: false) }
    func resetFontSize() { paneView.view?.resetFontSize() }

    /// What the pane menu's Resize to phone asks for (§10.6): the cells the focused pane gets once
    /// the resize zooms it alone into the content area, at its view's phone font. Nil before layout,
    /// and while the link still holds another pane's view (a page transition).
    var phoneFitSize: TerminalSize? {
        guard let view = paneView.view, view.feed === session.currentFeed else { return nil }
        return view.phoneFitSize(contentArea: contentAreaSize)
    }

    /// Cmd+C and the Edit menu's Copy, which reach the key-input view's superview through the
    /// responder chain, when the pane view has no selection (§10.5): copies the rows on screen,
    /// as the copy sheet's "Copy visible" does (§7.3).
    func copyVisibleRows() {
        let copied = copySheet.visibleText()
        if !copied.lines.isEmpty { UIPasteboard.general.string = copied.text }
    }

    /// Cmd+T, Cmd+D, Cmd+Shift+D (§7.10).
    func newTab() { actions?.newTab(from: session.current) }
    func splitRight() { actions?.split(session.current, .right) }
    func splitDown() { actions?.split(session.current, .down) }
    /// Cmd+W (the Pane menu, or the system's Close on the focused terminal) and the pane menu; asks
    /// first (§7.10).
    func closePane() {
        KeyInputView.diagnostics?("command close-pane asked=\(actions == nil ? "no" : "yes")")
        actions?.closePane(session.current)
    }
}

struct TerminalCommandsKey: FocusedValueKey {
    typealias Value = TerminalScreenCommands
}

extension FocusedValues {
    /// The focused scene's terminal screen, if one is on display.
    var terminalCommands: TerminalScreenCommands? {
        get { self[TerminalCommandsKey.self] }
        set { self[TerminalCommandsKey.self] = newValue }
    }
}
#endif
