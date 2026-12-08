// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
// Copyright (c) 2018-Present Wez Furlong. MIT License; the full notice is in CustomGlyphModel.swift.

extension BlockKey {
    /// Symbols for Legacy Computing (U+1FB3C–U+1FBEF) and the quarter blocks
    /// U+1CEA0–U+1CEAB that match single octants.
    static func legacyComputing(_ codepoint: UInt32) -> BlockKey? {
        switch codepoint {
        // [𜺠] RIGHT HALF LOWER ONE QUARTER BLOCK (corresponds to OCTANT-8)
        case 0x1CEA0:
            return .octant(0b10000000)
        // [𜺣; EFT HALF LOWER ONE QUARTER BLOCK (corresponds to OCTANT-7)
        case 0x1CEA3:
            return .octant(0b01000000)
        // [𜺨] LEFT HALF UPPER ONE QUARTER BLOCK (corresponds to OCTANT-1)
        case 0x1CEA8:
            return .octant(0b00000001)
        // [𜺫] RIGHT HALF UPPER ONE QUARTER BLOCK (corresponds to OCTANT-2)
        case 0x1CEAB:
            return .octant(0b00000010)
        // [🯦] MIDDLE LEFT ONE QUARTER BLOCK (corresponds to OCTANT-35)
        case 0x1FBE6:
            return .octant(0b00010100)
        // [🯧] MIDDLE RIGHT ONE QUARTER BLOCK (corresponds to OCTANT-46)
        case 0x1FBE7:
            return .octant(0b00101000)
        // [🬼] LOWER LEFT BLOCK DIAGONAL LOWER MIDDLE LEFT TO LOWER CENTRE
        case 0x1FB3C:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(2, 3)),
                    .lineTo(.zero, .one),
                    .lineTo(.frac(1, 2), .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🬽] LOWER LEFT BLOCK DIAGONAL LOWER MIDDLE LEFT TO LOWER RIGHT
        case 0x1FB3D:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(2, 3)),
                    .lineTo(.zero, .one),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🬾] LOWER LEFT BLOCK DIAGONAL UPPER MIDDLE LEFT TO LOWER CENTRE
        case 0x1FB3E:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 3)),
                    .lineTo(.zero, .one),
                    .lineTo(.frac(1, 2), .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🬿] LOWER LEFT BLOCK DIAGONAL UPPER MIDDLE LEFT TO LOWER RIGHT
        case 0x1FB3F:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 3)),
                    .lineTo(.zero, .one),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭀] LOWER LEFT BLOCK DIAGONAL UPPER LEFT TO LOWER CENTRE
        case 0x1FB40:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.zero, .one),
                    .lineTo(.frac(1, 2), .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭁] LOWER RIGHT BLOCK DIAGONAL UPPER MIDDLE LEFT TO UPPER CENTRE
        case 0x1FB41:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭂] LOWER RIGHT BLOCK DIAGONAL UPPER MIDDLE LEFT TO UPPER RIGHT
        case 0x1FB42:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭃] LOWER RIGHT BLOCK DIAGONAL LOWER MIDDLE LEFT TO UPPER CENTRE
        case 0x1FB43:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭄] LOWER RIGHT BLOCK DIAGONAL LOWER MIDDLE LEFT TO UPPER RIGHT
        case 0x1FB44:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭅] LOWER RIGHT BLOCK DIAGONAL UPPER LEFT TO UPPER CENTRE
        case 0x1FB45:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭆] LOWER RIGHT BLOCK DIAGONAL LOWER MIDDLE LEFT TO UPPER MIDDLE RIGHT
        case 0x1FB46:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(2, 3)),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭇] LOWER RIGHT BLOCK DIAGONAL LOWER CENTRE TO LOWER MIDDLE RIGHT
        case 0x1FB47:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭈] LOWER RIGHT BLOCK DIAGONAL LOWER LEFT TO LOWER MIDDLE RIGHT
        case 0x1FB48:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .one),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭉] LOWER RIGHT BLOCK DIAGONAL LOWER CENTRE TO UPPER MIDDLE RIGHT
        case 0x1FB49:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭊] LOWER RIGHT BLOCK DIAGONAL LOWER LEFT TO UPPER MIDDLE RIGHT
        case 0x1FB4A:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .one),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭋] LOWER RIGHT BLOCK DIAGONAL LOWER CENTRE TO UPPER RIGHT
        case 0x1FB4B:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭌] LOWER LEFT BLOCK DIAGONAL UPPER CENTRE TO UPPER MIDDLE RIGHT
        case 0x1FB4C:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.frac(1, 2), .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭍] LOWER LEFT BLOCK DIAGONAL UPPER LEFT TO UPPER MIDDLE RIGHT
        case 0x1FB4D:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭎] LOWER LEFT BLOCK DIAGONAL UPPER CENTRE TO LOWER MIDDLE RIGHT
        case 0x1FB4E:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.frac(1, 2), .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭏] LOWER LEFT BLOCK DIAGONAL UPPER LEFT TO LOWER MIDDLE RIGHT
        case 0x1FB4F:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭐] LOWER LEFT BLOCK DIAGONAL UPPER CENTRE TO LOWER RIGHT
        case 0x1FB50:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.frac(1, 2), .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭑] LOWER LEFT BLOCK DIAGONAL UPPER MIDDLE LEFT TO LOWER MIDDLE RIGHT
        case 0x1FB51:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 3)),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭒] UPPER RIGHT BLOCK DIAGONAL LOWER MIDDLE LEFT TO LOWER CENTRE
        case 0x1FB52:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.frac(1, 2), .one),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭓] UPPER RIGHT BLOCK DIAGONAL LOWER MIDDLE LEFT TO LOWER RIGHT
        case 0x1FB53:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭔] UPPER RIGHT BLOCK DIAGONAL UPPER MIDDLE LEFT TO LOWER CENTRE
        case 0x1FB54:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.frac(1, 2), .one),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭕] UPPER RIGHT BLOCK DIAGONAL UPPER MIDDLE LEFT TO LOWER RIGHT
        case 0x1FB55:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭖] UPPER RIGHT BLOCK DIAGONAL UPPER LEFT TO LOWER CENTRE
        case 0x1FB56:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .lineTo(.frac(1, 2), .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭗] UPPER LEFT BLOCK DIAGONAL UPPER MIDDLE LEFT TO UPPER CENTRE
        case 0x1FB57:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.frac(1, 2), .zero),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭘] UPPER LEFT BLOCK DIAGONAL UPPER MIDDLE LEFT TO UPPER RIGHT
        case 0x1FB58:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭙] UPPER LEFT BLOCK DIAGONAL LOWER MIDDLE LEFT TO UPPER CENTRE
        case 0x1FB59:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.frac(1, 2), .zero),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭚] UPPER LEFT BLOCK DIAGONAL LOWER MIDDLE LEFT TO UPPER RIGHT
        case 0x1FB5A:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭛] UPPER LEFT BLOCK DIAGONAL LOWER LEFT TO UPPER CENTRE
        case 0x1FB5B:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.frac(1, 2), .zero),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭜] UPPER LEFT BLOCK DIAGONAL LOWER MIDDLE LEFT TO UPPER MIDDLE RIGHT
        case 0x1FB5C:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.zero, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭝] UPPER LEFT BLOCK DIAGONAL LOWER CENTRE TO LOWER MIDDLE RIGHT
        case 0x1FB5D:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.frac(1, 2), .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭞] UPPER LEFT BLOCK DIAGONAL LOWER LEFT TO LOWER MIDDLE RIGHT
        case 0x1FB5E:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭟] UPPER LEFT BLOCK DIAGONAL LOWER CENTRE TO UPPER MIDDLE RIGHT
        case 0x1FB5F:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.frac(1, 2), .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭠] UPPER LEFT BLOCK DIAGONAL LOWER LEFT TO UPPER MIDDLE RIGHT
        case 0x1FB60:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭡] UPPER LEFT BLOCK DIAGONAL LOWER CENTRE TO UPPER RIGHT
        case 0x1FB61:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.frac(1, 2), .one),
                    .lineTo(.zero, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭢] UPPER RIGHT BLOCK DIAGONAL UPPER CENTRE TO UPPER MIDDLE RIGHT
        case 0x1FB62:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭣] UPPER RIGHT BLOCK DIAGONAL UPPER LEFT TO UPPER MIDDLE RIGHT
        case 0x1FB63:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭤] UPPER RIGHT BLOCK DIAGONAL UPPER CENTRE TO LOWER MIDDLE RIGHT
        case 0x1FB64:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭥] UPPER RIGHT BLOCK DIAGONAL UPPER LEFT TO LOWER MIDDLE RIGHT
        case 0x1FB65:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭦] UPPER RIGHT BLOCK DIAGONAL UPPER CENTRE TO LOWER RIGHT
        case 0x1FB66:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .one),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭧] UPPER RIGHT BLOCK DIAGONAL UPPER MIDDLE LEFT TO LOWER MIDDLE RIGHT
        case 0x1FB67:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .zero),
                    .lineTo(.one, .zero),
                    .lineTo(.one, .frac(2, 3)),
                    .lineTo(.zero, .frac(1, 3)),
                    .close,
                ],
                intensity: .full,
                style: .fill
            )])
        // [🭨] UPPER AND RIGHT AND LOWER TRIANGULAR THREE QUARTERS BLOCK
        case 0x1FB68:
            return .triangles(
                [.upper, .right, .lower],
                .full
            )
        // [🭩] LEFT AND LOWER AND RIGHT TRIANGULAR THREE QUARTERS BLOCK
        case 0x1FB69:
            return .triangles(
                [.left, .lower, .right],
                .full
            )
        // [🭪] UPPER AND LEFT AND LOWER TRIANGULAR THREE QUARTERS BLOCK
        case 0x1FB6A:
            return .triangles(
                [.upper, .left, .lower],
                .full
            )
        // [🭫] LEFT AND UPPER AND RIGHT TRIANGULAR THREE QUARTERS BLOCK
        case 0x1FB6B:
            return .triangles(
                [.left, .upper, .right],
                .full
            )
        // [🭬] LEFT TRIANGULAR ONE QUARTER BLOCK
        case 0x1FB6C:
            return .triangles(.left, .full)
        // [🭭] UPPER TRIANGULAR ONE QUARTER BLOCK
        case 0x1FB6D:
            return .triangles(.upper, .full)
        // [🭮] RIGHT TRIANGULAR ONE QUARTER BLOCK
        case 0x1FB6E:
            return .triangles(.right, .full)
        // [🭯] LOWER TRIANGULAR ONE QUARTER BLOCK
        case 0x1FB6F:
            return .triangles(.lower, .full)
        // [🭰] VERTICAL ONE EIGHTH BLOCK-2
        case 0x1FB70:
            return .blocks([.verticalBlock(1, 2)])
        // [🭱] VERTICAL ONE EIGHTH BLOCK-3
        case 0x1FB71:
            return .blocks([.verticalBlock(2, 3)])
        // [🭲] VERTICAL ONE EIGHTH BLOCK-4
        case 0x1FB72:
            return .blocks([.verticalBlock(3, 4)])
        // [🭳] VERTICAL ONE EIGHTH BLOCK-5
        case 0x1FB73:
            return .blocks([.verticalBlock(4, 5)])
        // [🭴] VERTICAL ONE EIGHTH BLOCK-6
        case 0x1FB74:
            return .blocks([.verticalBlock(5, 6)])
        // [🭵] VERTICAL ONE EIGHTH BLOCK-7
        case 0x1FB75:
            return .blocks([.verticalBlock(6, 7)])
        // [🭶] HORIZONTAL ONE EIGHTH BLOCK-2
        case 0x1FB76:
            return .blocks([.horizontalBlock(1, 2)])
        // [🭷] HORIZONTAL ONE EIGHTH BLOCK-3
        case 0x1FB77:
            return .blocks([.horizontalBlock(2, 3)])
        // [🭸] HORIZONTAL ONE EIGHTH BLOCK-4
        case 0x1FB78:
            return .blocks([.horizontalBlock(3, 4)])
        // [🭹] HORIZONTAL ONE EIGHTH BLOCK-5
        case 0x1FB79:
            return .blocks([.horizontalBlock(4, 5)])
        // [🭺] HORIZONTAL ONE EIGHTH BLOCK-6
        case 0x1FB7A:
            return .blocks([.horizontalBlock(5, 6)])
        // [🭻] HORIZONTAL ONE EIGHTH BLOCK-7
        case 0x1FB7B:
            return .blocks([.horizontalBlock(6, 7)])
        // [🭼] Left and lower one eighth block
        case 0x1FB7C:
            return .blocks([.leftBlock(1), .lowerBlock(1)])
        // [🭽] Left and upper one eighth block
        case 0x1FB7D:
            return .blocks([.leftBlock(1), .upperBlock(1)])
        // [🭾] Right and upper one eighth block
        case 0x1FB7E:
            return .blocks([.rightBlock(1), .upperBlock(1)])
        // [🭿] Right and lower one eighth block
        case 0x1FB7F:
            return .blocks([.rightBlock(1), .lowerBlock(1)])
        // [🮀] UPPER AND LOWER ONE EIGHTH BLOCK
        case 0x1FB80:
            return .blocks([.upperBlock(1), .lowerBlock(1)])
        // [🮁] HORIZONTAL ONE EIGHTH BLOCK-1358
        case 0x1FB81:
            return .blocks([
                .upperBlock(1),
                .horizontalBlock(2, 3),
                .horizontalBlock(4, 5),
                .lowerBlock(1),
            ])
        // [🮂] Upper One Quarter Block
        case 0x1FB82:
            return .blocks([.upperBlock(2)])
        // [🮃] Upper three eighths block
        case 0x1FB83:
            return .blocks([.upperBlock(3)])
        // [🮄] Upper five eighths block
        case 0x1FB84:
            return .blocks([.upperBlock(5)])
        // [🮅] Upper three quarters block
        case 0x1FB85:
            return .blocks([.upperBlock(6)])
        // [🮆] Upper seven eighths block
        case 0x1FB86:
            return .blocks([.upperBlock(7)])
        // [🮇] Right One Quarter Block
        case 0x1FB87:
            return .blocks([.rightBlock(2)])
        // [🮈] Right three eighths block
        case 0x1FB88:
            return .blocks([.rightBlock(3)])
        // [🮉] Right five eighths block
        case 0x1FB89:
            return .blocks([.rightBlock(5)])
        // [🮊] Right three quarters block
        case 0x1FB8A:
            return .blocks([.rightBlock(6)])
        // [🮋] Right seven eighths block
        case 0x1FB8B:
            return .blocks([.rightBlock(7)])
        // [🮌] LEFT HALF MEDIUM SHADE
        case 0x1FB8C:
            return .blocks([.custom(0, 4, 0, 8, .medium)])
        // [🮍] RIGHT HALF MEDIUM SHADE
        case 0x1FB8D:
            return .blocks([.custom(4, 8, 0, 8, .medium)])
        // [🮎] UPPER HALF MEDIUM SHADE
        case 0x1FB8E:
            return .blocks([.custom(0, 8, 0, 4, .medium)])
        // [🮏] LOWER HALF MEDIUM SHADE
        case 0x1FB8F:
            return .blocks([.custom(0, 8, 4, 8, .medium)])
        // [🮐] INVERSE MEDIUM SHADE
        case 0x1FB90:
            return .blocks([.custom(0, 8, 0, 8, .medium)])
        // [🮑] UPPER HALF BLOCK AND LOWER HALF INVERSE MEDIUM SHADE
        case 0x1FB91:
            return .blocks([
                .upperBlock(4),
                .custom(0, 8, 4, 8, .medium),
            ])
        // [🮒] UPPER HALF INVERSE MEDIUM SHADE AND LOWER HALF BLOCK
        case 0x1FB92:
            return .blocks([
                .custom(0, 8, 0, 4, .medium),
                .lowerBlock(4),
            ])
        // [🮓] LEFT HALF BLOCK AND RIGHT HALF INVERSE MEDIUM SHADE
        // U+1FB93 is unassigned in Unicode; WezTerm draws the pattern its name implies.
        case 0x1FB93:
            return .blocks([
                .leftBlock(4),
                .custom(4, 8, 0, 8, .medium),
            ])
        // [🮔] LEFT HALF INVERSE MEDIUM SHADE AND RIGHT HALF BLOCK
        case 0x1FB94:
            return .blocks([
                .custom(0, 4, 0, 8, .medium),
                .rightBlock(4),
            ])
        // [🮕] CHECKER BOARD FILL
        case 0x1FB95:
            return .blocks([
                .custom(0, 2, 0, 2, .full),
                .custom(0, 2, 4, 6, .full),
                .custom(2, 4, 2, 4, .full),
                .custom(2, 4, 6, 8, .full),
                .custom(4, 6, 0, 2, .full),
                .custom(4, 6, 4, 6, .full),
                .custom(6, 8, 2, 4, .full),
                .custom(6, 8, 6, 8, .full),
            ])
        // [🮖] INVERSE CHECKER BOARD FILL
        case 0x1FB96:
            return .blocks([
                .custom(0, 2, 2, 4, .full),
                .custom(0, 2, 6, 8, .full),
                .custom(2, 4, 0, 2, .full),
                .custom(2, 4, 4, 6, .full),
                .custom(4, 6, 2, 4, .full),
                .custom(4, 6, 6, 8, .full),
                .custom(6, 8, 0, 2, .full),
                .custom(6, 8, 4, 6, .full),
            ])
        // [🮗] HEAVY HORIZONTAL FILL
        case 0x1FB97:
            return .blocks([.horizontalBlock(2, 4), .horizontalBlock(6, 8)])
        // [🮘] UPPER LEFT TO LOWER RIGHT FILL
        // Approximate: the stripes are fixed fractions of the cell, so they need not tile seamlessly.
        case 0x1FB98:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 10)),
                        .lineTo(.frac(1, 6), .zero),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(3, 10)),
                        .lineTo(.frac(3, 6), .zero),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(5, 10)),
                        .lineTo(.frac(5, 6), .zero),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(7, 10)),
                        .lineTo(.one, .frac(1, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(9, 10)),
                        .lineTo(.one, .frac(3, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 6), .one),
                        .lineTo(.one, .frac(5, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 6), .one),
                        .lineTo(.one, .frac(7, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.frac(5, 6), .one),
                        .lineTo(.one, .frac(9, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
            ])
        // [🮙] UPPER RIGHT TO LOWER LEFT FILL
        // Approximate: the stripes are fixed fractions of the cell, so they need not tile seamlessly.
        case 0x1FB99:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.one, .frac(1, 10)),
                        .lineTo(.frac(5, 6), .zero),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(3, 10)),
                        .lineTo(.frac(3, 6), .zero),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(5, 10)),
                        .lineTo(.frac(1, 6), .zero),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(7, 10)),
                        .lineTo(.zero, .frac(1, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.one, .frac(9, 10)),
                        .lineTo(.zero, .frac(3, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.frac(5, 6), .one),
                        .lineTo(.zero, .frac(5, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.frac(3, 6), .one),
                        .lineTo(.zero, .frac(7, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
                Poly(
                    path: [
                        .moveTo(.frac(1, 6), .one),
                        .lineTo(.zero, .frac(9, 10)),
                        .close,
                    ],
                    intensity: .full,
                    style: .outlineThin
                ),
            ])
        // [🮚] UPPER AND LOWER TRIANGULAR HALF BLOCK
        case 0x1FB9A:
            return .triangles([.upper, .lower], .full)
        // [🮛] LEFT AND RIGHT TRIANGULAR HALF BLOCK
        case 0x1FB9B:
            return .triangles([.left, .right], .full)
        // [🮜] UPPER UPPER LEFT TRIANGULAR MEDIUM SHADE
        case 0x1FB9C:
            return .triangles([.left, .upper], .medium)
        // [🮝] UPPER RIGHT TRIANGULAR MEDIUM SHADE
        case 0x1FB9D:
            return .triangles([.right, .upper], .medium)
        // [🮞] LOWER RIGHT TRIANGULAR MEDIUM SHADE
        case 0x1FB9E:
            return .triangles([.right, .lower], .medium)
        // [🮟] LOWER LEFT TRIANGULAR MEDIUM SHADE
        case 0x1FB9F:
            return .triangles([.left, .lower], .medium)
        // [🮠] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE LEFT
        case 0x1FBA0:
            return .cellDiagonals(.upperLeft)
        // [🮡] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE RIGHT
        case 0x1FBA1:
            return .cellDiagonals(.upperRight)
        // [🮢] BOX DRAWINGS LIGHT DIAGONAL MIDDLE LEFT TO LOWER CENTRE
        case 0x1FBA2:
            return .cellDiagonals(.lowerLeft)
        // [🮣] BOX DRAWINGS LIGHT DIAGONAL MIDDLE RIGHT TO LOWER CENTRE
        case 0x1FBA3:
            return .cellDiagonals(.lowerRight)
        // [🮤] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE LEFT TO LOWER CENTRE
        case 0x1FBA4:
            return .cellDiagonals([.upperLeft, .lowerLeft])
        // [🮥] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE RIGHT TO LOWER CENTRE
        case 0x1FBA5:
            return .cellDiagonals([.upperRight, .lowerRight])
        // [🮦] BOX DRAWINGS LIGHT DIAGONAL MIDDLE LEFT TO LOWER CENTRE TO MIDDLE RIGHT
        case 0x1FBA6:
            return .cellDiagonals([.lowerLeft, .lowerRight])
        // [🮧] BOX DRAWINGS LIGHT DIAGONAL MIDDLE LEFT TO UPPER CENTRE TO MIDDLE RIGHT
        case 0x1FBA7:
            return .cellDiagonals([.upperLeft, .upperRight])
        // [🮨] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE LEFT AND MIDDLE RIGHT TO LOWER CENTRE
        case 0x1FBA8:
            return .cellDiagonals([.upperLeft, .lowerRight])
        // [🮩] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE RIGHT AND MIDDLE LEFT TO LOWER CENTRE
        case 0x1FBA9:
            return .cellDiagonals([.upperRight, .lowerLeft])
        // [🮪] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE RIGHT TO LOWER CENTRE TO MIDDLE LEFT
        case 0x1FBAA:
            return .cellDiagonals(
                [.upperRight, .lowerLeft, .lowerRight]
            )
        // [🮫] BOX DRAWINGS LIGHT DIAGONAL UPPER CENTRE TO MIDDLE LEFT TO LOWER CENTRE TO MIDDLE RIGHT
        case 0x1FBAB:
            return .cellDiagonals(
                [.upperLeft, .lowerLeft, .lowerRight]
            )
        // [🮬] BOX DRAWINGS LIGHT DIAGONAL MIDDLE LEFT TO UPPER CENTRE TO MIDDLE RIGHT TO LOWER CENTRE
        case 0x1FBAC:
            return .cellDiagonals(
                [.upperLeft, .upperRight, .lowerRight]
            )
        // [🮭] BOX DRAWINGS LIGHT DIAGONAL MIDDLE RIGHT TO UPPER CENTRE TO MIDDLE LEFT TO LOWER CENTRE
        case 0x1FBAD:
            return .cellDiagonals(
                [.upperLeft, .upperRight, .lowerLeft]
            )
        // [🮮] BOX DRAWINGS LIGHT DIAGONAL DIAMOND
        case 0x1FBAE:
            return .cellDiagonals(
                [.upperLeft, .upperRight, .lowerLeft, .lowerRight]
            )
        // [🮯] BOX DRAWINGS LIGHT HORIZONTAL WITH VERTICAL STROKE
        case 0x1FBAF:
            return .poly([
                Poly(
                    path: [
                        .moveTo(.frac(1, 2), .zero),
                        .lineTo(.frac(1, 2), .one),
                        .close,
                    ],
                    intensity: .full,
                    style: .outline
                ),
                Poly(
                    path: [
                        .moveTo(.zero, .frac(1, 2)),
                        .lineTo(.one, .frac(1, 2)),
                        .close,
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
