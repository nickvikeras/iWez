import CoreGraphics

/// A pane's colors, as the `palette` event carries them (DESIGN §5); every value is `0xRRGGBB`.
public struct TerminalPalette: Sendable, Equatable, Codable {
    public var fg: UInt32
    public var bg: UInt32
    public var cursorFg: UInt32
    public var cursorBg: UInt32
    public var cursorBorder: UInt32
    public var selectionFg: UInt32
    public var selectionBg: UInt32
    /// Exactly 256 entries: ANSI 0–15, the 6×6×6 cube and the 24 greys.
    public private(set) var colors: [UInt32]

    /// Builds a palette. `colors` shorter than 256 is completed from ``default``; extra entries
    /// are ignored.
    public init(
        fg: UInt32, bg: UInt32, cursorFg: UInt32, cursorBg: UInt32, cursorBorder: UInt32,
        selectionFg: UInt32, selectionBg: UInt32, colors: [UInt32]
    ) {
        self.fg = fg & 0xff_ffff
        self.bg = bg & 0xff_ffff
        self.cursorFg = cursorFg & 0xff_ffff
        self.cursorBg = cursorBg & 0xff_ffff
        self.cursorBorder = cursorBorder & 0xff_ffff
        self.selectionFg = selectionFg & 0xff_ffff
        self.selectionBg = selectionBg & 0xff_ffff
        var table = Array(colors.prefix(256)).map { $0 & 0xff_ffff }
        if table.count < 256 { table += Self.defaultColors[table.count...] }
        self.colors = table
    }

    private enum CodingKeys: String, CodingKey {
        case fg, bg, cursorFg, cursorBg, cursorBorder, selectionFg, selectionBg, colors
    }

    /// Decodes through ``init(fg:bg:cursorFg:cursorBg:cursorBorder:selectionFg:selectionBg:colors:)``,
    /// so the 256-entry invariant holds for decoded palettes too.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            fg: try container.decode(UInt32.self, forKey: .fg),
            bg: try container.decode(UInt32.self, forKey: .bg),
            cursorFg: try container.decode(UInt32.self, forKey: .cursorFg),
            cursorBg: try container.decode(UInt32.self, forKey: .cursorBg),
            cursorBorder: try container.decode(UInt32.self, forKey: .cursorBorder),
            selectionFg: try container.decode(UInt32.self, forKey: .selectionFg),
            selectionBg: try container.decode(UInt32.self, forKey: .selectionBg),
            colors: try container.decode([UInt32].self, forKey: .colors))
    }

    /// WezTerm's built-in palette (`term/src/color.rs`), used until the pane's first palette event.
    public static let `default` = TerminalPalette(
        fg: defaultColors[249], bg: defaultColors[0],
        cursorFg: defaultColors[0], cursorBg: 0x52ad70, cursorBorder: 0x52ad70,
        selectionFg: 0x000000, selectionBg: 0x806699,
        colors: defaultColors)

    private static let defaultColors: [UInt32] = {
        var table: [UInt32] = [
            0x000000, 0xcc5555, 0x55cc55, 0xcdcd55, 0x5455cb, 0xcc55cc, 0x7acaca, 0xcccccc,
            0x555555, 0xff5555, 0x55ff55, 0xffff55, 0x5555ff, 0xff55ff, 0x55ffff, 0xffffff,
        ]
        let ramp: [UInt32] = [0x00, 0x5f, 0x87, 0xaf, 0xd7, 0xff]
        for index in 0..<216 {
            table.append(ramp[index / 36] << 16 | ramp[index / 6 % 6] << 8 | ramp[index % 6])
        }
        for step in 0..<24 {
            let grey = UInt32(0x08 + step * 10)
            table.append(grey << 16 | grey << 8 | grey)
        }
        return table
    }()

    /// Resolves a color tag against this palette; `fallback` is used for the default tag.
    /// With `bold`, palette entries 0–7 brighten to 8–15, as WezTerm's default
    /// `bold_brightens_ansi_colors` does.
    public func rgb(_ tag: UInt32, fallback: UInt32, bold: Bool = false) -> UInt32 {
        switch TerminalColor(tag: tag) {
        case .default: fallback
        case .index(let index): colors[Int(bold && index < 8 ? index + 8 : index)]
        case .rgb(let r, let g, let b): UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
        }
    }

    /// The background of cells with the default background, under the pane's mode bits.
    public func defaultBackground(modeBits: UInt8) -> UInt32 {
        modeBits & PaneFrame.modeReverseVideo != 0 ? fg : bg
    }

    /// The final colors of a run (or of blank cells when `run` is nil) under the pane's mode bits.
    ///
    /// Order: resolve fg/bg (bold brightening), swap when the run's reverse attribute differs from
    /// `MODE_REVERSE_VIDEO`, dim the foreground halfway towards the background, then hide
    /// invisible text by using the background as foreground. The underline color defaults to the
    /// final foreground.
    public func resolve(_ run: PaneFrame.Run?, modeBits: UInt8) -> ResolvedColors {
        let reverseVideo = modeBits & PaneFrame.modeReverseVideo != 0
        var fgColor = rgb(run?.fg ?? 0, fallback: fg, bold: run?.isBold ?? false)
        var bgColor = rgb(run?.bg ?? 0, fallback: bg)
        if (run?.isReverse ?? false) != reverseVideo { swap(&fgColor, &bgColor) }
        if run?.isDim ?? false { fgColor = Self.mix(fgColor, bgColor) }
        let textVisible = !(run?.isInvisible ?? false)
        if !textVisible { fgColor = bgColor }
        let underline = rgb(run?.ulColor ?? 0, fallback: fgColor)
        return ResolvedColors(
            foreground: fgColor, background: bgColor, underline: underline,
            backgroundIsDefault: bgColor == defaultBackground(modeBits: modeBits), textVisible: textVisible)
    }

    /// The per-channel midpoint of two `0xRRGGBB` colors.
    static func mix(_ a: UInt32, _ b: UInt32) -> UInt32 {
        var result: UInt32 = 0
        for shift in [16, 8, 0] as [UInt32] {
            let channel = ((a >> shift & 0xff) + (b >> shift & 0xff)) / 2
            result |= channel << shift
        }
        return result
    }

    /// An opaque sRGB `CGColor` for `0xRRGGBB`.
    public static func cgColor(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat(rgb >> 16 & 0xff) / 255, green: CGFloat(rgb >> 8 & 0xff) / 255,
            blue: CGFloat(rgb & 0xff) / 255, alpha: alpha)
    }
}

/// The colors a run is drawn with, as `0xRRGGBB`.
public struct ResolvedColors: Sendable, Equatable {
    /// Text color (the background for invisible text).
    public var foreground: UInt32
    /// Cell background.
    public var background: UInt32
    /// Underline color.
    public var underline: UInt32
    /// Whether the background equals the pane's default background, so it needs no fill.
    public var backgroundIsDefault: Bool
    /// Whether glyphs, underline, strike and overline are drawn at all.
    public var textVisible: Bool

    public init(foreground: UInt32, background: UInt32, underline: UInt32, backgroundIsDefault: Bool, textVisible: Bool) {
        self.foreground = foreground
        self.background = background
        self.underline = underline
        self.backgroundIsDefault = backgroundIsDefault
        self.textVisible = textVisible
    }
}
