// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
// Copyright (c) 2018-Present Wez Furlong. MIT License; the full notice is in CustomGlyphModel.swift.

extension BlockKey {
    /// Powerline and Powerline Extra separators (U+E0B0–U+E0BF).
    static func powerline(_ codepoint: UInt32) -> BlockKey? {
        switch codepoint {
        // [] Powerline filled right arrow
        case 0xE0B0:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.zero, .one),
                    .lineTo(.one, .frac(1, 2)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [] Powerline outline right arrow
        case 0xE0B1:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .frac(1, 2)),
                    .lineTo(.zero, .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled left arrow
        case 0xE0B2:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .frac(1, 2)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [] Powerline outline left arrow
        case 0xE0B3:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .zero),
                    .lineTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled left semicircle
        case 0xE0B4:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .quadTo(
                        control: (.one, .zero),
                        to: (.one, .frac(1, 2))
                    ),
                    .quadTo(
                        control: (.one, .one),
                        to: (.zero, .one)
                    ),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [] Powerline outline left semicircle
        case 0xE0B5:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(-1, 4), .frac(-1, 3)),
                    .quadTo(
                        control: (.frac(7, 4), .frac(1, 2)),
                        to: (.frac(-1, 4), .frac(4, 3))
                    ),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled right semicircle
        case 0xE0B6:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .zero),
                    .quadTo(
                        control: (.zero, .zero),
                        to: (.zero, .frac(1, 2))
                    ),
                    .quadTo(
                        control: (.zero, .one),
                        to: (.one, .one)
                    ),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [] Powerline outline right semicircle
        case 0xE0B7:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(5, 4), .frac(-1, 3)),
                    .quadTo(
                        control: (.frac(-3, 4), .frac(1, 2)),
                        to: (.frac(5, 4), .frac(4, 3))
                    ),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled bottom left half triangle
        case 0xE0B8:
            return .triangles([.left, .lower], .full)
        // [] Powerline outline bottom left half triangle
        case 0xE0B9:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled bottom right half triangle
        case 0xE0BA:
            return .triangles([.right, .lower], .full)
        // [] Powerline outline bottom right half triangle
        case 0xE0BB:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .one),
                    .lineTo(.one, .zero),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled top left half triangle
        case 0xE0BC:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.zero, .one),
                    .lineTo(.one, .zero),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [] Powerline outline top left half triangle
        case 0xE0BD:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .one),
                    .lineTo(.one, .zero),
                ],
                intensity: .full,
                style: .outline
            )])
        // [] Powerline filled top right half triangle
        case 0xE0BE:
            return .triangles([.right, .upper], .full)
        // [] Powerline outline top right half triangle
        case 0xE0BF:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .one),
                ],
                intensity: .full,
                style: .outline
            )])
        default:
            return nil
        }
    }
}
