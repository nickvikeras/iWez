import Foundation
import IWezRender
import SwiftUI
import Testing
@testable import IWezUI

@Suite struct ReaderReflowTests {
    // MARK: Fixtures

    /// A run of plain cells: one cell per scalar, `wide` doubling each cell's columns.
    private static func run(
        _ text: String, fg: UInt32 = PaneFrame.colorDefault, bg: UInt32 = PaneFrame.colorDefault, attrs: UInt16 = 0,
        wide: Bool = false, clusters: [String]? = nil
    ) -> (String, PaneFrame.Run) {
        let cells = clusters?.count ?? text.unicodeScalars.count
        let width = wide ? 2 : 1
        return (text, PaneFrame.Run(
            bytes: UInt16(text.utf8.count), cols: UInt16(cells * width), fg: fg, bg: bg, ulColor: 0,
            attrs: attrs | (wide ? PaneFrame.attrWide : 0) | (clusters == nil ? 0 : PaneFrame.attrClusters), link: 0,
            clusters: clusters.map { $0.map { UInt8($0.utf8.count) } }))
    }

    private static func row(_ stableRow: Int64, wrapped: Bool = false, _ runs: (String, PaneFrame.Run)...) -> PaneFrame.Row {
        PaneFrame.Row(
            row: stableRow, bits: wrapped ? PaneFrame.rowWrapped : 0, text: runs.map(\.0).joined(), runs: runs.map(\.1))
    }

    private static func plain(_ stableRow: Int64, _ text: String, wrapped: Bool = false) -> PaneFrame.Row {
        text.isEmpty ? PaneFrame.Row(row: stableRow, bits: wrapped ? PaneFrame.rowWrapped : 0, text: "", runs: [])
            : row(stableRow, wrapped: wrapped, run(text))
    }

    private static func frame(
        flags: UInt8 = PaneFrame.frameFull, cols: UInt16 = 10, rows: UInt16 = 4, top: Int64 = 100,
        scrollbackTop: Int64 = 0, modeBits: UInt8 = 0, data: [PaneFrame.Row]
    ) -> PaneFrame {
        PaneFrame(
            pane: 7, seq: 1, flags: flags, cols: cols, rows: rows, top: top, cursorX: 0, cursorRow: top,
            cursorVisible: true, cursorShape: 0, modeBits: modeBits, layoutEpoch: 1, scrollbackTop: scrollbackTop,
            inputSerial: 0, invalidations: [], rowsData: data)
    }

    private static func store(_ frames: PaneFrame...) -> PaneRowStore {
        var store = PaneRowStore()
        for frame in frames { store.apply(frame) }
        return store
    }

    private static func texts(_ store: PaneRowStore, from lowest: Int64 = .min) -> [String] {
        var reflow = ReaderReflow(palette: .default)
        return reflow.lines(store, from: lowest).lines.map { String($0.text.characters) }
    }

    private static func rgb(_ color: Color?) -> UInt32? {
        guard let resolved = color?.resolve(in: EnvironmentValues()) else { return nil }
        func channel(_ value: Float) -> UInt32 { UInt32((value * 255).rounded()) }
        return channel(resolved.red) << 16 | channel(resolved.green) << 8 | channel(resolved.blue)
    }

    // MARK: Reflow

    @Test func wrappedRowsJoinIntoOneLineAndAnUnwrappedRowEndsIt() {
        let store = Self.store(Self.frame(data: [
            Self.plain(100, "abcdefghij", wrapped: true),
            Self.plain(101, "klmnopqrst", wrapped: true),
            Self.plain(102, "uv"),
            Self.plain(103, "next"),
        ]))
        var reflow = ReaderReflow(palette: .default)
        let lines = reflow.lines(store, from: 0).lines
        #expect(lines.map { String($0.text.characters) } == ["abcdefghijklmnopqrstuv", "next"])
        #expect(lines.map(\.firstRow) == [100, 103])
    }

    @Test func aBlankAtTheWrapPointSurvivesAndTrailingBlanksAreTrimmed() {
        // "hello world" wrapped at the space: the frame trimmed the row's last cell.
        let store = Self.store(Self.frame(cols: 6, data: [
            Self.plain(100, "hello", wrapped: true),
            Self.row(101, Self.run("wor"), Self.run("   ", bg: PaneFrame.colorIndex(1))),
            Self.plain(102, "x"),
        ]))
        #expect(Self.texts(store) == ["hello wor", "x"])
    }

