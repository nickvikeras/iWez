import CoreGraphics
import Foundation
import IWezModel
import SwiftUI
import Testing
@testable import IWezUI
#if canImport(UIKit)
import UIKit
#endif

private let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!

private func muxPane(_ id: UInt64, cols: UInt16, rows: UInt16, left: UInt16, top: UInt16, zoomed: Bool = false) -> MuxPane {
    MuxPane(paneID: id, title: "pane \(id)", cwd: nil, cols: cols, rows: rows, left: left, top: top, isActive: id == 1, isZoomed: zoomed)
}

/// One tab through the model's §7.1 mapping, from panes in the mux's order.
private func tab(_ panes: [MuxPane]) -> ShownTab {
    Names.shownWorkspaces(host: host, workspaces: [
        MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 1, windowID: 1, title: "t", panes: panes)]),
    ], prefix: nil)[0].tabs[0]
}

/// Two 149-column panes side by side in a 299-column tab (§1.3), 40 rows high.
private let sideBySide = tab([
    muxPane(1, cols: 149, rows: 40, left: 0, top: 0),
    muxPane(2, cols: 149, rows: 40, left: 150, top: 0),
])

/// The width where the splits' fit-width of `columns` gives `pixels` device pixels per cell at
/// 2x: the columns plus the focus ring's margin on both sides.
private func width(columns: Int, pixels: Int) -> CGFloat {
    CGFloat(columns * pixels) / 2 + 2 * TerminalSplitLayout.focusRingWidth
}

/// The ring's margin around the tab's cells.
private let ring = TerminalSplitLayout.focusRingWidth

