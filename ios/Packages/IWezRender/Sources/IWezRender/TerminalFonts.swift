import CoreGraphics
import CoreText
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Pixel-snapped cell geometry for one font size at one display scale (DESIGN §6.5 grid rules).
/// Every length is in points and a whole number of device pixels.
public struct CellMetrics: Sendable, Equatable {
    /// Font point size.
    public var fontSize: CGFloat
    /// Device pixels per point.
    public var scale: CGFloat
    /// Cell advance: the primary font's advance snapped to device pixels.
    public var cellWidth: CGFloat
    /// Line height: ascent + descent + leading rounded up to device pixels.
    public var cellHeight: CGFloat
    /// Baseline, measured down from the top of the cell.
    public var baseline: CGFloat
    /// Top edge of a single underline, measured down from the top of the cell.
    public var underlineY: CGFloat
    /// Thickness of underline, strike-through, overline and bar/underline cursors.
    public var lineThickness: CGFloat
    /// Top edge of the strike-through line, measured down from the top of the cell.
    public var strikeY: CGFloat

    /// The size of a `columns × rows` grid.
    public func contentSize(columns: Int, rows: Int) -> CGSize {
        CGSize(width: CGFloat(max(columns, 0)) * cellWidth, height: CGFloat(max(rows, 0)) * cellHeight)
    }

    /// The metrics of the terminal font at `fontSize` points on a display with `scale` pixels per point.
    public init(fontSize: CGFloat, scale: CGFloat) {
        self = TerminalFontSet(size: fontSize).metrics(scale: scale)
    }

    init(
        fontSize: CGFloat, scale: CGFloat, cellWidth: CGFloat, cellHeight: CGFloat, baseline: CGFloat,
        underlineY: CGFloat, lineThickness: CGFloat, strikeY: CGFloat
    ) {
        self.fontSize = fontSize
        self.scale = scale
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.baseline = baseline
        self.underlineY = underlineY
        self.lineThickness = lineThickness
        self.strikeY = strikeY
    }

    /// The largest font size whose snapped cell advance lets `columns` cells fit in `width`
    /// points (fit-width, DESIGN §7.4).
    public static func fontSize(fittingColumns columns: Int, width: CGFloat, scale: CGFloat) -> CGFloat {
        let pixelsPerCell = max(1, (width * scale / CGFloat(max(columns, 1))).rounded(.down))
        // Aim a quarter pixel below the target so rounding the advance lands on it.
        return (pixelsPerCell - 0.25) / (TerminalFontSet.advancePerPoint * scale)
    }
}

/// The terminal's fonts at one point size: the system monospaced font (SF Mono) in regular,
/// bold, italic and bold italic, each cascading to the bundled Symbols Nerd Font Mono and then
/// to the system's `CTFontCreateForString` fallback (DESIGN §6.5).
public struct TerminalFontSet: @unchecked Sendable {
    // CTFont is immutable and documented as thread-safe.
    public let size: CGFloat
    let regular: CTFont
    let bold: CTFont
    let italic: CTFont
    let boldItalic: CTFont
    private let primaryNames: Set<String>

    /// Creates the four styles at `size` points.
    public init(size: CGFloat) {
        let size = max(size, 1)
        self.size = size
        let cascade = BundledFonts.symbolsNerdFontMono.map { [$0] } ?? []
        func make(bold: Bool, italic: Bool) -> CTFont {
            var font = Self.systemMonospaced(size: size, bold: bold)
            if italic, let slanted = CTFontCreateCopyWithSymbolicTraits(font, size, nil, .traitItalic, .traitItalic) {
                font = slanted
            }
            guard !cascade.isEmpty else { return font }
            let attributes = [kCTFontCascadeListAttribute: cascade] as CFDictionary
            return CTFontCreateCopyWithAttributes(font, size, nil, CTFontDescriptorCreateWithAttributes(attributes))
        }
        regular = make(bold: false, italic: false)
        bold = make(bold: true, italic: false)
        italic = make(bold: false, italic: true)
        boldItalic = make(bold: true, italic: true)
        primaryNames = Set([regular, bold, italic, boldItalic].map { CTFontCopyPostScriptName($0) as String })
    }

