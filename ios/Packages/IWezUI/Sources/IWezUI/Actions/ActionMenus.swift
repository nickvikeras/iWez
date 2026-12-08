#if canImport(UIKit)
import IWezModel
import SwiftUI

// Menu contents for the §7.10 actions, for `.contextMenu { … }` or `Menu { … }`. They read the
// `ActionController` from the environment, so they must sit below `.actionSheets()`. Every item
// is disabled while its host is not live.

/// Pane menu: Split right, Split down, Show on desktop, Resize to phone… (asks first) or Restore
/// desktop size (§10.6), Close pane… (asks first).
struct PaneActionsMenu: View {
    let pane: PaneRef
    /// False where a Close tab item already closes this pane (a tab with one pane).
    var includesClose = true
    /// The cells the terminal view shows at 1:1 (§10.6), where the pane is on screen; nil (the
    /// Board) offers no resize, only the restore of a pane already resized.
    var phoneFit: (@MainActor () -> TerminalSize?)?
    @Environment(ActionController.self) private var actions

    var body: some View {
        Group {
            Button {
                actions.split(pane, .right)
            } label: {
                Label("Split right", systemImage: "rectangle.split.2x1")
            }
            Button {
                actions.split(pane, .down)
            } label: {
                Label("Split down", systemImage: "rectangle.split.1x2")
            }
            Button {
                actions.showOnDesktop(pane)
            } label: {
                Label("Show on desktop", systemImage: "desktopcomputer")
            }
            phoneSizeItem
            if includesClose {
                Button(role: .destructive) {
                    actions.closePane(pane)
                } label: {
                    Label("Close pane…", systemImage: "xmark.square")
                }
            }
        }
        .disabled(!actions.isEnabled(host: pane.host))
    }

    @ViewBuilder
    private var phoneSizeItem: some View {
        switch actions.phoneSizeItem(for: pane) {
        case let .restore(enabled):
            Button {
                actions.restorePaneSize(pane)
            } label: {
                Label(ActionText.restoreDesktopSizeItem, systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .disabled(!enabled)
        case let .resize(refusal):
            if let phoneFit {
                Button {
                    guard let fit = phoneFit() else { return }
                    actions.requestResizeToPhone(pane, fitting: fit)
                } label: {
                    Label {
                        Text(ActionText.resizeToPhoneItem + "…")
                        if let refusal { Text(ActionText.resizeToPhoneRefusal(refusal)) }
                    } icon: {
                        Image(systemName: "iphone")
                    }
                }
                .disabled(refusal != nil)
            }
        case nil:
            EmptyView()
        }
    }
}

/// Tab menu: New tab (next to this tab, in its directory), Rename tab…, Close tab… (asks first).
struct TabActionsMenu: View {
    let tab: ShownTab
    @Environment(ActionController.self) private var actions

    var body: some View {
        Group {
            if let pane = tab.panes.first(where: \.isActive) ?? tab.panes.first {
                Button {
                    actions.newTab(from: pane.ref)
                } label: {
                    Label("New tab", systemImage: "plus.square.on.square")
                }
            }
            Button {
                actions.requestRename(tab)
            } label: {
                Label("Rename tab…", systemImage: "pencil")
            }
            Button(role: .destructive) {
                actions.closeTab(tab)
            } label: {
                Label("Close tab…", systemImage: "xmark.square")
            }
        }
        .disabled(!actions.isEnabled(host: tab.host))
    }
}

/// Workspace menu: New tab (from the workspace's most recently viewed pane), Rename workspace….
struct WorkspaceActionsMenu: View {
    let workspace: ShownWorkspace
    @Environment(ActionController.self) private var actions

    var body: some View {
        Group {
            Button {
                actions.newTab(in: workspace, from: actions.recentPane(in: workspace))
            } label: {
                Label("New tab", systemImage: "plus.square.on.square")
            }
            .disabled(workspace.tabs.isEmpty)
            Button {
                actions.requestRename(workspace)
            } label: {
                Label("Rename workspace…", systemImage: "pencil")
            }
        }
        .disabled(!actions.isEnabled(host: workspace.host))
    }
}

/// Host menu: New workspace….
struct HostActionsMenu: View {
    let host: UUID
    @Environment(ActionController.self) private var actions

    var body: some View {
        Button {
            actions.requestNewWorkspace(host: host)
        } label: {
            Label("New workspace…", systemImage: "rectangle.stack.badge.plus")
        }
        .disabled(!actions.isEnabled(host: host))
    }
}
#endif
