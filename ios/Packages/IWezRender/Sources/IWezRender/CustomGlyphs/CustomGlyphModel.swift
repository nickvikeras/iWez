// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
//
// MIT License
//
// Copyright (c) 2018-Present Wez Furlong
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import CoreGraphics

//  ╭──────╮
//  │UL╱╲UR│
//  │ ╱  ╲ │
//  │╱    ╲│
//  │╲    ╱│
//  │ ╲  ╱ │
//  │LL╲╱LR│
//  ╰──────╯
struct CellDiagonal: OptionSet {
    let rawValue: UInt8
    static let upperLeft = CellDiagonal(rawValue: 1 << 1)
    static let upperRight = CellDiagonal(rawValue: 1 << 2)
    static let lowerLeft = CellDiagonal(rawValue: 1 << 3)
    static let lowerRight = CellDiagonal(rawValue: 1 << 4)
}

// ╭────╮
// │╲U ╱│
// │ ╲╱R│
// │L╱╲ │
// │╱ D╲│
// ╰────╯
struct Triangle: OptionSet {
    let rawValue: UInt8
    static let upper = Triangle(rawValue: 1 << 1)
    static let right = Triangle(rawValue: 1 << 2)
    static let lower = Triangle(rawValue: 1 << 3)
    static let left = Triangle(rawValue: 1 << 4)
}

struct ProgressChunk: OptionSet {
    let rawValue: UInt8
    static let left = ProgressChunk(rawValue: 1 << 1)
    static let right = ProgressChunk(rawValue: 1 << 2)
    static let middle = ProgressChunk(rawValue: 1 << 3)
    static let full = ProgressChunk(rawValue: 1 << 4)
}

/// Components of graph branch diagrams (for example git history).
struct Branch: OptionSet {
    let rawValue: UInt16
    static let vertical = Branch(rawValue: 1 << 1)
    static let horizontal = Branch(rawValue: 1 << 2)
    static let rightToDown = Branch(rawValue: 1 << 3)
    static let rightToUp = Branch(rawValue: 1 << 4)
    static let leftToDown = Branch(rawValue: 1 << 5)
    static let leftToUp = Branch(rawValue: 1 << 6)
    static let circleFilled = Branch(rawValue: 1 << 7)
    static let circleOutline = Branch(rawValue: 1 << 8)
    static let left = Branch(rawValue: 1 << 9)
    static let right = Branch(rawValue: 1 << 10)
    static let up = Branch(rawValue: 1 << 11)
    static let down = Branch(rawValue: 1 << 12)
}

/// Coverage of a shape: shades are alpha fills.
enum BlockAlpha {
    /// 100%
    case full
    /// 75%
    case dark
    /// 50%
    case medium
    /// 25%
    case light

    var scale: CGFloat {
        switch self {
        case .full: 1.0
        case .dark: 0.75
        case .medium: 0.5
        case .light: 0.25
        }
    }
}

/// A multiple or fraction of the underline thickness.
enum LineScale {
    case mul(Int8)
    case div(Int8)

    var scale: CGFloat {
        switch self {
        case .mul(let n): CGFloat(n)
        case .div(let n): 1 / CGFloat(n)
        }
    }
}

/// A coordinate in a glyph, relative to the cell dimension it measures.
enum BlockCoord {
    /// 0 pixels in: the leftmost or topmost pixel position.
    case zero
    /// 100% of the dimension: the rightmost or bottom pixel position.
    case one
    /// A fraction (numerator, denominator) of the width or height.
    case frac(Int8, Int8)
    /// Like `frac`, shifted by a multiple of the underline thickness. Strokes run
    /// along the centre of a line and are not padded at their ends, so joining
    /// lines of different widths needs this adjustment.
    case fracWithOffset(Int8, Int8, LineScale)
    /// Like `zero`, for a square centred in the cell.
    case squareZero
    /// Like `one`, for a square centred in the cell.
    case squareOne
    /// Like `frac`, for a square centred in the cell.
    case squareFrac(Int8, Int8)