    @Test func aWideCellThatDidNotFitAddsNoBlankAtTheJoin() {
        // 5 columns: two wide cells fill 4, the third moves to the next row, leaving column 4 empty.
        let store = Self.store(Self.frame(cols: 5, data: [
            Self.row(100, wrapped: true, Self.run("漢字", wide: true)),
            Self.row(101, Self.run("語", wide: true), Self.run("!")),
        ]))
        #expect(Self.texts(store) == ["漢字語!"])
    }

    @Test func wideCellsAppearOnceAndClustersStayWhole() {
        let clusters = ["e\u{301}", "👍🏽"]
        let store = Self.store(Self.frame(cols: 12, data: [
            Self.row(
                100, Self.run("漢字", wide: true), Self.run("e\u{301}👍🏽", clusters: clusters),
                Self.run("🙂", wide: true)),
        ]))
        let line = Self.texts(store)
        #expect(line == ["漢字e\u{301}👍🏽🙂"])
        #expect(line.first.map { Array($0) } == ["漢", "字", "e\u{301}", "👍🏽", "🙂"])
    }

    @Test func aMissingRowEndsTheWrappedLineBeforeItAndReadsAsAnEmptyLine() {
        // The FULL frame does not carry row 101, so the viewport has no row there.
        let store = Self.store(Self.frame(cols: 4, data: [
            Self.plain(100, "abcd", wrapped: true),
            Self.plain(102, "x"),
        ]))
        var reflow = ReaderReflow(palette: .default)
        let lines = reflow.lines(store, from: 0).lines
        #expect(lines.map { String($0.text.characters) } == ["abcd", "", "x"])
        #expect(lines.map(\.firstRow) == [100, 101, 102])
    }

    @Test func blankRowsStayAsEmptyLinesAndBlankRowsAtTheBottomAreDropped() {
        let store = Self.store(Self.frame(rows: 5, data: [
            Self.plain(100, "one"),
            Self.plain(101, ""),
            Self.plain(102, "   "),
            Self.plain(103, "two"),
            Self.plain(104, ""),
        ]))
        #expect(Self.texts(store) == ["one", "", "", "two"])
    }

    @Test func aLongLineSpansScrollbackAndViewport() {
        var store = Self.store(Self.frame(cols: 4, rows: 2, top: 100, scrollbackTop: 90, data: [
            Self.plain(100, "ijkl", wrapped: true),
            Self.plain(101, "mn"),
        ]))
        store.apply(Self.frame(flags: PaneFrame.frameScrollback, cols: 4, rows: 2, top: 100, scrollbackTop: 90, data: [
            Self.plain(97, "zz"),
            Self.plain(98, "abcd", wrapped: true),
            Self.plain(99, "efgh", wrapped: true),
        ]))
        var reflow = ReaderReflow(palette: .default)
        let lines = reflow.lines(store, from: 90).lines
        #expect(lines.map { String($0.text.characters) } == ["zz", "abcdefghijklmn"])
        #expect(lines.map(\.firstRow) == [97, 98])

        // A lowest row inside the line still starts the line at its first cached row.
        #expect(Self.texts(store, from: 99) == ["abcdefghijklmn"])
    }

