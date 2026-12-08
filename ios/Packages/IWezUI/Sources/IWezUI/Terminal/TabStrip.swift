import CoreGraphics
import Foundation
import IWezModel

/// The split minimap of one tab (§7.7): each pane as a rectangle proportional to its cell
/// geometry (`left`, `top`, `cols`, `rows`) within the tab. The divider cells between panes stay
/// empty, so neighbouring panes are separated by a gap one cell wide.
enum TabMinimap {
    /// One frame per pane of `tab`, in the tab's pane order, scaled so the tab's full extent fills
    /// `size`. Empty when the tab has no panes, no extent, or `size` is empty.
    static func cells(for tab: ShownTab, in size: CGSize) -> [(pane: PaneRef, frame: CGRect)] {
        let (columns, rows) = TerminalSplitLayout.extent(of: tab)
        guard columns > 0, rows > 0, size.width > 0, size.height > 0 else { return [] }
        let columnWidth = size.width / CGFloat(columns)
        let rowHeight = size.height / CGFloat(rows)
        return tab.panes.map { pane in
            let frame = CGRect(
                x: CGFloat(pane.left) * columnWidth,
                y: CGFloat(pane.top) * rowHeight,
                width: CGFloat(pane.cols) * columnWidth,
                height: CGFloat(pane.rows) * rowHeight
            )
            return (pane.ref, frame)
        }
    }
}

/// What the tab strip (§7.7) shows and selects, apart from drawing.
enum TabStripPanes {
    /// The pane a tap on `tab`'s chip shows: the current pane when it is in that tab, else the
    /// tab's active pane, else its first pane.
    static func paneToShow(for tab: ShownTab, current: PaneRef) -> PaneRef? {
        if tab.panes.contains(where: { $0.ref == current }) { return current }
        return (tab.panes.first(where: \.isActive) ?? tab.panes.first)?.ref
    }

    /// What VoiceOver reads for one pane of the strip.
    static func paneLabel(index: Int, of tab: ShownTab, title: String) -> String {
        "pane \(index + 1) of tab \(tab.name), \(title)"
    }
}

#if canImport(UIKit)
import SwiftUI

/// The iPad tab strip (§7.7): one chip per tab of the current workspace with its shown name
/// (§7.1), the current tab highlighted. A single-pane tab shows one pane dot; a split tab shows a
/// minimap of its panes with the current pane highlighted. Tapping a chip or a minimap cell calls
/// `onSelect` with the pane to show; the screen shows it locally, and this view sends nothing to
/// the mux (never `SetFocusedPane`). A chip's context menu opens the tab in the workspace's own
/// window ("Open in New Window", `WorkspaceWindows`).
struct TabStrip: View {
    let tabs: [ShownTab]
    let current: PaneRef
    /// The workspace of `tabs`.
    let window: WorkspaceWindowRequest
    let onSelect: @MainActor (PaneRef) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(tabs) { tab in
                        TabStripChip(tab: tab, current: current, onSelect: onSelect)
                            .contextMenu {
                                OpenInNewWindowButton(
                                    request: window, pane: TabStripPanes.paneToShow(for: tab, current: current))
                            }
                            .id(tab.id)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .onChange(of: current, initial: true) {
                guard let tab = tabs.first(where: { $0.panes.contains { $0.ref == current } }) else { return }
                proxy.scrollTo(tab.id, anchor: .center)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabs")
    }
}

/// One tab of the strip: its name, then a pane dot or the split minimap.
private struct TabStripChip: View {
    let tab: ShownTab
    let current: PaneRef
    let onSelect: @MainActor (PaneRef) -> Void

    private var isCurrent: Bool { tab.panes.contains { $0.ref == current } }

    var body: some View {
        if tab.panes.count > 1 {
            HStack(spacing: 6) {
                Button(action: selectTab) {
                    name
                }
                .buttonStyle(.plain)
                .accessibilityLabel("tab \(tab.name)")
                .accessibilityValue("\(tab.panes.count) panes")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                TabMinimapView(tab: tab, current: current, onSelect: onSelect)
            }
            .modifier(TabStripChipBackground(isCurrent: isCurrent))
            .onTapGesture(perform: selectTab)
            .accessibilityElement(children: .contain)
        } else {
            Button(action: selectTab) {
                HStack(spacing: 6) {
                    name
                    Circle()
                        .fill(isCurrent ? Color.primary : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                }
                .modifier(TabStripChipBackground(isCurrent: isCurrent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tab.panes.first.map { TabStripPanes.paneLabel(index: 0, of: tab, title: $0.title) } ?? "tab \(tab.name)")
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
        }
    }

    private var name: some View {
        Text(verbatim: tab.name)
            .font(.footnote.weight(isCurrent ? .semibold : .regular))
            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 160)
    }

    private func selectTab() {
        guard let pane = TabStripPanes.paneToShow(for: tab, current: current) else { return }
        onSelect(pane)
    }
}

private struct TabStripChipBackground: ViewModifier {
    let isCurrent: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(isCurrent ? AnyShapeStyle(.thickMaterial) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
            .overlay {
                Capsule().strokeBorder(isCurrent ? Color.primary.opacity(0.5) : Color.clear, lineWidth: 1)
            }
            .contentShape(Capsule())
    }
}

/// A split tab's panes drawn from their geometry (`TabMinimap`); each cell is a button that shows
/// its pane.
private struct TabMinimapView: View {
    static let size = CGSize(width: 36, height: 20)
    /// Inset of each drawn cell, so a divider stays visible however small the minimap is.
    static let cellInset: CGFloat = 0.5

    let tab: ShownTab
    let current: PaneRef
    let onSelect: @MainActor (PaneRef) -> Void

    var body: some View {
        let cells = TabMinimap.cells(for: tab, in: Self.size)
        ZStack(alignment: .topLeading) {
            ForEach(Array(zip(cells.indices, tab.panes)), id: \.1.id) { index, pane in
                let frame = cells[index].frame
                Button {
                    onSelect(pane.ref)
                } label: {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(pane.ref == current ? Color.primary : Color.secondary.opacity(0.45))
                        .frame(
                            width: max(frame.width - 2 * Self.cellInset, 1),
                            height: max(frame.height - 2 * Self.cellInset, 1)
                        )
                        .frame(width: frame.width, height: frame.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .position(x: frame.midX, y: frame.midY)
                .accessibilityLabel(TabStripPanes.paneLabel(index: index, of: tab, title: pane.title))
                .accessibilityAddTraits(pane.ref == current ? .isSelected : [])
            }
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
    }
}
#endif
