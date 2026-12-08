// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
// Copyright (c) 2018-Present Wez Furlong. MIT License; the full notice is in CustomGlyphModel.swift.

extension BlockKey {
    /// Progress bar chunks (U+EE00–U+EE05) and graph branch drawing (U+F5D0–U+F60D).
    static func progressAndBranches(_ codepoint: UInt32) -> BlockKey? {
        switch codepoint {
        // [] Progress chunk - left empty
        case 0xEE00:
            return .progress(.left)
        // [] Progress chunk - middle empty
        case 0xEE01:
            return .progress(.middle)
        // [] Progress chunk - right empty
        case 0xEE02:
            return .progress(.right)
        // [] Progress chunk - left full
        case 0xEE03:
            return .progress([.left, .full])
        // [] Progress chunk - middle full
        case 0xEE04:
            return .progress([.middle, .full])
        // [] Progress chunk - right full
        case 0xEE05:
            return .progress([.right, .full])
        // [] Branch drawing horizontal
        case 0xF5D0:
            return .branches(.horizontal)
        // [] Branch drawing vertical
        case 0xF5D1:
            return .branches(.vertical)
        // [] Branch drawing fade out to right
        case 0xF5D2:
            return .poly([Poly(
                path: [
                    .moveTo(.zero, .frac(1, 2)),
                    .lineTo(.frac(5, 30), .frac(1, 2)),
                    .moveTo(.frac(6, 30), .frac(1, 2)),
                    .lineTo(.frac(10, 30), .frac(1, 2)),
                    .moveTo(.frac(12, 30), .frac(1, 2)),
                    .lineTo(.frac(15, 30), .frac(1, 2)),
                    .moveTo(.frac(18, 30), .frac(1, 2)),
                    .lineTo(.frac(20, 30), .frac(1, 2)),
                    .moveTo(.frac(24, 30), .frac(1, 2)),
                    .lineTo(.frac(25, 30), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [] Branch drawing fade out to left
        case 0xF5D3:
            return .poly([Poly(
                path: [
                    .moveTo(.one, .frac(1, 2)),
                    .lineTo(.frac(30 - 5, 30), .frac(1, 2)),
                    .moveTo(.frac(30 - 6, 30), .frac(1, 2)),
                    .lineTo(.frac(30 - 10, 30), .frac(1, 2)),
                    .moveTo(.frac(30 - 12, 30), .frac(1, 2)),
                    .lineTo(.frac(30 - 15, 30), .frac(1, 2)),
                    .moveTo(.frac(30 - 18, 30), .frac(1, 2)),
                    .lineTo(.frac(30 - 20, 30), .frac(1, 2)),
                    .moveTo(.frac(30 - 24, 30), .frac(1, 2)),
                    .lineTo(.frac(30 - 25, 30), .frac(1, 2)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [] Branch drawing fade out to lower
        case 0xF5D4:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .zero),
                    .lineTo(.frac(1, 2), .frac(5, 30)),
                    .moveTo(.frac(1, 2), .frac(6, 30)),
                    .lineTo(.frac(1, 2), .frac(10, 30)),
                    .moveTo(.frac(1, 2), .frac(12, 30)),
                    .lineTo(.frac(1, 2), .frac(15, 30)),
                    .moveTo(.frac(1, 2), .frac(18, 30)),
                    .lineTo(.frac(1, 2), .frac(20, 30)),
                    .moveTo(.frac(1, 2), .frac(24, 30)),
                    .lineTo(.frac(1, 2), .frac(25, 30)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [] Branch drawing fade out to upper
        case 0xF5D5:
            return .poly([Poly(
                path: [
                    .moveTo(.frac(1, 2), .one),
                    .lineTo(.frac(1, 2), .frac(30 - 5, 30)),
                    .moveTo(.frac(1, 2), .frac(30 - 6, 30)),
                    .lineTo(.frac(1, 2), .frac(30 - 10, 30)),
                    .moveTo(.frac(1, 2), .frac(30 - 12, 30)),
                    .lineTo(.frac(1, 2), .frac(30 - 15, 30)),
                    .moveTo(.frac(1, 2), .frac(30 - 18, 30)),
                    .lineTo(.frac(1, 2), .frac(30 - 20, 30)),
                    .moveTo(.frac(1, 2), .frac(30 - 24, 30)),
                    .lineTo(.frac(1, 2), .frac(30 - 25, 30)),
                ],
                intensity: .full,
                style: .outlineHeavy
            )])
        // [] Branch drawing arc down and right
        case 0xF5D6:
            return .branches(.rightToDown)
        // [] Branch drawing arc down and left
        case 0xF5D7:
            return .branches(.leftToDown)
        // [] Branch drawing arc up and right
        case 0xF5D8:
            return .branches(.rightToUp)
        // [] Branch drawing arc up and left
        case 0xF5D9:
            return .branches(.leftToUp)
        // [] Branch drawing merge from lower and right
        case 0xF5DA:
            return .branches([.vertical, .rightToUp])
        // [] Branch drawing branch to upper and right
        case 0xF5DB:
            return .branches([.vertical, .rightToDown])
        // [] Branch drawing upper to right and lower to right
        case 0xF5DC:
            return .branches([.rightToUp, .rightToDown])
        // [] Branch drawing merge from left and down
        case 0xF5DD:
            return .branches([.vertical, .leftToUp])
        // [] Branch drawing branch to left and up
        case 0xF5DE:
            return .branches([.vertical, .leftToDown])
        // [] Branch drawing upper to left and lower to left
        case 0xF5DF:
            return .branches([.leftToUp, .leftToDown])
        // [] Branch drawing from left to right and left to down
        case 0xF5E0:
            return .branches([.horizontal, .leftToDown])
        // [] Branch drawing from right to left and right to down
        case 0xF5E1:
            return .branches([.horizontal, .rightToDown])
        // [] Branch drawing from down to left and down to right
        case 0xF5E2:
            return .branches([.leftToDown, .rightToDown])
        // [] Branch drawing from left to up and left to right
        case 0xF5E3:
            return .branches([.horizontal, .leftToUp])
        // [] Branch drawing from right to up and right to left
        case 0xF5E4:
            return .branches([.horizontal, .rightToUp])
        // [] Branch drawing from up to left and up to right
        case 0xF5E5:
            return .branches([.leftToUp, .rightToUp])
        // [] Branch drawing from up to left, up to right, and up to down
        case 0xF5E6:
            return .branches([.vertical, .leftToUp, .rightToUp])
        // [] Branch drawing from down to left, down to right, and down to up
        case 0xF5E7:
            return .branches([.vertical, .leftToDown, .rightToDown])
        // [] Branch drawing from left to right, left to up, and left to down
        case 0xF5E8:
            return .branches([.horizontal, .leftToUp, .leftToDown])
        // [] Branch drawing from right to left, right to up, and right to down
        case 0xF5E9:
            return .branches([.horizontal, .rightToDown, .rightToUp])
        // [] Branch drawing from up to down, up to left, and down to right
        case 0xF5EA:
            return .branches([.vertical, .leftToUp, .rightToDown])
        // [] Branch drawing from up to down, up to right, and down to left
        case 0xF5EB:
            return .branches([.vertical, .leftToDown, .rightToUp])
        // [] Branch drawing from left to right, left to up, and right to down
        case 0xF5EC:
            return .branches([.horizontal, .leftToUp, .rightToDown])
        // [] Branch drawing from left to right, left to down, and right to up
        case 0xF5ED:
            return .branches([.horizontal, .leftToDown, .rightToUp])
        // [] Branch drawing filled circle
        case 0xF5EE:
            return .branches(.circleFilled)
        // [] Branch drawing outline circle
        case 0xF5EF:
            return .branches(.circleOutline)
        // [] Branch drawing filled circle connected to right
        case 0xF5F0:
            return .branches([.circleFilled, .right])
        // [] Branch drawing outline circle connected to right
        case 0xF5F1:
            return .branches([.circleOutline, .right])
        // [] Branch drawing filled circle connected to left
        case 0xF5F2:
            return .branches([.circleFilled, .left])
        // [] Branch drawing outline circle connected to left
        case 0xF5F3:
            return .branches([.circleOutline, .left])
        // [] Branch drawing filled circle connected to left and right
        case 0xF5F4:
            return .branches([.circleFilled, .left, .right])
        // [] Branch drawing outline circle connected to left and right
        case 0xF5F5:
            return .branches([.circleOutline, .left, .right])
        // [] Branch drawing filled circle connected to down
        case 0xF5F6:
            return .branches([.circleFilled, .down])
        // [] Branch drawing outline circle connected to down
        case 0xF5F7:
            return .branches([.circleOutline, .down])
        // [] Branch drawing filled circle connected to up
        case 0xF5F8:
            return .branches([.circleFilled, .up])
        // [] Branch drawing outline circle connected to up
        case 0xF5F9:
            return .branches([.circleOutline, .up])
        // [] Branch drawing filled circle connected to up and down
        case 0xF5FA:
            return .branches([.circleFilled, .up, .down])
        // [] Branch drawing outline circle connected to up and down
        case 0xF5FB:
            return .branches([.circleOutline, .up, .down])
        // [] Branch drawing filled circle connected to right and down
        case 0xF5FC:
            return .branches([.circleFilled, .right, .down])
        // [] Branch drawing outline circle connected to right and down
        case 0xF5FD:
            return .branches([.circleOutline, .right, .down])
        // [] Branch drawing filled circle connected to left and down
        case 0xF5FE:
            return .branches([.circleFilled, .left, .down])
        // [] Branch drawing outline circle connected to left and down
        case 0xF5FF:
            return .branches([.circleOutline, .left, .down])
        // [] Branch drawing filled circle connected to right and up
        case 0xF600:
            return .branches([.circleFilled, .right, .up])
        // [] Branch drawing outline circle connected to right and up
        case 0xF601:
            return .branches([.circleOutline, .right, .up])
        // [] Branch drawing filled circle connected to left and up
        case 0xF602:
            return .branches([.circleFilled, .left, .up])
        // [] Branch drawing outline circle connected to left and up
        case 0xF603:
            return .branches([.circleOutline, .left, .up])
        // [] Branch drawing filled circle connected to right, up, and down
        case 0xF604:
            return .branches([.circleFilled, .right, .up, .down])
        // [] Branch drawing outline circle connected to right, up, and down
        case 0xF605:
            return .branches([.circleOutline, .right, .up, .down])
        // [] Branch drawing filled circle connected to left, up, and down
        case 0xF606:
            return .branches([.circleFilled, .left, .up, .down])
        // [] Branch drawing outline circle connected to left, up, and down
        case 0xF607:
            return .branches([.circleOutline, .left, .up, .down])
        // [] Branch drawing filled circle connected to left, right, and down
        case 0xF608:
            return .branches([.circleFilled, .left, .right, .down])
        // [] Branch drawing outline circle connected to left, right, and down
        case 0xF609:
            return .branches([.circleOutline, .left, .right, .down])
        // [] Branch drawing filled circle connected to left, right, and up
        case 0xF60A:
            return .branches([.circleFilled, .left, .right, .up])
        // [] Branch drawing outline circle connected to left, right, and up
        case 0xF60B:
            return .branches([.circleOutline, .left, .right, .up])
        // [] Branch drawing filled circle connected to left, right, up, and down
        case 0xF60C:
            return .branches(
                [.circleFilled, .left, .right, .up, .down]
            )
        // [] Branch drawing outline circle connected to left, right, up, and down
        case 0xF60D:
            return .branches(
                [.circleOutline, .left, .right, .up, .down]
            )
        default:
            return nil
        }
    }
}
