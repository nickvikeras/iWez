import CoreGraphics
import IWezModel
import IWezRender

/// Real splits on iPad (DESIGN §7.7, `ux.md` §5): every pane of the shown tab laid out by its cell
/// geometry (`left`, `top`, `cols`, `rows`), scaled uniformly, so all splits show at one font size.
///
/// The font size is the largest whose pixel-snapped cells fit the tab's full extent (the sum of
/// its columns from the panes' geometry) into the width, and its rows into the height, less a
/// focus ring's width on every side. Each split's frame is then exactly its own columns and rows
/// of those cells, so the pane view's own fit-width (§7.4) lands on the same size. The focused
/// split's ring (`focusRing(around:)`) lies outside its cells: in the free half of the divider
/// cells between splits, and in the reserved margin at the tab's edges. The tab shows as splits
/// only at 7 pt or larger (`TerminalZoom.padMinimumFitWidth`); otherwise the screen shows the
/// focused pane alone with the tab strip's split minimap. A tab with one pane, or with a zoomed
/// pane, shows its pane alone.
struct TerminalSplitLayout: Equatable {
    struct Split: Equatable {
        var pane: PaneRef
        var frame: CGRect
    }

    /// The one font size of every split.
    var fontSize: CGFloat
    /// The cell size at `fontSize`, in points.
    var cellSize: CGSize
    /// The tab's full extent at `fontSize`, with the focus ring's margin on every side.
    var size: CGSize
    /// One split per pane, in the tab's pane order: top-to-bottom, then left-to-right (§7.1).
    var splits: [Split]
    /// Thin lines through the middle of the divider cells between the splits.
    var dividers: [CGRect]

    /// The panes of `splits`, in order.
    var panes: [PaneRef] { splits.map(\.pane) }

    /// The width of a divider line, in points.
    static let dividerWidth: CGFloat = 1
    /// The width of the ring around the focused split, in points: within half the narrowest
    /// divider cell (4.5 pt at 7 pt and 2x), so it never reaches the next split's cells.
    static let focusRingWidth: CGFloat = 2

    /// The ring around `pane`'s split, stroked inside this rectangle, `focusRingWidth` wide: it
    /// surrounds the split's cells and covers none of them. Nil when `pane` is not a split.
    func focusRing(around pane: PaneRef) -> CGRect? {
        splits.first { $0.pane == pane }.map {
            $0.frame.insetBy(dx: -Self.focusRingWidth, dy: -Self.focusRingWidth)
        }
    }

    /// The tab's extent in cells: the furthest right and bottom edge of its panes.
    static func extent(of tab: ShownTab) -> (columns: Int, rows: Int) {
        (
            tab.panes.map { Int($0.left) + Int($0.cols) }.max() ?? 0,
            tab.panes.map { Int($0.top) + Int($0.rows) }.max() ?? 0
        )
    }

    /// Whether `tab` can show as splits in a detail area `width` points wide (the window's width,
    /// with the sidebar hidden): more than one pane, none zoomed, and fit-width of the tab's columns
    /// (inside the focus ring's margins) at 7 pt or larger. The height does not count, so a
    /// keyboard coming up never brings the sidebar back.
    @MainActor
    static func fitsWidth(_ tab: ShownTab, width: CGFloat, scale: CGFloat) -> Bool {
        guard showsSplits(tab) else { return false }
        let (columns, _) = extent(of: tab)
        let inner = width - 2 * focusRingWidth
        guard columns > 0, inner > 0, scale > 0 else { return false }
        return fontSize(pixelsPerCell: pixelsPerCell(columns: columns, points: inner, scale: scale), scale: scale)
            >= TerminalZoom.padMinimumFitWidth
    }

    /// Whether a terminal screen on `device`, in a window whose root has `layout` and is `width`
    /// points wide, can show `tab` as splits: an iPad-class screen in the split layout, and a tab
    /// that `fitsWidth`.
    @MainActor
    static func fitsWindow(
        _ tab: ShownTab, device: TerminalDeviceClass, layout: RootLayout?, width: CGFloat, scale: CGFloat
    ) -> Bool {
        device == .pad && layout == .split && fitsWidth(tab, width: width, scale: scale)
    }

    /// The tab (`ShownTab.id`) a terminal screen reports to `AppRouter.setSplitsTab(_:screen:)`,
    /// which hides the sidebar for it: `tab` while it fits a window `width` points wide as splits
    /// (`fitsWidth`), else nil. While the pane on screen has a phone-size record (§10.6,
    /// `holdsPhoneSize`), the tab the screen already reports (`reported`) stays: the resize zooms
    /// the pane, so the tab no longer fits as splits, and the sidebar coming back (landscape) would
    /// leave the pane less than the content area its phone size was fitted to
    /// (`TerminalZoom.phoneFitSize`). The restore's unzoom shows the same splits again.
    @MainActor
    static func splitsTab(
        _ tab: ShownTab, width: CGFloat, scale: CGFloat, reported: String?, holdsPhoneSize: Bool
    ) -> String? {
        if fitsWidth(tab, width: width, scale: scale) { return tab.id }
        return holdsPhoneSize && reported == tab.id ? tab.id : nil
    }