@MainActor
@Suite struct TerminalSplitLayoutTests {
    @Test func splitsSitAtTheirCellGeometryAtOneFontSize() throws {
        let layout = try #require(TerminalSplitLayout.make(
            tab: sideBySide, in: CGSize(width: width(columns: 299, pixels: 10), height: 2000), scale: 2))
        let cell = layout.cellSize
        #expect(cell.width == 5)
        #expect(layout.panes == [PaneRef(host: host, pane: 1), PaneRef(host: host, pane: 2)])
        #expect(layout.splits[0].frame == CGRect(x: ring, y: ring, width: 149 * cell.width, height: 40 * cell.height))
        #expect(layout.splits[1].frame == CGRect(x: 150 * cell.width + ring, y: ring, width: 149 * cell.width, height: 40 * cell.height))
        #expect(layout.size == CGSize(width: 299 * cell.width + 2 * ring, height: 40 * cell.height + 2 * ring))
        // Each split's own fit-width is the shared size, so every pane view draws at it.
        #expect(TerminalZoom.fitWidthFontSize(columns: 149, width: layout.splits[1].frame.width, scale: 2) == layout.fontSize)
        // One divider line in the free column between the panes.
        #expect(layout.dividers.count == 1)
        #expect(layout.dividers[0].midX == 149.5 * cell.width + ring)
    }

    @Test func splitsShowFromSevenPointsAndNotBelow() throws {
        let fits = width(columns: 299, pixels: 9)
        let layout = try #require(TerminalSplitLayout.make(tab: sideBySide, in: CGSize(width: fits, height: 2000), scale: 2))
        #expect(layout.fontSize >= TerminalZoom.padMinimumFitWidth)
        #expect(TerminalSplitLayout.fitsWidth(sideBySide, width: fits, scale: 2))

        let tooNarrow = fits - 0.5
        #expect(TerminalZoom.fitWidthFontSize(columns: 299, width: tooNarrow - 2 * ring, scale: 2) < TerminalZoom.padMinimumFitWidth)
        #expect(TerminalSplitLayout.make(tab: sideBySide, in: CGSize(width: tooNarrow, height: 2000), scale: 2) == nil)
        #expect(!TerminalSplitLayout.fitsWidth(sideBySide, width: tooNarrow, scale: 2))
    }

    @Test func aShortAreaShrinksTheSplitsToFitItsHeightOrShowsThePaneAlone() throws {
        let wide = CGSize(width: width(columns: 299, pixels: 12), height: 2000)
        let tall = try #require(TerminalSplitLayout.make(tab: sideBySide, in: wide, scale: 2))
        let shorter = CGSize(width: wide.width, height: tall.size.height - 1)
        let fitted = try #require(TerminalSplitLayout.make(tab: sideBySide, in: shorter, scale: 2))
        #expect(fitted.fontSize < tall.fontSize)
        #expect(fitted.size.height <= shorter.height)
        #expect(TerminalSplitLayout.make(tab: sideBySide, in: CGSize(width: wide.width, height: 120), scale: 2) == nil)
        // The width alone still fits, so the sidebar stays hidden while a keyboard is up.
        #expect(TerminalSplitLayout.fitsWidth(sideBySide, width: wide.width, scale: 2))
    }

    @Test func aZoomedPaneOrASinglePaneShowsAlone() {
        let size = CGSize(width: 2000, height: 2000)
        let zoomed = tab([
            muxPane(1, cols: 149, rows: 40, left: 0, top: 0, zoomed: true),
            muxPane(2, cols: 149, rows: 40, left: 150, top: 0),
        ])
        #expect(TerminalSplitLayout.make(tab: zoomed, in: size, scale: 2) == nil)
        #expect(!TerminalSplitLayout.fitsWidth(zoomed, width: size.width, scale: 2))
        let single = tab([muxPane(1, cols: 149, rows: 40, left: 0, top: 0)])
        #expect(TerminalSplitLayout.make(tab: single, in: size, scale: 2) == nil)
    }

    @Test func splitsRunTopToBottomThenLeftToRight() throws {
        // The mux lists the bottom pane first, then the right, then the top-left one.
        let mixed = tab([
            muxPane(3, cols: 160, rows: 20, left: 0, top: 21),
            muxPane(2, cols: 79, rows: 20, left: 81, top: 0),
            muxPane(1, cols: 80, rows: 20, left: 0, top: 0),
        ])
        let layout = try #require(TerminalSplitLayout.make(tab: mixed, in: CGSize(width: 1200, height: 900), scale: 2))
        #expect(layout.panes.map(\.pane) == [1, 2, 3])
        #expect(layout.splits[2].frame.minY == 21 * layout.cellSize.height + ring)
    }

    /// The focused split's ring surrounds its cells without covering any cell of it or of another
    /// split, and the layout leaves room for it on the tab's outer edges, down to the smallest
    /// split font size.
    @Test func theFocusRingCoversNoCellAndFitsTheLayout() throws {
        let grid = tab([
            muxPane(1, cols: 149, rows: 20, left: 0, top: 0),
            muxPane(2, cols: 149, rows: 20, left: 150, top: 0),
            muxPane(3, cols: 299, rows: 19, left: 0, top: 21),
        ])
        for pixels in [9, 10, 12] {
            let layout = try #require(TerminalSplitLayout.make(
                tab: grid, in: CGSize(width: width(columns: 299, pixels: pixels), height: 2000), scale: 2))
            let bounds = CGRect(origin: .zero, size: layout.size)
            for split in layout.splits {
                let focusRing = try #require(layout.focusRing(around: split.pane))
                // The stroke runs inside `focusRing`, `ring` wide: its inner edge is the split's edge.
                #expect(focusRing.insetBy(dx: ring, dy: ring) == split.frame)
                #expect(bounds.contains(focusRing))
                for other in layout.splits where other.pane != split.pane {
                    #expect(!focusRing.intersects(other.frame))
                }
            }
        }
    }
}

/// The split layout's sidebar around real splits (§7.7): hidden each time a screen starts showing
/// a split tab, the user's own choice kept for that tab, and given back when no splits show.
@MainActor
@Suite struct SplitSidebarTests {
    private static let tabA = "host/tab/1"
    private static let tabB = "host/tab/2"

