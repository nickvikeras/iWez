@testable import IWezRender
import XCTest

@MainActor
final class RendererBenchmarkTests: XCTestCase {
    func testSyntheticPaneDecodesIntoAFullDenseViewport() {
        let (store, changes) = SyntheticPane.store(cols: 160, rows: 55, scrollbackRows: 0)
        XCTAssertTrue(changes.epochChanged)
        XCTAssertEqual(store.cols, 160)
        XCTAssertEqual(store.rows, 55)
        let rows = store.viewportRows.compactMap { $0 }
        XCTAssertEqual(rows.count, 55)
        for row in rows {
            XCTAssertEqual(row.runs.reduce(0) { $0 + Int($1.cols) }, 160, "row \(row.row)")
            let last = row.cells().last
            XCTAssertEqual(last.map { $0.column + $0.width }, 160, "row \(row.row)")
        }
        let cells = rows.flatMap { $0.cells() }
        XCTAssertTrue(cells.contains { $0.width == 2 && $0.text == "🚀" })
        XCTAssertTrue(cells.contains { $0.width == 2 && $0.text == "漢" })
        XCTAssertTrue(cells.contains { $0.width == 2 && $0.text == "🧑‍💻" })
        XCTAssertTrue(cells.contains { $0.text == "┼" })
        XCTAssertTrue(cells.contains { $0.text == "\u{F07B}" })
        XCTAssertNotEqual(rows[0].text, rows[1].text)
    }

    func testSyntheticPaneScrollbackSitsAboveTheViewport() {
        let (store, _) = SyntheticPane.store(cols: 160, rows: 55, scrollbackRows: 2000)
        XCTAssertEqual(store.top, 2000)
        XCTAssertEqual(store.scrollbackTop, 0)
        XCTAssertEqual(store.cachedRowCount, 2055)
        XCTAssertNotNil(store.row(0))
    }

    func testFullRedrawReportsOrderedStatsAndOneLogLine() async {
        var lines: [String] = []
        let stats = await RendererBenchmark.fullRedraw(iterations: 3, fontSize: 13, scale: 2) { lines.append($0) }
        XCTAssertEqual(stats.count, 3)
        XCTAssertGreaterThan(stats.p50Ms, 0)
        XCTAssertLessThanOrEqual(stats.p50Ms, stats.p95Ms)
        XCTAssertLessThanOrEqual(stats.p95Ms, stats.p99Ms)
        XCTAssertLessThanOrEqual(stats.p99Ms, stats.maxMs)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(
            lines[0].hasPrefix("benchmark render full_redraw cols=160 rows=55 iterations=3 p50_ms="), lines[0])
        XCTAssertTrue(lines[0].contains(stats.p95Ms > 4 ? "trigger_4ms=fired" : "trigger_4ms=not-fired"), lines[0])
        XCTAssertTrue(lines[0].contains(" renderer=metal cpu_p50_ms="), lines[0])
        XCTAssertTrue(lines[0].contains(" cold_iterations=3 cold_p50_ms="), lines[0])
        XCTAssertTrue(lines[0].contains(" cold_p95_ms="), lines[0])
        XCTAssertTrue(lines[0].hasSuffix(" build=\(RendererBenchmark.buildConfiguration)"), lines[0])
    }

    func testNearestRankPercentiles() {
        let stats = RenderTimingStats(samplesMs: (1...100).reversed().map(Double.init))
        XCTAssertEqual(stats, RenderTimingStats(count: 100, p50Ms: 50, p95Ms: 95, p99Ms: 99, maxMs: 100))
        XCTAssertEqual(RenderTimingStats(samplesMs: [7]), RenderTimingStats(count: 1, p50Ms: 7, p95Ms: 7, p99Ms: 7, maxMs: 7))
        XCTAssertEqual(RenderTimingStats(samplesMs: []), RenderTimingStats(count: 0, p50Ms: 0, p95Ms: 0, p99Ms: 0, maxMs: 0))
    }

    func testAFrameShownOneRefreshLateIsOneHitch() {
        let period = 1.0 / 120
        var counter = FrameHitchCounter(refreshInterval: period)
        var presented = 10.0
        for frame in 0..<240 {
            // No new frame in the refresh before frame 100: it is shown one refresh late.
            if frame == 100 { presented += period }
            counter.record(presentedAt: presented)
            presented += period
        }
        let stats = counter.stats(maximumFramesPerSecond: 120, seconds: 2)
        XCTAssertEqual(stats.frames, 240)
        XCTAssertEqual(stats.hitches, 1)
        XCTAssertEqual(stats.worstHitchMs, period * 1000, accuracy: 1e-6)
        XCTAssertEqual(stats.totalHitchMs, period * 1000, accuracy: 1e-6)
        XCTAssertEqual(stats.hitchTimeRatioMsPerS, period * 1000 / 2, accuracy: 1e-6)
        XCTAssertEqual(stats.p95FrameMs, period * 1000, accuracy: 1e-6)
    }

    func testFramesEveryOtherRefreshAreAllHitches() {
        let period = 1.0 / 120
        var counter = FrameHitchCounter(refreshInterval: period)
        for frame in 0..<120 { counter.record(presentedAt: 10 + Double(frame) * 2 * period) }
        let stats = counter.stats(maximumFramesPerSecond: 120, seconds: 2)
        XCTAssertEqual(stats.frames, 120)
        XCTAssertEqual(stats.hitches, 119, "60 frames a second on a 120 Hz screen")
        XCTAssertEqual(stats.totalHitchMs, 119 * period * 1000, accuracy: 1e-6)
    }
}
