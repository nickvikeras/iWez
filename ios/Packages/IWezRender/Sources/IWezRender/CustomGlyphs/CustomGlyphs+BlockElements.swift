// Ported from wezterm-gui/src/customglyph.rs at b09b56c29 (WezTerm, https://github.com/wezterm/wezterm).
// Copyright (c) 2018-Present Wez Furlong. MIT License; the full notice is in CustomGlyphModel.swift.

extension BlockKey {
    /// Block elements (U+2580–U+259F).
    static func blockElements(_ codepoint: UInt32) -> BlockKey? {
        switch codepoint {
        // [▀] UPPER HALF BLOCK
        case 0x2580:
            return .blocks([.upperBlock(4)])
        // [▁] LOWER 1 EIGHTH BLOCK
        case 0x2581:
            return .blocks([.lowerBlock(1)])
        // [▂] LOWER 2 EIGHTHS BLOCK
        case 0x2582:
            return .blocks([.lowerBlock(2)])
        // [▃] LOWER 3 EIGHTHS BLOCK
        case 0x2583:
            return .blocks([.lowerBlock(3)])
        // [▄] LOWER 4 EIGHTHS BLOCK
        case 0x2584:
            return .blocks([.lowerBlock(4)])
        // [▅] LOWER 5 EIGHTHS BLOCK
        case 0x2585:
            return .blocks([.lowerBlock(5)])
        // [▆] LOWER 6 EIGHTHS BLOCK
        case 0x2586:
            return .blocks([.lowerBlock(6)])
        // [▇] LOWER 7 EIGHTHS BLOCK
        case 0x2587:
            return .blocks([.lowerBlock(7)])
        // [█] FULL BLOCK
        case 0x2588:
            return .blocks([.custom(0, 8, 0, 8, .full)])
        // [▉] LEFT 7 EIGHTHS BLOCK
        case 0x2589:
            return .blocks([.leftBlock(7)])
        // [▊] LEFT 6 EIGHTHS BLOCK
        case 0x258A:
            return .blocks([.leftBlock(6)])
        // [▋] LEFT 5 EIGHTHS BLOCK
        case 0x258B:
            return .blocks([.leftBlock(5)])
        // [▌] LEFT 4 EIGHTHS BLOCK
        case 0x258C:
            return .blocks([.leftBlock(4)])
        // [▍] LEFT 3 EIGHTHS BLOCK
        case 0x258D:
            return .blocks([.leftBlock(3)])
        // [▎] LEFT 2 EIGHTHS BLOCK
        case 0x258E:
            return .blocks([.leftBlock(2)])
        // [▏] LEFT 1 EIGHTHS BLOCK
        case 0x258F:
            return .blocks([.leftBlock(1)])
        // [▐] RIGHT HALF BLOCK
        case 0x2590:
            return .blocks([.rightBlock(4)])
        // [░] LIGHT SHADE
        case 0x2591:
            return .blocks([.custom(0, 8, 0, 8, .light)])
        // [▒] MEDIUM SHADE
        case 0x2592:
            return .blocks([.custom(0, 8, 0, 8, .medium)])
        // [▓] DARK SHADE
        case 0x2593:
            return .blocks([.custom(0, 8, 0, 8, .dark)])
        // [▔] UPPER ONE EIGHTH BLOCK
        case 0x2594:
            return .blocks([.upperBlock(1)])
        // [▕] RIGHT ONE EIGHTH BLOCK
        case 0x2595:
            return .blocks([.rightBlock(1)])
        // [▖] QUADRANT LOWER LEFT
        case 0x2596:
            return .blocks([.quadrantLL])
        // [▗] QUADRANT LOWER RIGHT
        case 0x2597:
            return .blocks([.quadrantLR])
        // [▘] QUADRANT UPPER LEFT
        case 0x2598:
            return .blocks([.quadrantUL])
        // [▙] QUADRANT UPPER LEFT AND LOWER LEFT AND LOWER RIGHT
        case 0x2599:
            return .blocks([.quadrantUL, .quadrantLL, .quadrantLR])
        // [▚] QUADRANT UPPER LEFT AND LOWER RIGHT
        case 0x259A:
            return .blocks([.quadrantUL, .quadrantLR])
        // [▛] QUADRANT UPPER LEFT AND UPPER RIGHT AND LOWER LEFT
        case 0x259B:
            return .blocks([.quadrantUL, .quadrantUR, .quadrantLL])
        // [▜] QUADRANT UPPER LEFT AND UPPER RIGHT AND LOWER RIGHT
        case 0x259C:
            return .blocks([.quadrantUL, .quadrantUR, .quadrantLR])
        // [▝] QUADRANT UPPER RIGHT
        case 0x259D:
            return .blocks([.quadrantUR])
        // [▞] QUADRANT UPPER RIGHT AND LOWER LEFT
        case 0x259E:
            return .blocks([.quadrantUR, .quadrantLL])
        // [▟] QUADRANT UPPER RIGHT AND LOWER LEFT AND LOWER RIGHT
        case 0x259F:
            return .blocks([.quadrantUR, .quadrantLL, .quadrantLR])
        default:
            return nil
        }
    }
}
