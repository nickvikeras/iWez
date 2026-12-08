import CoreGraphics
import Foundation
import os

/// On-device measurements of the terminal renderer (DESIGN §6.5 thresholds, §12.3 on-device
/// frame times). The app runs them in DEBUG and Profile builds; each logs one greppable line.
public enum RendererBenchmark {
    /// Times full redraws of a synthetic dense `cols`×`rows` pane (the §6.5 threshold: 4 ms p95
    /// at 160×55 on the iPad).
    ///
    /// Each pass goes through a real ``MetalAtlasRenderer`` exactly as a font, palette or epoch
    /// change does: every row's instance buffer and the cursor's rebuilt, one frame encoded and
    /// committed, timed from the request to the frame's GPU completion (``MetalAtlasRenderer/drawn()``).
    /// Frames go to an offscreen target of the content's size: the renderer's layer is not on
    /// screen here, and a drawable of an off-screen layer is only handed out at the display's
    /// pace (measured ~8.7 ms on a Mac), which would time the display rather than the renderer.
    /// ``ScrollHitchProbe`` measures the on-screen path. Overscan is 0, so exactly `rows` rows
    /// are built. The headline passes use a warm atlas (every glyph already rasterized, after a
    /// few untimed warm-up passes); the cold passes start each from an empty private atlas, so
    /// they also rasterize and upload every glyph (off the main thread, as the renderer always
    /// does) and complete when the frame drawn with all of them has completed on the GPU.
    ///
    /// Logs `benchmark render full_redraw cols=… rows=… iterations=… p50_ms=… p95_ms=… p99_ms=…
    /// max_ms=… trigger_4ms=fired|not-fired font_pt=… scale=… renderer=metal cpu_p50_ms=…
    /// cpu_p95_ms=… cold_iterations=… cold_p50_ms=… cold_p95_ms=… cold_max_ms=…
    /// build=debug|release` through `logger`; only a `build=release` line measures the threshold.
    /// `cpu_*` are the warm passes' main-thread part (rebuild, encode, commit), the rest of a pass
    /// is the GPU and its completion. Each timed pass is also a `full_redraw` (warm) or
    /// `full_redraw_cold` signpost interval around the renderer's own `redraw` and `encode`
    /// intervals.
    @MainActor
    public static func fullRedraw(
        cols: Int = 160, rows: Int = 55, iterations: Int = 200, fontSize: CGFloat, scale: CGFloat,
        logger: (String) -> Void
    ) async -> RenderTimingStats {
        precondition(iterations > 0, "fullRedraw needs at least one iteration")
        let (store, changes) = SyntheticPane.store(cols: cols, rows: rows, scrollbackRows: 0)
        let renderer = MetalAtlasRenderer(fontSize: fontSize, displayScale: scale)
        renderer.overscanRows = 0
        renderer.update(store: store, changes: changes)
        await renderer.drawn()

        let signposter = RendererSignposts.signposter
        let clock = ContinuousClock()
        var coldSamples: [Double] = []
        let coldIterations = min(iterations, coldPasses)
        coldSamples.reserveCapacity(coldIterations)
        for iteration in 0..<coldIterations {
            let state = signposter.beginInterval("full_redraw_cold", id: signposter.makeSignpostID(), "iteration=\(iteration)")
            let start = clock.now
            renderer.useFreshAtlas()
            renderer.redrawAll(offscreen: true)
            await renderer.drawn()
            let elapsed = start.duration(to: clock.now)
            signposter.endInterval("full_redraw_cold", state)
            coldSamples.append(milliseconds(elapsed))
        }

        for _ in 0..<warmUpPasses {
            renderer.redrawAll(offscreen: true)
            await renderer.drawn()
        }
        var samples: [Double] = []
        var cpuSamples: [Double] = []
        samples.reserveCapacity(iterations)
        cpuSamples.reserveCapacity(iterations)
        for iteration in 0..<iterations {
            let state = signposter.beginInterval("full_redraw", id: signposter.makeSignpostID(), "iteration=\(iteration)")
            let start = clock.now
            renderer.redrawAll(offscreen: true)
            let committed = clock.now
            await renderer.drawn()
            let end = clock.now
            signposter.endInterval("full_redraw", state)
            samples.append(milliseconds(start.duration(to: end)))
            cpuSamples.append(milliseconds(start.duration(to: committed)))
        }

        let stats = RenderTimingStats(samplesMs: samples)
        let cold = RenderTimingStats(samplesMs: coldSamples)
        let cpu = RenderTimingStats(samplesMs: cpuSamples)
        let trigger = stats.p95Ms > fullRedrawTriggerMs ? "fired" : "not-fired"
        logger(
            "benchmark render full_redraw cols=\(cols) rows=\(rows) iterations=\(stats.count)"
                + " p50_ms=\(format(stats.p50Ms)) p95_ms=\(format(stats.p95Ms)) p99_ms=\(format(stats.p99Ms))"
                + " max_ms=\(format(stats.maxMs)) trigger_4ms=\(trigger)"
                + " font_pt=\(format(Double(fontSize))) scale=\(format(Double(scale))) renderer=metal"
                + " cpu_p50_ms=\(format(cpu.p50Ms)) cpu_p95_ms=\(format(cpu.p95Ms))"
                + " cold_iterations=\(cold.count) cold_p50_ms=\(format(cold.p50Ms)) cold_p95_ms=\(format(cold.p95Ms))"
                + " cold_max_ms=\(format(cold.maxMs)) build=\(buildConfiguration)")
        return stats
    }