    /// The splits of `tab` in `size`, or nil when the tab shows its focused pane alone: one pane, a
    /// zoomed pane, no geometry, or a font size below 7 pt.
    @MainActor
    static func make(tab: ShownTab, in size: CGSize, scale: CGFloat) -> TerminalSplitLayout? {
        guard showsSplits(tab) else { return nil }
        let (columns, rows) = extent(of: tab)
        let margin = focusRingWidth
        let inner = CGSize(width: size.width - 2 * margin, height: size.height - 2 * margin)
        guard columns > 0, rows > 0, inner.width > 0, inner.height > 0, scale > 0 else { return nil }
        var pixels = pixelsPerCell(columns: columns, points: inner.width, scale: scale)
        var metrics = self.metrics(pixelsPerCell: pixels, scale: scale)
        if CGFloat(rows) * metrics.cellHeight > inner.height {
            // Too tall: start from the proportionally smaller cell, then step down until it fits.
            let fraction = inner.height / (CGFloat(rows) * metrics.cellHeight)
            pixels = max(1, min(pixels - 1, Int((CGFloat(pixels) * fraction).rounded(.down))))
            metrics = self.metrics(pixelsPerCell: pixels, scale: scale)
            while pixels > 1, CGFloat(rows) * metrics.cellHeight > inner.height {
                pixels -= 1
                metrics = self.metrics(pixelsPerCell: pixels, scale: scale)
            }
        }
        guard metrics.fontSize >= TerminalZoom.padMinimumFitWidth else { return nil }
        let cell = CGSize(width: metrics.cellWidth, height: metrics.cellHeight)
        let frames = tab.panes.map { pane in
            CGRect(
                x: CGFloat(pane.left) * cell.width, y: CGFloat(pane.top) * cell.height,
                width: CGFloat(pane.cols) * cell.width, height: CGFloat(pane.rows) * cell.height)
        }
        let extent = CGSize(width: CGFloat(columns) * cell.width, height: CGFloat(rows) * cell.height)
        let lines = dividers(frames, cell: cell, extent: extent)
        return TerminalSplitLayout(
            fontSize: metrics.fontSize, cellSize: cell,
            size: CGSize(width: extent.width + 2 * margin, height: extent.height + 2 * margin),
            splits: zip(tab.panes, frames).map { Split(pane: $0.ref, frame: $1.offsetBy(dx: margin, dy: margin)) },
            dividers: lines.map { $0.offsetBy(dx: margin, dy: margin) })
    }

    /// A tab shows as splits only with several panes and none zoomed (a zoomed pane fills its tab
    /// on the desktop too).
    private static func showsSplits(_ tab: ShownTab) -> Bool {
        tab.panes.count > 1 && !tab.panes.contains(where: \.isZoomed)
    }

    /// Whole device pixels per cell that fit `columns` cells into `points`.
    private static func pixelsPerCell(columns: Int, points: CGFloat, scale: CGFloat) -> Int {
        max(1, Int((points * scale / CGFloat(columns)).rounded(.down)))
    }

    /// The font size whose snapped cell advance is `pixels` device pixels. Half a pixel of slack
    /// keeps the division exact at any display scale.
    private static func fontSize(pixelsPerCell pixels: Int, scale: CGFloat) -> CGFloat {
        CellMetrics.fontSize(fittingColumns: 1, width: (CGFloat(pixels) + 0.5) / scale, scale: scale)
    }

    private struct MetricsKey: Hashable {
        var pixels: Int
        var scale: CGFloat
    }

    /// Cell metrics by snapped advance: a Stage Manager resize lays the splits out on every frame.
    @MainActor private static var metricsCache: [MetricsKey: CellMetrics] = [:]

    @MainActor
    private static func metrics(pixelsPerCell pixels: Int, scale: CGFloat) -> CellMetrics {
        let key = MetricsKey(pixels: pixels, scale: scale)
        if let metrics = metricsCache[key] { return metrics }
        let metrics = CellMetrics(fontSize: fontSize(pixelsPerCell: pixels, scale: scale), scale: scale)
        if metricsCache.count >= 64 { metricsCache.removeAll() }
        metricsCache[key] = metrics
        return metrics
    }

    /// A vertical line in the divider column right of each split and a horizontal one in the
    /// divider row below it, where the tab goes on; each runs half a cell past the split's ends,
    /// so lines meet where dividers cross.
    private static func dividers(_ frames: [CGRect], cell: CGSize, extent: CGSize) -> [CGRect] {
        let tolerance: CGFloat = 0.5
        var lines: [CGRect] = []
        for frame in frames {
            let top = frame.minY > tolerance ? frame.minY - cell.height / 2 : frame.minY
            let bottom = frame.maxY + cell.height < extent.height + tolerance ? frame.maxY + cell.height / 2 : frame.maxY
            let left = frame.minX > tolerance ? frame.minX - cell.width / 2 : frame.minX
            let right = frame.maxX + cell.width < extent.width + tolerance ? frame.maxX + cell.width / 2 : frame.maxX
            if frame.maxX + cell.width < extent.width + tolerance {
                lines.append(CGRect(
                    x: frame.maxX + (cell.width - dividerWidth) / 2, y: top, width: dividerWidth, height: bottom - top))
            }
            if frame.maxY + cell.height < extent.height + tolerance {
                lines.append(CGRect(
                    x: left, y: frame.maxY + (cell.height - dividerWidth) / 2, width: right - left, height: dividerWidth))
            }
        }
        return lines
    }
}
