import CoreGraphics
import IWezModel
import IWezRender

/// The window's shape, which picks the terminal's default zoom (DESIGN §7.4). It follows the
/// size classes, not the device idiom, so a compact-width iPad window uses the phone rules.
enum TerminalDeviceClass: Sendable, Hashable {
    case phonePortrait
    case phoneLandscape
    case pad

    init(horizontalRegular: Bool, verticalRegular: Bool) {
        if !verticalRegular {
            self = .phoneLandscape
        } else if horizontalRegular {
            self = .pad
        } else {
            self = .phonePortrait
        }
    }

    /// Whether a 1-finger horizontal swipe on the content pages panes (§7.3: never on iPad).
    var pagesWithContentSwipes: Bool { self != .pad }
}

/// How the pane's grid is scaled to the view. The remote pane is never resized (§7.4).
enum TerminalZoomMode: Sendable, Hashable {
    /// The pane's columns exactly fill the view's width.
    case fitWidth
    /// The readable size, panned horizontally, following the cursor.
    case oneToOne
    /// The size a pinch left.
    case pinched
}

/// Font-size arithmetic for the §7.4 defaults (SF Mono advance ≈ 0.6 em, `ux.md` §4).
enum TerminalZoom {
    /// The 1:1 font size (§7.4: 11 pt or larger).
    static let oneToOneFontSize: CGFloat = 12
    /// iPhone landscape uses fit-width when it gives about 8 pt or more (a 149-column pane,
    /// ≈8.4 pt in `ux.md` §4, a little less after pixel snapping), else 1:1.
    static let phoneLandscapeMinimumFitWidth: CGFloat = 7.5
    /// iPad uses fit-width when it gives at least this size, else 1:1.
    static let padMinimumFitWidth: CGFloat = 7
    /// Pinch limits.
    static let minimumFontSize: CGFloat = 3
    static let maximumFontSize: CGFloat = 48

    /// The font size whose cells make `columns` exactly fill `width` points.
    static func fitWidthFontSize(columns: Int, width: CGFloat, scale: CGFloat) -> CGFloat {
        CellMetrics.fontSize(fittingColumns: max(columns, 1), width: width, scale: scale)
    }

    /// The mode a pane opens in (§7.4).
    static func defaultMode(device: TerminalDeviceClass, columns: Int, width: CGFloat, scale: CGFloat) -> TerminalZoomMode {
        let fit = fitWidthFontSize(columns: columns, width: width, scale: scale)
        switch device {
        case .phonePortrait:
            return .oneToOne
        case .phoneLandscape:
            return fit >= phoneLandscapeMinimumFitWidth ? .fitWidth : .oneToOne
        case .pad:
            return fit >= padMinimumFitWidth ? .fitWidth : .oneToOne
        }
    }

    /// The font size of `mode`; `.pinched` keeps `current`.
    static func fontSize(for mode: TerminalZoomMode, current: CGFloat, columns: Int, width: CGFloat, scale: CGFloat) -> CGFloat {
        switch mode {
        case .fitWidth: fitWidthFontSize(columns: columns, width: width, scale: scale)
        case .oneToOne: oneToOneFontSize
        case .pinched: current
        }
    }

    /// The font size a resize to phone (§10.6) sizes the pane for: the size a pinch or Cmd+=/-
    /// left, else the 1:1 size, so the resized pane is read at 1:1 whatever fit-width showed.
    static func phoneFontSize(mode: TerminalZoomMode?, current: CGFloat) -> CGFloat {
        mode == .pinched ? current : oneToOneFontSize
    }

    /// The whole cells of the terminal font at `fontSize` that fit `viewSize` points (resize to
    /// phone, §10.6), at least one of each. Nil for an empty view.
    @MainActor
    static func fittingSize(viewSize: CGSize, fontSize: CGFloat, scale: CGFloat) -> TerminalSize? {
        guard viewSize.width > 0, viewSize.height > 0 else { return nil }
        let metrics = metrics(fontSize: fontSize, scale: scale)
        let cols = max(1, (viewSize.width / metrics.cellWidth).rounded(.down))
        let rows = max(1, (viewSize.height / metrics.cellHeight).rounded(.down))
        return TerminalSize(cols: UInt16(clamping: Int(cols)), rows: UInt16(clamping: Int(rows)))
    }

    private struct MetricsKey: Hashable {
        var fontSize: CGFloat
        var scale: CGFloat
    }

    /// Cell metrics by font size and scale: while the automatic resize to phone is on, the terminal
    /// screen asks for the 1:1 fit on every render (§10.6).
    @MainActor private static var metricsCache: [MetricsKey: CellMetrics] = [:]

    @MainActor
    private static func metrics(fontSize: CGFloat, scale: CGFloat) -> CellMetrics {
        let key = MetricsKey(fontSize: fontSize, scale: scale)
        if let metrics = metricsCache[key] { return metrics }
        let metrics = CellMetrics(fontSize: fontSize, scale: scale)
        if metricsCache.count >= 64 { metricsCache.removeAll() }
        metricsCache[key] = metrics
        return metrics
    }

    /// The size a resize to phone (§10.6) asks for: the whole cells of the phone font
    /// (`phoneFontSize`) that fit the terminal screen's content area. The resize zooms the pane, so
    /// it then shows alone in that whole area, on iPad too where it showed as one of the tab's
    /// splits beforehand (§7.7, `TerminalSplitLayout`); the split's own frame is not what the
    /// resized pane gets. The area keeps its width meanwhile: while the pane has its phone-size
    /// record the screen keeps reporting the splits tab (`TerminalSplitLayout.splitsTab`), so the
    /// sidebar the splits hid stays hidden. Nil before layout.
    @MainActor
    static func phoneFitSize(contentArea: CGSize, mode: TerminalZoomMode?, current: CGFloat, scale: CGFloat) -> TerminalSize? {
        fittingSize(viewSize: contentArea, fontSize: phoneFontSize(mode: mode, current: current), scale: scale)
    }

    /// Double-tap (§7.3): fit-width goes to 1:1; 1:1 and a pinched size go to fit-width.
    static func toggled(_ mode: TerminalZoomMode) -> TerminalZoomMode {
        mode == .fitWidth ? .oneToOne : .fitWidth
    }

    /// 1:1 follows the cursor (§7.4).
    static func followsCursor(_ mode: TerminalZoomMode) -> Bool {
        mode == .oneToOne
    }

    /// The pinch scale limited so the resulting font stays within the pinch limits.
    static func clampedPinchScale(_ scale: CGFloat, fontSize: CGFloat) -> CGFloat {
        guard fontSize > 0 else { return 1 }
        return min(max(scale, minimumFontSize / fontSize), maximumFontSize / fontSize)
    }

    /// Cmd+= / Cmd+- (§7.6): the next whole point size up or down, within the pinch limits.
    static func steppedFontSize(_ size: CGFloat, larger: Bool) -> CGFloat {
        let stepped = larger ? (size + 0.001).rounded(.down) + 1 : (size - 0.001).rounded(.up) - 1
        return min(max(stepped, minimumFontSize), maximumFontSize)
    }
}