    /// The §6.5 threshold: a full redraw slower than this at p95 (4 ms at 160×55).
    public static let fullRedrawTriggerMs = 4.0

    /// Untimed warm-atlas full redraws before the timed ones (buffer and pipeline warm-up).
    static let warmUpPasses = 5
    /// Cold-atlas passes (at most `iterations`): each rasterizes every glyph of the pane again.
    static let coldPasses = 20

    static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }

    /// `debug` when IWezRender is compiled with `DEBUG` (unoptimized), else `release`. Only
    /// `release` numbers are §6.5 threshold evidence.
    public static var buildConfiguration: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    /// Three decimals, the unit given by the log key.
    static func format(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}

/// Order statistics of timed passes, in milliseconds.
public struct RenderTimingStats: Sendable, Equatable {
    public var count: Int
    public var p50Ms: Double
    public var p95Ms: Double
    public var p99Ms: Double
    public var maxMs: Double

    public init(count: Int, p50Ms: Double, p95Ms: Double, p99Ms: Double, maxMs: Double) {
        self.count = count
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.p99Ms = p99Ms
        self.maxMs = maxMs
    }

    /// Nearest-rank percentiles of `samplesMs`; all zero when there are no samples.
    public init(samplesMs: [Double]) {
        let sorted = samplesMs.sorted()
        self.init(
            count: sorted.count, p50Ms: Self.percentile(sorted, 0.50), p95Ms: Self.percentile(sorted, 0.95),
            p99Ms: Self.percentile(sorted, 0.99), maxMs: sorted.last ?? 0)
    }