    /// Landscape: the sidebar shows beside the pane until splits hide it.
    @Test func splitsHideTheSidebarAndLeavingThemRestoresIt() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.columnVisibility = .all
        let screens = (NSObject(), NSObject())
        let first = ObjectIdentifier(screens.0)
        let second = ObjectIdentifier(screens.1)
        router.setSplitsTab(Self.tabA, screen: first)
        #expect(router.columnVisibility == .detailOnly)
        // A new screen with splits appears before the old one goes: the sidebar stays hidden.
        router.setSplitsTab(Self.tabB, screen: second)
        router.setSplitsTab(nil, screen: first)
        #expect(router.columnVisibility == .detailOnly)
        router.setSplitsTab(nil, screen: second)
        #expect(router.columnVisibility == .all)
        withExtendedLifetime(screens) {}
    }

    /// The user shows the sidebar over the splits: the same tab reported again (a model update)
    /// keeps it, and leaving the splits leaves it as the user put it.
    @Test func theUsersOwnSidebarChoiceForTheShownTabIsKept() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        let object = NSObject()
        let screen = ObjectIdentifier(object)
        router.setSplitsTab(Self.tabA, screen: screen)
        router.showBoard()
        router.setSplitsTab(Self.tabA, screen: screen)
        #expect(router.columnVisibility == .all)
        router.setSplitsTab(nil, screen: screen)
        #expect(router.columnVisibility == .all)
        withExtendedLifetime(object) {}
    }

    /// With the sidebar the user showed over one split tab, the next split tab hides it again:
    /// the screen paging to it, or a new screen opening on it while the old one still reports.
    /// Leaving the splits gives back the sidebar from before the first hide.
    @Test func eachNewSplitTabHidesTheSidebarAgain() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.columnVisibility = .all
        let screens = (NSObject(), NSObject())
        let first = ObjectIdentifier(screens.0)
        let second = ObjectIdentifier(screens.1)
        router.setSplitsTab(Self.tabA, screen: first)
        router.columnVisibility = .all
        router.setSplitsTab(Self.tabB, screen: first)
        #expect(router.columnVisibility == .detailOnly)

        router.columnVisibility = .all
        router.setSplitsTab(Self.tabA, screen: second)
        #expect(router.columnVisibility == .detailOnly)
        router.setSplitsTab(nil, screen: first)
        router.setSplitsTab(nil, screen: second)
        #expect(router.columnVisibility == .all)
        withExtendedLifetime(screens) {}
    }

    /// Portrait: the split view reports its sidebar hidden (`.detailOnly`) on its own. Splits keep
    /// it hidden and leave it so. Shown by the user on a single pane (the sidebar button), it
    /// hides when the screen pages to a split tab and comes back when the screen pages off it.
    @Test func inPortraitTheSidebarShownOnASinglePaneHidesForTheSplitsAndComesBack() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.columnVisibility = .detailOnly
        let object = NSObject()
        let screen = ObjectIdentifier(object)
        router.setSplitsTab(Self.tabA, screen: screen)
        #expect(router.columnVisibility == .detailOnly)
        router.setSplitsTab(nil, screen: screen)
        #expect(router.columnVisibility == .detailOnly)

        router.columnVisibility = .all
        router.setSplitsTab(Self.tabA, screen: screen)
        #expect(router.columnVisibility == .detailOnly)
        router.setSplitsTab(nil, screen: screen)
        #expect(router.columnVisibility == .all)
        withExtendedLifetime(object) {}
    }

    /// Landscape, resize to phone from a split tab (§10.6, §7.7): the zoom shows the pane alone,
    /// and the sidebar the splits hid stays hidden while the pane has its phone-size record, so
    /// the pane keeps the width its phone size was fitted to (`TerminalZoom.phoneFitSize`). The
    /// restore's unzoom shows the same splits; a zoom with no record (the desktop's own) brings
    /// the sidebar back, and a record never hides a sidebar the splits did not hide.
    @Test func aPhoneSizedPaneKeepsTheSidebarTheSplitsHid() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.columnVisibility = .all
        let object = NSObject()
        let screen = ObjectIdentifier(object)
        // The iPad Pro 11-inch in landscape, 1194 pt wide at 2x.
        func report(_ tab: ShownTab, phoneSized: Bool, width: CGFloat = 1194) {
            let splitsTab = TerminalSplitLayout.splitsTab(
                tab, width: width, scale: 2, reported: router.splitsTab(of: screen), holdsPhoneSize: phoneSized)
            router.setSplitsTab(splitsTab, screen: screen)
        }
        let splits = tab([
            muxPane(1, cols: 74, rows: 61, left: 0, top: 0),
            muxPane(2, cols: 74, rows: 61, left: 75, top: 0),
        ])
        let phoneSized = tab([
            muxPane(1, cols: 158, rows: 67, left: 0, top: 0, zoomed: true),
            muxPane(2, cols: 74, rows: 61, left: 75, top: 0),
        ])
        report(splits, phoneSized: false)
        #expect(router.columnVisibility == .detailOnly)
        // The confirmed resize starts the record; then the model shows the pane zoomed.
        report(splits, phoneSized: true)
        report(phoneSized, phoneSized: true)
        #expect(router.columnVisibility == .detailOnly)
        // Restored: the model shows the splits again and the record is gone.
        report(splits, phoneSized: false)
        #expect(router.columnVisibility == .detailOnly)
        // Zoomed on the desktop, with no record: the pane shows alone beside the sidebar.
        report(phoneSized, phoneSized: false)
        #expect(router.columnVisibility == .all)
        // A window too narrow for the splits: a record keeps no tab the screen did not report.
        report(splits, phoneSized: true, width: 600)
        report(phoneSized, phoneSized: true, width: 600)
        #expect(router.splitsTab(of: screen) == nil)
        #expect(router.columnVisibility == .all)
        withExtendedLifetime(object) {}
    }
}

