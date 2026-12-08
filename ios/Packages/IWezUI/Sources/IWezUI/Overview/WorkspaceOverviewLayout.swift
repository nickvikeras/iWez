import CoreGraphics
import Foundation
import IWezModel
import IWezRender

/// Where the workspace overview (DESIGN §10.5) draws
/// each pane of a tab card, and at what font size its block-mode mini-render runs.
enum WorkspaceOverviewLayout {
    /// One pane of a card: its rectangle in the card's split area and the font size that fits the
    /// pane's columns into that width (fit-width, §7.4).
    struct PaneCell: Equatable {
        var pane: PaneRef
        var frame: CGRect
        var fontSize: CGFloat
    }

    /// Cell width over cell height of the terminal font (§6.5), so a card's split area has the
    /// shape the tab has on the desktop.
    static let cellAspect: CGFloat = {
        let metrics = CellMetrics(fontSize: 100, scale: 1)
        return metrics.cellWidth / metrics.cellHeight
    }()

    /// Width over height of `tab`'s whole split layout in terminal cells; 1 for a tab without
    /// panes or extent.
    static func aspectRatio(of tab: ShownTab) -> CGFloat {
        let (columns, rows) = TerminalSplitLayout.extent(of: tab)
        guard columns > 0, rows > 0 else { return 1 }
        return CGFloat(columns) * cellAspect / CGFloat(rows)
    }

    /// Every pane of `tab` in the tab's pane order (§7.1), placed from the panes' cell geometry
    /// (`TabMinimap`) in a split area of `size` points, each with the font size fitting its
    /// columns at `scale` pixels per point. The divider cells stay empty. Empty when the tab has
    /// no panes, no extent or `size` is empty.
    static func cells(for tab: ShownTab, in size: CGSize, scale: CGFloat) -> [PaneCell] {
        let columnsByPane = Dictionary(tab.panes.map { ($0.ref, Int($0.cols)) }, uniquingKeysWith: { first, _ in first })
        return TabMinimap.cells(for: tab, in: size).map { pane, frame in
            PaneCell(
                pane: pane, frame: frame,
                fontSize: CellMetrics.fontSize(
                    fittingColumns: columnsByPane[pane] ?? 1, width: frame.width, scale: scale))
        }
    }

    /// What VoiceOver reads for one pane of a card: `tab › pane title, marks` (§7.1 names, §7.8).
    static func paneLabel(tab: String, pane: String, marks: ActivityMarks) -> String {
        let name = "\(tab) › \(pane)"
        guard let marks = BoardText.marksAccessibilityLabel(marks) else { return name }
        return "\(name), \(marks)"
    }
}