    /// The nearest-rank `fraction` percentile of ascending `sorted`: the smallest sample with at
    /// least that fraction of the samples at or below it.
    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((fraction * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

/// A dense synthetic pane for the renderer benchmarks. Its frames are encoded to PaneFrame v3
/// wire bytes and decoded by ``PaneFrame/init(decoding:)``, then applied to a ``PaneRowStore``,
/// the path frames from the Rust core take.
///
/// Every row is filled to the last column with styled runs: palette, truecolor and default
/// colors; bold, italic, underline, reverse, strike and dim; wide CJK, emoji and multi-scalar
/// emoji clusters (skin tone, VS16, ZWJ); box drawing, blocks and braille; Nerd Font icons and
/// Powerline separators; fallback glyphs (⏺ ⎿ ✻).
/// Rows start at different segments so neighbouring rows differ.
enum SyntheticPane {
    /// One styled run of the row pattern. Each cell is one scalar of `text`, or one entry of
    /// `clusters` for multi-scalar cells (sent with ``PaneFrame/attrClusters``).
    struct Segment {
        var text: String
        var fg: UInt32 = PaneFrame.colorDefault
        var bg: UInt32 = PaneFrame.colorDefault
        var attrs: UInt16 = 0
        var clusters: [String]?

        /// A wide run of multi-scalar cells.
        static func clustered(_ cells: [String], fg: UInt32 = PaneFrame.colorDefault) -> Segment {
            Segment(text: cells.joined(), fg: fg, attrs: PaneFrame.attrWide | PaneFrame.attrClusters, clusters: cells)
        }

        /// Columns the segment covers.
        var columns: Int {
            (clusters?.count ?? text.unicodeScalars.count) * (attrs & PaneFrame.attrWide != 0 ? 2 : 1)
        }
    }

    static let segments: [Segment] = [
        Segment(text: "alice@devhost", fg: PaneFrame.colorIndex(2), attrs: PaneFrame.attrBold),
        Segment(text: " "),
        Segment(text: "~/src/iwez ", fg: PaneFrame.colorRGB(97, 175, 239)),
        Segment(text: "\u{E0B6}", fg: PaneFrame.colorIndex(5)),
        Segment(text: " \u{E0A0} main \u{F07B} \u{F013} ", fg: PaneFrame.colorIndex(0), bg: PaneFrame.colorIndex(5)),
        Segment(text: "\u{E0B0} ", fg: PaneFrame.colorIndex(5)),
        Segment(text: "┌──┬──┐│├┼┤└┴┘═║╔╗ ", fg: PaneFrame.colorIndex(8)),
        Segment(text: "漢字テスト", fg: PaneFrame.colorRGB(229, 192, 123), attrs: PaneFrame.attrWide),
        Segment(text: " "),
        Segment(text: "😀🚀🎉", attrs: PaneFrame.attrWide),
        .clustered(["👍🏽", "❤️", "🧑‍💻"]),
        Segment(text: " error:", fg: PaneFrame.colorIndex(1), attrs: PaneFrame.attrItalic | 1 << PaneFrame.attrUnderlineShift),
        Segment(text: " WARN ", fg: PaneFrame.colorIndex(3), attrs: PaneFrame.attrReverse),
        Segment(text: " deprecated", attrs: PaneFrame.attrStrike | PaneFrame.attrDim),
        Segment(text: " ▁▂▃▄▅▆▇█ ⣿⡇⠶ ", fg: PaneFrame.colorIndex(6)),
        Segment(text: " 42% ", fg: PaneFrame.colorRGB(229, 192, 123), bg: PaneFrame.colorRGB(40, 44, 52)),
        Segment(text: " ⏺ ⎿ ✻ ", fg: PaneFrame.colorIndex(13)),
        Segment(text: "let x = foo(bar, 0x1f); ", fg: PaneFrame.colorIndex(7), attrs: PaneFrame.attrBold),
    ]

    /// Fills a whole row after the pattern runs out of room.
    static let filler = "abcdefghijklmnopqrstuvwxyz0123456789"

    /// The segments of stable row `index`, covering exactly `cols` columns.
    static func rowSegments(_ index: Int64, cols: Int) -> [Segment] {
        var result: [Segment] = []
        var remaining = cols
        let first = Int(index.magnitude % UInt64(segments.count))
        for offset in 0..<segments.count {
            let segment = segments[(first + offset) % segments.count]
            guard segment.columns <= remaining else { break }
            result.append(segment)
            remaining -= segment.columns
        }
        while remaining > 0 {
            let text = String(filler.prefix(remaining))
            result.append(Segment(text: text, fg: PaneFrame.colorIndex(UInt8(index.magnitude % 16))))
            remaining -= text.count
        }
        return result
    }

    /// Wire bytes of a frame for a `cols`×`rows` viewport at stable row `top`, with the server's
    /// scrollback starting at `scrollbackTop`, carrying rows `carried`. The cursor is a visible
    /// steady block at the start of the last viewport row.
    static func frameBytes(
        flags: UInt8, cols: Int, rows: Int, top: Int64, scrollbackTop: Int64, carried: Range<Int64>
    ) -> Data {
        precondition(cols > 0 && cols <= Int(UInt16.max) && rows > 0 && rows <= Int(UInt16.max))
        precondition(carried.count <= Int(UInt16.max))
        var writer = WireWriter()
        writer.put(UInt64(1))  // pane
        writer.put(UInt32(1))  // seq
        writer.put(flags)
        writer.put(UInt16(cols))
        writer.put(UInt16(rows))
        writer.put(top)
        writer.put(UInt16(0))  // cursor_x
        writer.put(top + Int64(rows) - 1)  // cursor_row
        writer.put(UInt8(1))  // cursor_visible
        writer.put(UInt8(2))  // cursor_shape: steady block
        writer.put(UInt8(0))  // mode_bits
        writer.put(UInt32(1))  // layout_epoch
        writer.put(scrollbackTop)
        writer.put(UInt64(0))  // input_serial
        writer.put(UInt16(0))  // n_inval
        writer.put(UInt16(carried.count))
        for index in carried {
            let parts = rowSegments(index, cols: cols)
            let text = parts.map(\.text).joined()
            writer.put(index)
            writer.put(UInt8(0))  // row_bits
            writer.put(UInt32(text.utf8.count))
            writer.bytes.append(contentsOf: text.utf8)
            writer.put(UInt16(parts.count))
            for part in parts {
                writer.put(UInt16(part.text.utf8.count))
                writer.put(UInt16(part.columns))
                writer.put(part.fg)
                writer.put(part.bg)
                writer.put(PaneFrame.colorDefault)  // ul_color
                writer.put(part.attrs)
                writer.put(UInt16(0))  // link
                if let clusters = part.clusters {
                    writer.put(UInt16(clusters.count))
                    for cluster in clusters { writer.put(UInt8(cluster.utf8.count)) }
                }
            }
        }
        return writer.bytes
    }

    /// A store holding a `cols`×`rows` viewport at stable rows `scrollbackRows ..<
    /// scrollbackRows + rows` and `scrollbackRows` rows of scrollback above it, as a live FULL
    /// frame then a SCROLLBACK reply build it, with the combined changes.
    static func store(cols: Int, rows: Int, scrollbackRows: Int) -> (PaneRowStore, PaneRowStore.Changes) {
        let top = Int64(scrollbackRows)
        var store = PaneRowStore()
        var changes = store.apply(decode(frameBytes(
            flags: PaneFrame.frameFull, cols: cols, rows: rows, top: top, scrollbackTop: 0,
            carried: top..<(top + Int64(rows)))))
        if scrollbackRows > 0 {
            changes.formUnion(store.apply(decode(frameBytes(
                flags: PaneFrame.frameScrollback, cols: cols, rows: rows, top: top, scrollbackTop: 0,
                carried: 0..<top))))
        }
        return (store, changes)
    }

    private static func decode(_ bytes: Data) -> PaneFrame {
        do {
            return try PaneFrame(decoding: bytes)
        } catch {
            preconditionFailure("synthetic PaneFrame does not decode: \(error)")
        }
    }
}

/// Little-endian writer for ``SyntheticPane`` frames.
private struct WireWriter {
    var bytes = Data()

    mutating func put<Value: FixedWidthInteger>(_ value: Value) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
}
