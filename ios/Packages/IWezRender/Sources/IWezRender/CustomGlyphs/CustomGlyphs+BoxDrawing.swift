// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
// Copyright (c) 2018-Present Wez Furlong. MIT License; the full notice is in CustomGlyphModel.swift.

extension BlockKey {
    /// Box drawing (U+2500–U+257F).
    static func boxDrawing(_ codepoint: UInt32) -> BlockKey? {
        switch codepoint {
        // [─] BOX DRAWINGS LIGHT HORIZONTAL
        case 0x2500:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [━] BOX DRAWINGS HEAVY HORIZONTAL
        case 0x2501:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [│] BOX DRAWINGS LIGHT VERTICAL
        case 0x2502:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┃] BOX DRAWINGS HEAVY VERTICAL
        case 0x2503:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┄] BOX DRAWINGS LIGHT TRIPLE DASH HORIZONTAL
        // A dash segment is wider than the gap segment.
        // We use a 2:1 ratio, which gives 9 total segments
        // with a pattern of `-- -- -- `
        case 0x2504:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(2, 9), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 9), .frac(1, 2)),
                        .lineTo(.frac(5, 9), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(6, 9), .frac(1, 2)),
                        .lineTo(.frac(8, 9), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┅] BOX DRAWINGS HEAVY TRIPLE DASH HORIZONTAL
        case 0x2505:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(2, 9), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 9), .frac(1, 2)),
                        .lineTo(.frac(5, 9), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(6, 9), .frac(1, 2)),
                        .lineTo(.frac(8, 9), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┆] BOX DRAWINGS LIGHT TRIPLE DASH VERTICAL
        case 0x2506:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(2, 9)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(3, 9)),
                        .lineTo(.frac(1, 2), .frac(5, 9)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(6, 9)),
                        .lineTo(.frac(1, 2), .frac(8, 9)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┇] BOX DRAWINGS HEAVY TRIPLE DASH VERTICAL
        case 0x2507:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(2, 9)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(3, 9)),
                        .lineTo(.frac(1, 2), .frac(5, 9)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(6, 9)),
                        .lineTo(.frac(1, 2), .frac(8, 9)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┈] BOX DRAWINGS LIGHT QUADRUPLE DASH HORIZONTAL
        // A dash segment is wider than the gap segment.
        // We use a 2:1 ratio, which gives 12 total segments
        // with a pattern of `-- -- -- -- `
        case 0x2508:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(2, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 12), .frac(1, 2)),
                        .lineTo(.frac(5, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(6, 12), .frac(1, 2)),
                        .lineTo(.frac(8, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(9, 12), .frac(1, 2)),
                        .lineTo(.frac(11, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┉] BOX DRAWINGS HEAVY QUADRUPLE DASH HORIZONTAL
        case 0x2509:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(2, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 12), .frac(1, 2)),
                        .lineTo(.frac(5, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(6, 12), .frac(1, 2)),
                        .lineTo(.frac(8, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(9, 12), .frac(1, 2)),
                        .lineTo(.frac(11, 12), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┊] BOX DRAWINGS LIGHT QUADRUPLE DASH VERTICAL
        case 0x250A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(2, 12)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(3, 12)),
                        .lineTo(.frac(1, 2), .frac(5, 12)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(6, 12)),
                        .lineTo(.frac(1, 2), .frac(8, 12)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(9, 12)),
                        .lineTo(.frac(1, 2), .frac(11, 12)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┋] BOX DRAWINGS HEAVY QUADRUPLE DASH VERTICAL
        case 0x250B:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(2, 12)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(3, 12)),
                        .lineTo(.frac(1, 2), .frac(5, 12)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(6, 12)),
                        .lineTo(.frac(1, 2), .frac(8, 12)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(9, 12)),
                        .lineTo(.frac(1, 2), .frac(11, 12)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┌] BOX DRAWINGS LIGHT DOWN AND RIGHT
        case 0x250C:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┍] BOX DRAWINGS DOWN LIGHT AND RIGHT HEAVY
        case 0x250D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(-2)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┎] BOX DRAWINGS DOWN HEAVY AND RIGHT LIGHT
        case 0x250E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(-1)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┏] BOX DRAWINGS HEAVY DOWN AND RIGHT
        case 0x250F:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┐] BOX DRAWINGS LIGHT DOWN AND LEFT
        case 0x2510:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.zero, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┑] BOX DRAWINGS DOWN LIGHT AND LEFT HEAVY
        case 0x2511:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(2)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┒] BOX DRAWINGS DOWN HEAVY AND LEFT LIGHT
        case 0x2512:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(1)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┓] BOX DRAWINGS HEAVY DOWN AND LEFT
        case 0x2513:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.zero, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [└] BOX DRAWINGS LIGHT UP AND RIGHT
        case 0x2514:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┕] BOX DRAWINGS UP LIGHT AND RIGHT HEAVY
        case 0x2515:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(-2)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┖] BOX DRAWINGS UP HEAVY AND RIGHT LIGHT
        case 0x2516:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(-1)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┗] BOX DRAWINGS HEAVY UP AND RIGHT
        case 0x2517:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┘] BOX DRAWINGS LIGHT UP AND LEFT
        case 0x2518:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.zero, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┙] BOX DRAWINGS UP LIGHT AND LEFT HEAVY
        case 0x2519:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(2)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┚] BOX DRAWINGS UP HEAVY AND LEFT LIGHT
        case 0x251A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .div(1)),
                            .frac(1, 2)
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┛] BOX DRAWINGS HEAVY UP AND LEFT
        case 0x251B:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.zero, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [├] BOX DRAWINGS LIGHT VERTICAL AND RIGHT
        case 0x251C:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .zero),
                    .moveTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┝] BOX DRAWINGS LIGHT VERTICAL LIGHT AND RIGHT HEAVY
        case 0x251D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┞] BOX DRAWINGS UP HEAVY and RIGHT DOWN LIGHT
        case 0x251E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┟] BOX DRAWINGS DOWN HEAVY and RIGHT UP LIGHT
        case 0x251F:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┠] BOX DRAWINGS HEAVY VERTICAL and RIGHT LIGHT
        case 0x2520:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┡] BOX DRAWINGS DOWN LIGHT AND RIGHT UP HEAVY
        case 0x2521:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┢] BOX DRAWINGS UP LIGHT AND RIGHT DOWN HEAVY
        case 0x2522:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┣] BOX DRAWINGS HEAVY VERTICAL and RIGHT
        case 0x2523:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┤] BOX DRAWINGS LIGHT VERTICAL and LEFT
        case 0x2524:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.zero, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┥] BOX DRAWINGS VERTICAL LIGHT and LEFT HEAVY
        case 0x2525:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┦] BOX DRAWINGS UP HEAVY and LEFT DOWN LIGHT
        case 0x2526:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┧] BOX DRAWINGS DOWN HEAVY and LEFT UP LIGHT
        case 0x2527:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┨] BOX DRAWINGS VERTICAL HEAVY and LEFT LIGHT
        case 0x2528:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┩] BOX DRAWINGS DOWN LIGHT and LEFT UP HEAVY
        case 0x2529:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┪] BOX DRAWINGS UP LIGHT and LEFT DOWN HEAVY
        case 0x252A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┫] BOX DRAWINGS HEAVY VERTICAL and LEFT
        case 0x252B:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.zero, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┬] BOX DRAWINGS LIGHT DOWN AND HORIZONTAL
        case 0x252C:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┭] BOX DRAWINGS LEFT HEAVY AND RIGHT DOWN LIGHT
        case 0x252D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┮] BOX DRAWINGS RIGHT HEAVY AND LEFT DOWN LIGHT
        case 0x252E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┯] BOX DRAWINGS DOWN LIGHT AND HORIZONTAL HEAVY
        case 0x252F:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┰] BOX DRAWINGS DOWN HEAVY AND HORIZONTAL LIGHT
        case 0x2530:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┱] BOX DRAWINGS RIGHT LIGHT AND LEFT DOWN HEAVY
        case 0x2531:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┲] BOX DRAWINGS LEFT LIGHT AND RIGHT DOWN HEAVY
        case 0x2532:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┳] BOX DRAWINGS HEAVY DOWN AND HORIZONTAL
        case 0x2533:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┴] BOX DRAWINGS LIGHT UP AND HORIZONTAL
        case 0x2534:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .zero),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┵] BOX DRAWINGS LEFT HEAVY AND RIGHT UP LIGHT
        case 0x2535:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┶] BOX DRAWINGS RIGHT HEAVY AND LEFT UP LIGHT
        case 0x2536:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┷] BOX DRAWINGS UP LIGHT AND HORIZONTAL HEAVY
        case 0x2537:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┸] BOX DRAWINGS UP HEAVY AND HORIZONTAL LIGHT
        case 0x2538:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┹] BOX DRAWINGS RIGHT LIGHT AND LEFT UP HEAVY
        case 0x2539:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┺] BOX DRAWINGS LEFT LIGHT AND RIGHT UP HEAVY
        case 0x253A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [┻] BOX DRAWINGS HEAVY UP AND HORIZONTAL
        case 0x253B:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                    .lineTo(.frac(1, 2), .zero),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [┼] BOX DRAWINGS LIGHT VERTICAL AND HORIZONTAL
        case 0x253C:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [┽] BOX DRAWINGS LEFT HEAVY AND RIGHT VERTICAL LIGHT
        case 0x253D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┾] BOX DRAWINGS RIGHT HEAVY AND LEFT VERTICAL LIGHT
        case 0x253E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [┿] BOX DRAWINGS VERTICAL LIGHT AND HORIZONTAL HEAVY
        case 0x253F:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╀] BOX DRAWINGS UP HEAVY AND DOWN HORIZONTAL LIGHT
        case 0x2540:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╁] BOX DRAWINGS DOWN HEAVY AND UP HORIZONTAL LIGHT
        case 0x2541:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╂] BOX DRAWINGS VERTICAL HEAVY AND HORIZONTAL LIGHT
        case 0x2542:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╃] BOX DRAWINGS LEFT UP HEAVY and RIGHT DOWN LIGHT
        case 0x2543:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╄] BOX DRAWINGS RIGHT UP HEAVY and LEFT DOWN LIGHT
        case 0x2544:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╅] BOX DRAWINGS LEFT DOWN HEAVY and RIGHT UP LIGHT
        case 0x2545:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╆] BOX DRAWINGS RIGHT DOWN HEAVY and LEFT UP LIGHT
        case 0x2546:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╇] BOX DRAWINGS DOWN LIGHT AND UP HORIZONTAL HEAVY
        case 0x2547:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╈] BOX DRAWINGS UP LIGHT AND DOWN HORIZONTAL HEAVY
        case 0x2548:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╉] BOX DRAWINGS RIGHT LIGHT AND LEFT VERTICAL HEAVY
        case 0x2549:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╊] BOX DRAWINGS LEFT LIGHT AND RIGHT VERTICAL HEAVY
        case 0x254A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╋] BOX DRAWINGS HEAVY VERTICAL AND HORIZONTAL
        case 0x254B:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.one, .frac(1, 2)),
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .one),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [╌] BOX DRAWINGS LIGHT DOUBLE DASH HORIZONTAL
        // A dash segment is wider than the gap segment.
        // We use a 2:1 ratio, which gives 6 total segments
        // with a pattern of `-- -- `
        case 0x254C:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(2, 6), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 6), .frac(1, 2)),
                        .lineTo(.frac(5, 6), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╍] BOX DRAWINGS HEAVY DOUBLE DASH HORIZONTAL
        case 0x254D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(2, 6), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 6), .frac(1, 2)),
                        .lineTo(.frac(5, 6), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╎] BOX DRAWINGS LIGHT DOUBLE DASH VERTICAL
        case 0x254E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(2, 6)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(3, 6)),
                        .lineTo(.frac(1, 2), .frac(5, 6)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╏] BOX DRAWINGS HEAVY DOUBLE DASH VERTICAL
        case 0x254F:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(2, 6)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(3, 6)),
                        .lineTo(.frac(1, 2), .frac(5, 6)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [═] BOX DRAWINGS DOUBLE HORIZONTAL
        case 0x2550:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [║] BOX DRAWINGS DOUBLE VERTICAL
        case 0x2551:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╒] BOX DRAWINGS DOWN SINGLE AND RIGHT DOUBLE
        case 0x2552:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╓] BOX DRAWINGS DOWN DOUBLE AND RIGHT SINGLE
        case 0x2553:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╔] BOX DRAWINGS DOUBLE DOWN AND RIGHT
        case 0x2554:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╕] BOX DRAWINGS DOWN SINGLE AND LEFT DOUBLE
        case 0x2555:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .one),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╖] BOX DRAWINGS DOWN DOUBLE AND LEFT SINGLE
        case 0x2556:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╗] BOX DRAWINGS DOUBLE DOWN AND LEFT
        case 0x2557:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╘] BOX DRAWINGS UP SINGLE AND RIGHT DOUBLE
        case 0x2558:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╙] BOX DRAWINGS UP DOUBLE AND RIGHT SINGLE
        case 0x2559:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╚] BOX DRAWINGS DOUBLE UP AND RIGHT
        case 0x255A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╛] BOX DRAWINGS UP SINGLE AND LEFT DOUBLE
        case 0x255B:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╜] BOX DRAWINGS UP DOUBLE AND LEFT SINGLE
        case 0x255C:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(.zero, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╝] BOX DRAWINGS DOUBLE UP AND LEFT
        case 0x255D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╞] BOX DRAWINGS VERTICAL SINGLE AND RIGHT DOUBLE
        case 0x255E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╟] BOX DRAWINGS VERTICAL DOUBLE AND RIGHT SINGLE
        case 0x255F:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(.one, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╠] BOX DRAWINGS DOUBLE VERTICAL AND RIGHT
        case 0x2560:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╡] BOX DRAWINGS VERTICAL SINGLE AND LEFT DOUBLE
        case 0x2561:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╢] BOX DRAWINGS VERTICAL DOUBLE AND LEFT SINGLE
        case 0x2562:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(.zero, .frac(1, 2)),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╣] BOX DRAWINGS DOUBLE VERTICAL AND LEFT
        case 0x2563:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╤] BOX DRAWINGS DOWN SINGLE AND HORIZONTAL DOUBLE
        case 0x2564:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(.frac(1, 2), .one),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╥] BOX DRAWINGS DOWN DOUBLE AND HORIZONTAL SINGLE
        case 0x2565:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╦] BOX DRAWINGS DOUBLE DOWN AND HORIZONTAL
        case 0x2566:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╧] BOX DRAWINGS UP SINGLE AND HORIZONTAL DOUBLE
        case 0x2567:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(.frac(1, 2), .zero),
                        .lineTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╨] BOX DRAWINGS UP DOUBLE AND HORIZONTAL SINGLE
        case 0x2568:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .frac(1, 2)
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╩] BOX DRAWINGS DOUBLE UP AND HORIZONTAL
        case 0x2569:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╪] BOX DRAWINGS VERTICAL SINGLE AND HORIZONTAL DOUBLE
        case 0x256A:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╫] BOX DRAWINGS VERTICAL DOUBLE AND HORIZONTAL SINGLE
        case 0x256B:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╬] BOX DRAWINGS DOUBLE VERTICAL AND HORIZONTAL
        case 0x256C:
            return .poly([
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(-1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .zero
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .zero,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(-1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .one,
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .fracWithOffset(1, 2, .mul(1))
                        ),
                        .lineTo(
                            .fracWithOffset(1, 2, .mul(1)),
                            .one
                        ),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╭] BOX DRAWINGS LIGHT ARC DOWN AND RIGHT
        case 0x256D:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(3, 4)),
                    .quadTo(
                        control: (.frac(1, 2), .frac(1, 2)),
                        to: (.frac(3, 4), .frac(1, 2))
                    ),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╮] BOX DRAWINGS LIGHT ARC DOWN AND LEFT
        case 0x256E:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(3, 4)),
                    .quadTo(
                        control: (.frac(1, 2), .frac(1, 2)),
                        to: (.frac(1, 4), .frac(1, 2))
                    ),
                    .lineTo(.zero, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╯] BOX DRAWINGS LIGHT ARC UP AND LEFT
        case 0x256F:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 4)),
                    .quadTo(
                        control: (.frac(1, 2), .frac(1, 2)),
                        to: (.frac(1, 4), .frac(1, 2))
                    ),
                    .lineTo(.zero, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╰] BOX DRAWINGS LIGHT ARC UP AND RIGHT
        case 0x2570:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 4)),
                    .quadTo(
                        control: (.frac(1, 2), .frac(1, 2)),
                        to: (.frac(3, 4), .frac(1, 2))
                    ),
                    .lineTo(.one, .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╱] BOX DRAWINGS LIGHT DIAGONAL UPPER RIGHT TO LOWER LEFT
        case 0x2571:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .zero),
                    .lineTo(.zero, .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╲] BOX DRAWINGS LIGHT DIAGONAL UPPER LEFT TO LOWER RIGHT
        case 0x2572:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .one),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╳] BOX DRAWINGS LIGHT DIAGONAL CROSS
        case 0x2573:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.one, .zero),
                        .lineTo(.zero, .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .zero),
                        .lineTo(.one, .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╴] BOX DRAWINGS LIGHT LEFT
        case 0x2574:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╵] BOX DRAWINGS LIGHT UP
        case 0x2575:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╶] BOX DRAWINGS LIGHT RIGHT
        case 0x2576:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╷] BOX DRAWINGS LIGHT DOWN
        case 0x2577:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outline
            )])
        // [╸] BOX DRAWINGS HEAVY LEFT
        case 0x2578:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [╹] BOX DRAWINGS HEAVY UP
        case 0x2579:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [╺] BOX DRAWINGS HEAVY RIGHT
        case 0x257A:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .frac(1, 2)),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [╻] BOX DRAWINGS HEAVY DOWN
        case 0x257B:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [╼] BOX DRAWINGS LIGHT LEFT AND HEAVY RIGHT
        case 0x257C:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╽] BOX DRAWINGS LIGHT UP AND HEAVY DOWN
        case 0x257D:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .div(-1))
                        ),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
            ])
        // [╾] BOX DRAWINGS HEAVY LEFT AND LIGHT RIGHT
        case 0x257E:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        // [╿] BOX DRAWINGS HEAVY UP AND LIGHT DOWN
        case 0x257F:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .frac(1, 2)),
                    ],
                    intensity: .full,
                    style: .outlineHeavy
                ),
                Poly(
                    path: [
                        .moveTo(
                            .frac(1, 2),
                            .fracWithOffset(1, 2, .div(-1))
                        ),
                        .lineTo(.frac(1, 2), .one),
                    ],
                    intensity: .full,
                    style: .outline
                ),
            ])
        default:
            return nil
        }
    }
}
