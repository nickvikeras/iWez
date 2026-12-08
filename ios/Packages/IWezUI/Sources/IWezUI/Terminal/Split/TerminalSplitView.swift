#if canImport(UIKit)
import IWezModel
import SwiftUI

/// The terminal screen's content area on iPad (DESIGN §7.7): the shown tab's real splits when they
/// fit at 7 pt or larger, otherwise the focused pane alone (`single`, with the tab strip's split
/// minimap).
///
/// - The decision follows the window (§7.7: layout follows the window's size class; Stage Manager
///   resizes continuously) and the model: it is made again on every size change and model change.
/// - Splits need the regular size classes (`TerminalDeviceClass.pad`) and the split root layout.
///   Each time the screen starts showing a tab that fits the window's width at 7 pt (a screen
///   opening on it, or paging to it) the sidebar hides (`.detailOnly`,
///   `AppRouter.setSplitsTab(_:screen:)`), and it comes back when no screen shows splits; the
///   splits show while the sidebar is hidden and the content's height fits them too. A resize to
///   phone (§10.6) zooms the pane, which then shows alone, and the screen keeps reporting its
///   tab while the pane has its phone-size record (`TerminalSplitLayout.splitsTab`), so the
///   sidebar stays as it was and the pane keeps the content area its phone size was fitted to.
/// - The splits are laid out at the window's width, so while the sidebar slides away they keep
///   their size and are clipped.
/// - The session shows every split (`TerminalSession.showSplits(_:)`): each one streams at 10 Hz.
///   The focused split is `session.current`: input, the key row, the accessory bar, selection,
///   Reader and the commands act on it. Focus is local only, never `SetFocusedPane` (§7.10).
struct TerminalSplitArea<Split: View, Single: View>: View {
    let session: TerminalSession
    /// The tab of the focused pane.
    let tab: ShownTab?
    let device: TerminalDeviceClass
    /// The pane on screen has a phone-size record (§10.6).
    let holdsPhoneSize: Bool
    /// The screen's commands' link (§7.6 font size, Cmd+C, the caret); it follows the focused split.
    let commandLink: TerminalPaneViewLink
    /// One split's content: the pane's view with its own link.
    @ViewBuilder let split: (PaneRef, TerminalPaneViewLink) -> Split
    /// The focused pane alone.
    @ViewBuilder let single: () -> Single

    @Environment(AppRouter.self) private var router
    @Environment(\.displayScale) private var displayScale
    @State private var links = TerminalSplitLinks()

    var body: some View {
        GeometryReader { proxy in
            let layout = layout(height: proxy.size.height)
            ZStack {
                if let layout, let tab {
                    TerminalSplitView(layout: layout, focused: session.current, links: links, split: split)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .id(tab.id)
                        .transition(.push(from: session.lastPageDirection == .next ? .trailing : .leading))
                } else {
                    single()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .onChange(of: layout?.panes ?? [], initial: true) { _, panes in
                links.keep(panes)
                session.showSplits(panes)
            }
            .task(id: CommandLinkTarget(focused: session.current, splits: layout?.panes ?? [])) {
                // After the render that made the split views: the commands act on the focused one.
                guard let layout, layout.panes.contains(session.current) else { return }
                commandLink.view = links.link(for: session.current).view
            }
        }
        .onChange(of: splitsTab, initial: true) { _, tab in
            router.setSplitsTab(tab, screen: ObjectIdentifier(session))
        }
        .onDisappear {
            router.setSplitsTab(nil, screen: ObjectIdentifier(session))
        }
    }

    /// The tab's `ShownTab.id` while the screen shows it as splits in this window, or keeps it for
    /// a phone-sized pane (`TerminalSplitLayout.splitsTab`), else nil.
    private var splitsTab: String? {
        guard device == .pad, router.layout == .split, let tab else { return nil }
        return TerminalSplitLayout.splitsTab(
            tab, width: router.windowWidth, scale: displayScale,
            reported: router.splitsTab(of: ObjectIdentifier(session)), holdsPhoneSize: holdsPhoneSize)
    }

    /// The tab can show as splits in this window with the sidebar hidden.
    private var fitsWindowWidth: Bool {
        guard let tab else { return false }
        return TerminalSplitLayout.fitsWindow(
            tab, device: device, layout: router.layout, width: router.windowWidth, scale: displayScale)
    }

    private func layout(height: CGFloat) -> TerminalSplitLayout? {
        guard fitsWindowWidth, router.columnVisibility == .detailOnly, let tab else { return nil }
        return TerminalSplitLayout.make(
            tab: tab, in: CGSize(width: router.windowWidth, height: height), scale: displayScale)
    }
}

/// What the commands' link follows: the focused split among the splits on screen.
private struct CommandLinkTarget: Hashable {
    let focused: PaneRef
    let splits: [PaneRef]
}

/// One `TerminalPaneViewLink` per split, so each split's view is known and the commands can act on
/// the focused one.
@MainActor
final class TerminalSplitLinks {
    private var links: [PaneRef: TerminalPaneViewLink] = [:]

    func link(for pane: PaneRef) -> TerminalPaneViewLink {
        if let link = links[pane] { return link }
        let link = TerminalPaneViewLink()
        links[pane] = link
        return link
    }

    /// Drops the links of panes no longer shown as splits.
    func keep(_ panes: [PaneRef]) {
        let kept = Set(panes)
        links = links.filter { kept.contains($0.key) }
    }
}

/// The splits of one tab at one font size (`TerminalSplitLayout`), with thin dividers between them
/// and a ring around the focused split, outside its cells, centred in the content area.
private struct TerminalSplitView<Split: View>: View {
    let layout: TerminalSplitLayout
    let focused: PaneRef
    let links: TerminalSplitLinks
    let split: (PaneRef, TerminalPaneViewLink) -> Split

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(layout.splits, id: \.pane) { item in
                split(item.pane, links.link(for: item.pane))
                    .frame(width: item.frame.width, height: item.frame.height)
                    .offset(x: item.frame.minX, y: item.frame.minY)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(item.pane == focused ? .isSelected : [])
            }
            ForEach(Array(layout.dividers.enumerated()), id: \.offset) { _, line in
                Rectangle()
                    .fill(Color(uiColor: .separator))
                    .frame(width: line.width, height: line.height)
                    .offset(x: line.minX, y: line.minY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            if let ring = layout.focusRing(around: focused) {
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: TerminalSplitLayout.focusRingWidth)
                    .frame(width: ring.width, height: ring.height)
                    .offset(x: ring.minX, y: ring.minY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .background(Color(uiColor: .systemBackground))
        .clipped()
        .accessibilityIdentifier("terminal.splits")
    }
}
#endif