    @Test func colorsAndAttributesCoverTheirRunsAcrossTheJoin() throws {
        let palette = TerminalPalette.default
        let bold = PaneFrame.attrBold
        let italicUnderline = PaneFrame.attrItalic | (1 << PaneFrame.attrUnderlineShift)
        let store = Self.store(Self.frame(cols: 6, data: [
            Self.row(100, wrapped: true, Self.run("ab"), Self.run("cdef", fg: PaneFrame.colorIndex(1), attrs: bold)),
            Self.row(
                101, Self.run("gh", fg: PaneFrame.colorRGB(0x12, 0x34, 0x56), bg: PaneFrame.colorIndex(4), attrs: italicUnderline)),
        ]))
        var reflow = ReaderReflow(palette: palette)
        let text = try #require(reflow.lines(store, from: 0).lines.first).text
        #expect(String(text.characters) == "abcdefgh")

        struct Span: Equatable {
            var text: String
            var fg: UInt32?
            var bg: UInt32?
            var intent: InlinePresentationIntent?
            var underlined: Bool
        }
        let spans = text.runs.map { run in
            Span(
                text: String(text[run.range].characters),
                fg: Self.rgb(run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self]),
                bg: Self.rgb(run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self]),
                intent: run.inlinePresentationIntent,
                underlined: run[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] != nil)
        }
        #expect(spans == [
            Span(text: "ab", fg: palette.fg, bg: nil, intent: nil, underlined: false),
            // Bold brightens palette red to bright red, like the renderer.
            Span(text: "cdef", fg: palette.colors[9], bg: nil, intent: .stronglyEmphasized, underlined: false),
            Span(text: "gh", fg: 0x123456, bg: palette.colors[4], intent: .emphasized, underlined: true),
        ])
    }

    @Test func reverseVideoSwapsTheDefaultColors() throws {
        let palette = TerminalPalette.default
        let store = Self.store(Self.frame(modeBits: PaneFrame.modeReverseVideo, data: [Self.plain(100, "x")]))
        var reflow = ReaderReflow(palette: palette)
        let run = try #require(reflow.lines(store, from: 0).lines.first?.text.runs.first)
        #expect(Self.rgb(run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self]) == palette.bg)
    }

    @Test func unchangedRowsReportNoChangeAndAnEditedRowDoes() {
        var store = Self.store(Self.frame(data: [Self.plain(100, "a"), Self.plain(101, "b")]))
        var reflow = ReaderReflow(palette: .default)
        #expect(reflow.lines(store, from: 0).changed)
        #expect(!reflow.lines(store, from: 0).changed)
        store.apply(Self.frame(data: [Self.plain(100, "a"), Self.plain(101, "bc")]))
        let next = reflow.lines(store, from: 0)
        #expect(next.changed)
        #expect(next.lines.map { String($0.text.characters) } == ["a", "bc"])
    }

    // MARK: Fetch plan

    @Test func theFetchAsksForTheCapWhenNothingAboveTheViewportIsCached() {
        let store = Self.store(Self.frame(top: 5_000, scrollbackTop: 0, data: [Self.plain(5_000, "x")]))
        let lowest = ReaderReflow.lowestRow(store)
        #expect(lowest == 3_000)
        #expect(ReaderReflow.missingRows(store, from: lowest)! == (5_000, 2_000))
    }

    @Test func theFetchStopsAtTheServersOldestRow() {
        let store = Self.store(Self.frame(top: 300, scrollbackTop: 120, data: [Self.plain(300, "x")]))
        let lowest = ReaderReflow.lowestRow(store)
        #expect(lowest == 120)
        #expect(ReaderReflow.missingRows(store, from: lowest)! == (300, 180))
    }

    @Test func theFetchAsksOnlyForTheRowsMissingBetweenCachedRuns() {
        var store = Self.store(Self.frame(top: 3_000, scrollbackTop: 0, data: [Self.plain(3_000, "x")]))
        // Cached: 1_000..<1_010 (the lowest rows shown) and 2_900..<3_000 (just above the viewport).
        store.apply(Self.frame(
            flags: PaneFrame.frameScrollback, top: 3_000, scrollbackTop: 0,
            data: (1_000..<1_010).map { Self.plain($0, "old") } + (2_900..<3_000).map { Self.plain($0, "new") }))
        let lowest = ReaderReflow.lowestRow(store)
        #expect(lowest == 1_000)
        #expect(ReaderReflow.missingRows(store, from: lowest)! == (2_900, 1_890))
        #expect(ReaderReflow.cachedRowsAbove(store, from: lowest) == 110)
    }

    @Test func nothingIsFetchedOnceEveryRowIsCachedOrTheServerHoldsNoMore() {
        var store = Self.store(Self.frame(top: 100, scrollbackTop: 40, data: [Self.plain(100, "x")]))
        store.apply(Self.frame(
            flags: PaneFrame.frameScrollback, top: 100, scrollbackTop: 40, data: (40..<100).map { Self.plain($0, "r") }))
        #expect(ReaderReflow.missingRows(store, from: ReaderReflow.lowestRow(store)) == nil)

        let fresh = Self.store(Self.frame(top: 0, scrollbackTop: 0, data: [Self.plain(0, "x")]))
        #expect(ReaderReflow.missingRows(fresh, from: ReaderReflow.lowestRow(fresh)) == nil)
    }
}