    /// The pixel position for a cell dimension of `max` pixels.
    func toPixel(max: Int, underlineHeight: CGFloat, maxSquare: Int) -> CGFloat {
        /// Interior points land on the middle of a pixel row, which gives
        /// crisp 1-pixel antialiased strokes.
        func hint(_ v: CGFloat) -> CGFloat {
            v.truncatingRemainder(dividingBy: 1) == 0 ? v - 0.5 : v
        }
        let maxValue = CGFloat(max)
        let squareInset = CGFloat(max - maxSquare) / 2
        switch self {
        case .zero:
            return 0
        case .one:
            return maxValue
        case .frac(let num, let den):
            return hint(maxValue * CGFloat(num) / CGFloat(den))
        case .fracWithOffset(let num, let den, let under):
            return hint(maxValue * CGFloat(num) / CGFloat(den) + underlineHeight * under.scale)
        case .squareZero:
            return squareInset
        case .squareOne:
            return maxValue - squareInset
        case .squareFrac(let num, let den):
            return hint(CGFloat(maxSquare) * CGFloat(num) / CGFloat(den) + squareInset)
        }
    }
}

enum Block {
    /// Eighths: x0, x1, y0, y1, with an alpha.
    case custom(UInt8, UInt8, UInt8, UInt8, BlockAlpha)
    /// Eighths from the top.
    case upperBlock(UInt8)
    /// Eighths from the bottom.
    case lowerBlock(UInt8)
    /// Eighths from the left.
    case leftBlock(UInt8)
    /// Eighths from the right.
    case rightBlock(UInt8)
    /// Eighths: x0, x1.
    case verticalBlock(UInt8, UInt8)
    /// Eighths: y0, y1.
    case horizontalBlock(UInt8, UInt8)
    // ╭──┬──╮
    // │UL│UR│
    // ├──┼──┤
    // │LL│LR│
    // ╰──┴──╯
    case quadrantUL
    case quadrantUR
    case quadrantLL
    case quadrantLR
}

enum PolyCommand {
    case moveTo(BlockCoord, BlockCoord)
    case lineTo(BlockCoord, BlockCoord)
    case quadTo(control: (BlockCoord, BlockCoord), to: (BlockCoord, BlockCoord))
    case circle(center: (BlockCoord, BlockCoord), radius: BlockCoord)
    case close
}

enum PolyStyle {
    case fill
    /// A hairline that closes the antialiasing seam between shaded triangles.
    case outlineAlpha
    case outlineThin
    /// A line as thick as the underline.
    case outline
    /// A line three times as thick as the underline.
    case outlineHeavy
}

/// A path drawn with one style and coverage.
struct Poly {
    var path: [PolyCommand]
    var intensity: BlockAlpha
    var style: PolyStyle
}

/// The geometry of one custom glyph, decoded from
/// <https://en.wikipedia.org/wiki/Block_Elements>,
/// <https://www.unicode.org/charts/PDF/U2580.pdf> and
/// <https://unicode.org/charts/PDF/U1FB00.pdf>.
enum BlockKey {
    /// Rectangles.
    case blocks([Block])
    /// Triangles meeting at the cell centre.
    case triangles(Triangle, BlockAlpha)
    /// Short diagonals between the edge midpoints.
    case cellDiagonals(CellDiagonal)
    /// A 2×3 sextant pattern.
    case sextant(UInt8)
    /// A 2×4 octant pattern.
    case octant(UInt8)
    /// A braille dot pattern.
    case braille(UInt8)
    /// A progress bar chunk.
    case progress(ProgressChunk)
    /// A graph branch pattern.
    case branches(Branch)
    /// One of six spinner frames.
    case spinner(UInt8)
    case poly([Poly])

    /// Every custom glyph, keyed by Unicode scalar value.
    static let table: [UInt32: BlockKey] = {
        var table: [UInt32: BlockKey] = [:]
        func add(_ range: ClosedRange<UInt32>, _ key: (UInt32) -> BlockKey?) {
            for codepoint in range {
                if let value = key(codepoint) {
                    table[codepoint] = value
                }
            }
        }
        add(0x2500...0x257F, boxDrawing)
        add(0x2580...0x259F, blockElements)
        add(0x2800...0x28FF) { .braille(UInt8($0 & 0xFF)) }
        add(0xE0B0...0xE0BF, powerline)
        add(0xEE00...0xEE05, progressAndBranches)
        add(0xEE06...0xEE0B) { .spinner(UInt8($0 & 0xFF) - 6) }
        add(0xF5D0...0xF60D, progressAndBranches)
        add(0x1CD00...0x1CDE5) { .octant(BlockKey.octantPatterns[Int($0 & 0xFF)]) }
        add(0x1CEA0...0x1CEAB, legacyComputing)
        add(0x1FB00...0x1FB3B) { .sextant(BlockKey.sextantPatterns[Int($0 & 0x3F)]) }
        add(0x1FB3C...0x1FBEF, legacyComputing)
        return table
    }()
}