    /// The style for a run's bold/italic attributes.
    public func font(bold: Bool, italic: Bool) -> CTFont {
        switch (bold, italic) {
        case (false, false): regular
        case (true, false): self.bold
        case (false, true): self.italic
        case (true, true): boldItalic
        }
    }

    /// The font that draws `text` in `style` (one of the four styles): the style itself when it
    /// has glyphs for every character, else `CTFontCreateForString`, which consults the style's
    /// cascade list (Symbols Nerd Font Mono) before the system fallback fonts. Characters whose
    /// default presentation is text (such as ⏺ or ✔) avoid the color emoji font unless the
    /// cell asks for emoji presentation with U+FE0F.
    func font(for text: Substring, style: CTFont) -> CTFont {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return style }
        let characters = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        if CTFontGetGlyphsForCharacters(style, characters, &glyphs, characters.count) { return style }
        let fallback = CTFontCreateForString(style, String(text) as CFString, CFRange(location: 0, length: characters.count))
        guard CTFontGetSymbolicTraits(fallback).contains(.traitColorGlyphs),
              let first = text.unicodeScalars.first, !first.properties.isEmojiPresentation,
              !text.unicodeScalars.contains("\u{FE0F}")
        else { return fallback }
        let textStyle = String(text) + "\u{FE0E}"
        let textFont = CTFontCreateForString(style, textStyle as CFString, CFRange(location: 0, length: characters.count + 1))
        return CTFontGetSymbolicTraits(textFont).contains(.traitColorGlyphs) ? fallback : textFont
    }

    /// Whether `font` is one of the four primary styles (its glyphs already fit the grid).
    func isPrimary(_ font: CTFont) -> Bool {
        primaryNames.contains(CTFontCopyPostScriptName(font) as String)
    }

    /// PostScript name of the regular style.
    public var primaryFontName: String { CTFontCopyPostScriptName(regular) as String }

    /// Pixel-snapped cell metrics at `scale` device pixels per point.
    public func metrics(scale: CGFloat) -> CellMetrics {
        let scale = max(scale, 1)
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let advance = Self.advancePerPoint * size
        let cellWidth = max(1, (advance * scale).rounded()) / scale
        let ascent = CTFontGetAscent(regular)
        let descent = CTFontGetDescent(regular)
        let leading = CTFontGetLeading(regular)
        let cellHeight = max(1, ((ascent + descent + leading) * scale).rounded(.up)) / scale
        let baseline = snap(ascent + (cellHeight - ascent - descent) / 2)
        let thickness = max(1, (CTFontGetUnderlineThickness(regular) * scale).rounded()) / scale
        let underlineY = min(snap(baseline - CTFontGetUnderlinePosition(regular)), cellHeight - thickness)
        let strikeY = snap(baseline - CTFontGetXHeight(regular) / 2 - thickness / 2)
        return CellMetrics(
            fontSize: size, scale: scale, cellWidth: cellWidth, cellHeight: cellHeight, baseline: baseline,
            underlineY: underlineY, lineThickness: thickness, strikeY: strikeY)
    }

    /// Advance of the system monospaced font per point of size.
    static let advancePerPoint: CGFloat = {
        let probe = systemMonospaced(size: 100, bold: false)
        var character: UniChar = 0x4D  // "M"
        var glyph = CGGlyph()
        CTFontGetGlyphsForCharacters(probe, &character, &glyph, 1)
        return CTFontGetAdvancesForGlyphs(probe, .horizontal, &glyph, nil, 1) / 100
    }()

    private static func systemMonospaced(size: CGFloat, bold: Bool) -> CTFont {
        #if canImport(UIKit)
        UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular) as CTFont
        #else
        NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular) as CTFont
        #endif
    }
}

/// Fonts shipped in the package's resources.
enum BundledFonts {
    /// "Symbols Nerd Font Mono", registered for the process on first use. CTFontDescriptor is
    /// immutable and thread-safe.
    nonisolated(unsafe) static let symbolsNerdFontMono: CTFontDescriptor? = {
        guard let url = Bundle.module.url(
            forResource: "SymbolsNerdFontMono-Regular", withExtension: "ttf", subdirectory: "Fonts")
        else { return nil }
        // Registration lets CoreText's own fallback find the font too. It fails harmlessly
        // when the host app registered the same file already.
        _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
        return descriptors?.first
    }()
}
