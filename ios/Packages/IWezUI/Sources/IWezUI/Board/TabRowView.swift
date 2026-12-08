#if canImport(UIKit)
import IWezModel
import SwiftUI

/// A tab (§7.9): shown name, `⊞N` for a split tab, the pane title, rolled-up marks. A split tab
/// lists each pane under it. Tapping the tab opens its first pane; tapping a pane opens that pane.
/// The tab's context menu has the §7.10 tab actions, and the pane actions when it has one pane.
///
/// Rows are buttons that call `AppRouter.open(pane:)`, not navigation links: in the split layout a
/// link pushes the terminal onto the sidebar's own stack, beside the detail column's (§7.7).
struct TabRowView: View {
    let tab: ShownTab
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router

    var body: some View {
        let activity = directory.stores.activity
        if let first = tab.panes.first {
            Button {
                router.open(pane: first.ref)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: tab.name)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if let badge = BoardText.splitBadge(paneCount: tab.panes.count) {
                        Text(verbatim: badge)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("split, \(tab.panes.count) panes")
                    } else {
                        Text(verbatim: first.title)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    MarksView(marks: activity.marks(for: tab))
                }
                .padding(.leading, 12)
                .foregroundStyle(.primary)
            }
            .contextMenu {
                TabActionsMenu(tab: tab)
                if tab.panes.count == 1 {
                    Section {
                        PaneActionsMenu(pane: first.ref, includesClose: false)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens the terminal")
            .accessibilityIdentifier("board.tab.\(first.ref.pane)")
            if tab.panes.count > 1 {
                ForEach(tab.panes) { pane in
                    PaneRowView(pane: pane)
                }
            }
        }
    }
}

/// One pane of a split tab: its title verbatim and its own marks; its context menu has the §7.10
/// pane actions.
struct PaneRowView: View {
    let pane: ShownPane
    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router

    var body: some View {
        Button {
            router.open(pane: pane.ref)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: pane.title)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 4)
                MarksView(marks: directory.stores.activity.marks(for: pane.ref))
            }
            .padding(.leading, 28)
            .foregroundStyle(.primary)
        }
        .contextMenu {
            PaneActionsMenu(pane: pane.ref)
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the terminal")
        .accessibilityIdentifier("board.pane.\(pane.ref.pane)")
    }
}
#endif