@Suite struct TerminalSplitFocusTests {
    private let focused = PaneRef(host: host, pane: 1)
    private let other = PaneRef(host: host, pane: 2)

    @Test func aSelectionInAnotherSplitFocusesItWithoutTheKeyboard() {
        #expect(TerminalSplitFocus.response(to: .selection, in: other, current: focused, isInputLive: true) == .focus(other))
        #expect(TerminalSplitFocus.response(to: .selection, in: other, current: focused, isInputLive: false) == .focus(other))
        #expect(TerminalSplitFocus.response(to: .selection, in: focused, current: focused, isInputLive: true) == .none)
    }

    @Test func aTapFocusesAnotherSplitAndRaisesTheKeyboardOnlyOnTheFocusedLivePane() {
        #expect(TerminalSplitFocus.response(to: .tap, in: other, current: focused, isInputLive: true) == .focus(other))
        #expect(TerminalSplitFocus.response(to: .tap, in: focused, current: focused, isInputLive: true) == .raiseKeyboard)
        #expect(TerminalSplitFocus.response(to: .tap, in: focused, current: focused, isInputLive: false) == .none)
    }
}

#if canImport(UIKit)
/// Resize to phone from a split (§10.6, §7.7), through the pane view the pane menu reads
/// (`TerminalPaneUIView.phoneFitSize(contentArea:)`, via `TerminalScreenCommands.phoneFitSize`):
/// the resize zooms the pane, so it then shows alone in the whole content area, and that area,
/// not the split's frame the pane view has, is what the pane is sized for. The m3 simulator run's
/// tab on the iPad Pro 11-inch (834 pt wide at 2x, sidebar hidden): two 74×61 panes side by side.
@MainActor
@Suite struct ResizeToPhoneFromASplitTests {
    @Test func thePaneIsSizedForTheWholeContentAreaNotItsSplit() throws {
        let contentArea = CGSize(width: 834, height: 973)
        let runTab = tab([
            muxPane(1, cols: 74, rows: 61, left: 0, top: 0),
            muxPane(2, cols: 74, rows: 61, left: 75, top: 0),
        ])
        let layout = try #require(TerminalSplitLayout.make(tab: runTab, in: contentArea, scale: 2))

        let session = TerminalSession(
            pane: PaneRef(host: host, pane: 1), stores: IWezStores(), hostActor: { _ in nil },
            registry: TerminalSnapshotRegistry())
        let view = TerminalPaneUIView(feed: session.currentFeed, device: .pad, onPage: { _ in nil })
        view.frame = layout.splits[0].frame
        view.layoutSubviews()

        try #require(view.renderer.displayScale == 2)
        let scale = view.renderer.displayScale
        let fit = view.phoneFitSize(contentArea: contentArea)
        // 12 pt cells are 7.5 pt wide at 2x.
        #expect(fit == TerminalSize(cols: 111, rows: 67))
        // The split's own frame would give 54 columns.
        let splitFit = TerminalZoom.phoneFitSize(contentArea: view.bounds.size, mode: .fitWidth, current: 0, scale: scale)
        #expect(splitFit?.cols == 54)
        #expect(fit != splitFit)
    }
}
#endif

@MainActor
@Suite struct WorkspaceWindowTests {
    private let request = WorkspaceWindowRequest(host: host, workspace: "devhost:iWez")

    @Test func anOpenWorkspaceWindowComesForwardInsteadOfASecond() {
        let registry = WorkspaceWindowRegistry()
        var opened: [WorkspaceWindowRequest] = []
        var activated = 0
        var shown: [PaneRef?] = []
        registry.openNewWindow = { opened.append($0) }
        let main = UUID()
        let window = UUID()
        registry.register(main, .init(request: nil, activate: { Issue.record("default window activated"); return true }, show: { _ in }))
        registry.register(window, .init(request: request, activate: { activated += 1; return true }, show: { shown.append($0) }))

        let pane = PaneRef(host: host, pane: 4)
        #expect(registry.open(request, showing: pane) == .activated(window))
        #expect(activated == 1)
        #expect(shown == [pane])
        #expect(opened.isEmpty)

        let other = WorkspaceWindowRequest(host: host, workspace: "default")
        #expect(registry.open(other) == .opened)
        #expect(opened == [other])
    }

    @Test func aClosedWindowIsReplacedByANewOneThatShowsTheAskedPane() {
        let registry = WorkspaceWindowRegistry()
        var opened: [WorkspaceWindowRequest] = []
        var attempts = 0
        registry.openNewWindow = { opened.append($0) }
        registry.register(UUID(), .init(
            request: request, activate: { attempts += 1; return false }, show: { _ in Issue.record("gone window shown") }))

        let pane = PaneRef(host: host, pane: 9)
        #expect(registry.open(request, showing: pane) == .opened)
        #expect(opened == [request])
        #expect(registry.takePendingPane(for: request) == pane)
        #expect(registry.takePendingPane(for: request) == nil)
        // The gone window was dropped: the next open does not try it again.
        #expect(registry.open(request) == .opened)
        #expect(attempts == 1)
        #expect(opened == [request, request])
    }

    @Test func nothingOpensBeforeAnySceneHandsOverItsOpenWindowAction() {
        #expect(WorkspaceWindowRegistry().open(request) == .unavailable)
    }
}

@Suite struct TerminalInputChipLabelTests {
    @Test func theHostAliasStaysInThePartThatNeverTruncates() {
        let workspace = String(repeating: "long-workspace-", count: 8)
        let tab = String(repeating: "long-tab-", count: 8)
        let label = TerminalInputChipLabel.armed(host: "mac", workspace: workspace, tab: tab)
        #expect(label.kept.hasSuffix("mac"))
        #expect(!label.kept.contains(workspace))
        #expect(label.text == TerminalInputText.chip(host: "mac", workspace: workspace, tab: tab))
        #expect(label.rest.contains(workspace) && label.rest.contains(tab))
    }
}
