import Foundation

/// What one ``ScrollHitchProbe`` run measured (§6.5 trigger 1: 120 Hz scrolling hitches on the
/// iPad Pro).
public struct ScrollHitchStats: Sendable, Equatable {
    /// How long the probe scrolled: its display link's time from the first scroll to the stop.
    public var seconds: Double
    /// Frames the renderer presented, each shown by the display.
    public var frames: Int
    /// The screen's `maximumFramesPerSecond` (120 on a ProMotion iPad).
    public var maximumFramesPerSecond: Int
    /// Frames presented later than one refresh after the previous one.
    public var hitches: Int
    /// Summed lateness of all hitches.
    public var totalHitchMs: Double
    /// Hitch time per second of scrolling (``totalHitchMs`` / ``seconds``), the unit of
    /// Instruments' hitch time ratio.
    public var hitchTimeRatioMsPerS: Double
    /// Lateness of the worst hitch.
    public var worstHitchMs: Double
    /// Nearest-rank 95th percentile of the intervals between presented frames.
    public var p95FrameMs: Double

    public init(
        seconds: Double, frames: Int, maximumFramesPerSecond: Int, hitches: Int, totalHitchMs: Double,
        hitchTimeRatioMsPerS: Double, worstHitchMs: Double, p95FrameMs: Double
    ) {
        self.seconds = seconds
        self.frames = frames
        self.maximumFramesPerSecond = maximumFramesPerSecond
        self.hitches = hitches
        self.totalHitchMs = totalHitchMs
        self.hitchTimeRatioMsPerS = hitchTimeRatioMsPerS
        self.worstHitchMs = worstHitchMs
        self.p95FrameMs = p95FrameMs
    }
}

/// Counts hitches from the times the renderer's frames were presented, after Apple's definition:
/// a hitch is a frame presented later than expected, and its hitch time is the lateness. While
/// scrolling a new frame is expected every refresh (`refreshInterval`, one over the screen's
/// maximum rate), so each frame is expected one refresh after the previous one; a refresh that
/// shows no new frame makes the next frame late by one refresh. This sees what the display showed
/// of the renderer's frames in every run; its hitch time ratio is the measurement of record
/// (`scripts/device-session.sh` benchmark/scroll), and an Instruments recording is best-effort.
struct FrameHitchCounter {
    /// Lateness below this is timestamp jitter, not a missed refresh.
    static let toleranceSeconds = 0.001

    let refreshInterval: Double
    private(set) var frames = 0
    private(set) var hitches = 0
    private(set) var totalHitchSeconds = 0.0
    private(set) var worstHitchSeconds = 0.0
    private(set) var frameIntervalsMs: [Double] = []
    private var lastPresentation: Double?

    init(refreshInterval: Double) {
        self.refreshInterval = refreshInterval
    }

    /// Records one presented frame; returns its hitch time in seconds, or 0.
    @discardableResult
    mutating func record(presentedAt time: Double) -> Double {
        frames += 1
        var lateness = 0.0
        if let lastPresentation {
            frameIntervalsMs.append((time - lastPresentation) * 1000)
            let late = time - lastPresentation - refreshInterval
            if late > Self.toleranceSeconds {
                lateness = late
                hitches += 1
                totalHitchSeconds += late
                worstHitchSeconds = max(worstHitchSeconds, late)
            }
        }
        lastPresentation = time
        return lateness
    }

    /// The run's stats over `seconds`, the time the run scrolled: frames missing anywhere in it,
    /// the end included, lower ``ScrollHitchStats/frames`` against the screen's rate.
    func stats(maximumFramesPerSecond: Int, seconds: Double) -> ScrollHitchStats {
        ScrollHitchStats(
            seconds: seconds, frames: frames, maximumFramesPerSecond: maximumFramesPerSecond, hitches: hitches,
            totalHitchMs: totalHitchSeconds * 1000,
            hitchTimeRatioMsPerS: seconds > 0 ? totalHitchSeconds * 1000 / seconds : 0,
            worstHitchMs: worstHitchSeconds * 1000,
            p95FrameMs: RenderTimingStats.percentile(frameIntervalsMs.sorted(), 0.95))
    }
}

#if canImport(UIKit)
import UIKit

/// Measures scrolling hitches of the real renderer stack (§6.5, 120 Hz scrolling on the iPad Pro).
///
/// A run installs a ``TerminalSurfaceView`` hosting a ``MetalAtlasRenderer`` over the whole host
/// view, tells the renderer the visible rect (so it draws the region a pane view has it draw),
/// shows a synthetic dense 160×55 pane with `scrollbackRows` rows of scrollback, and scrolls it by
/// ``MetalAtlasRenderer/setScrollOffset(rows:)`` one row per refresh from its own `CADisplayLink`
/// asking for 120 Hz (80…120), as a scroll's momentum drives it: back into the scrollback for the
/// first half of the run, then forward again, reversing early at either end. It counts the frames
/// the renderer presented, by their `presentedTime` (``FrameHitchCounter``; on the Simulator, whose
/// SDK lacks it, by their GPU completion), not the link's callbacks. The view is removed afterwards.
///
/// Logs `benchmark render scroll seconds=… fps_max=… frames=… hitches=… hitch_ratio_ms_per_s=…
/// worst_ms=… total_hitch_ms=… p95_frame_ms=… cols=… rows=… scrollback=… font_pt=…
/// renderer=metal build=debug|release` through the logger. Each hitch is also a `hitch`
/// signpost event, next to the renderer's `scroll`, `encode` and `redraw` intervals.
@MainActor
public final class ScrollHitchProbe {
    public static let columns = 160
    public static let viewportRows = 55

    public let hostView: UIView
    public let fontSize: CGFloat
    public let scrollbackRows: Int

    private var counter = FrameHitchCounter(refreshInterval: 1.0 / 120)
    private var runStart: CFTimeInterval?
    /// The link's time from the first scroll to the stop.
    private var scrolledSeconds = 0.0
    private var direction = 1
    private var reversedAtHalf = false
    private var seconds = 0.0
    private var renderer: MetalAtlasRenderer?
    private var completion: CheckedContinuation<Void, Never>?

    /// A probe drawing into `hostView` at `fontSize` points with at least 2000 rows of scrollback.
    public init(hostView: UIView, fontSize: CGFloat = 13, scrollbackRows: Int = 2000) {
        self.hostView = hostView
        self.fontSize = fontSize
        self.scrollbackRows = max(scrollbackRows, 2000)
    }

    /// Scrolls for `seconds` and reports the hitches. The host view must be in a window.
    public func run(seconds: Double = 10, logger: (String) -> Void) async -> ScrollHitchStats {
        let (store, changes) = SyntheticPane.store(
            cols: Self.columns, rows: Self.viewportRows, scrollbackRows: scrollbackRows)
        let renderer = MetalAtlasRenderer(fontSize: fontSize, displayScale: hostView.traitCollection.displayScale)
        let surface = TerminalSurfaceView(renderer: renderer)
        surface.frame = hostView.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostView.addSubview(surface)
        surface.update(store: store, changes: changes)
        renderer.setVisibleRect(surface.bounds)
        await renderer.drawn()
        // The surface's window: the host view may be the window itself, whose own `window` is nil.
        let maximumFramesPerSecond = surface.window?.windowScene?.screen.maximumFramesPerSecond ?? 0

        self.renderer = renderer
        self.seconds = seconds
        counter = FrameHitchCounter(refreshInterval: 1.0 / Double(max(maximumFramesPerSecond, 1)))
        runStart = nil
        scrolledSeconds = 0
        direction = 1
        reversedAtHalf = false
        renderer.framePresented = { [unowned self] time in self.presented(at: time) }
        let target = DisplayLinkTarget { [unowned self] link in self.tick(link) }
        let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        let signposter = RendererSignposts.signposter
        let state = signposter.beginInterval("scroll_probe", id: signposter.makeSignpostID())
        await withCheckedContinuation { continuation in
            completion = continuation
            link.add(to: .main, forMode: .common)
        }
        link.invalidate()
        renderer.framePresented = nil
        signposter.endInterval("scroll_probe", state)
        await renderer.drawn()
        surface.removeFromSuperview()
        self.renderer = nil

        let stats = counter.stats(maximumFramesPerSecond: maximumFramesPerSecond, seconds: scrolledSeconds)
        let format = RendererBenchmark.format
        logger(
            "benchmark render scroll seconds=\(format(stats.seconds)) fps_max=\(stats.maximumFramesPerSecond)"
                + " frames=\(stats.frames) hitches=\(stats.hitches)"
                + " hitch_ratio_ms_per_s=\(format(stats.hitchTimeRatioMsPerS)) worst_ms=\(format(stats.worstHitchMs))"
                + " total_hitch_ms=\(format(stats.totalHitchMs)) p95_frame_ms=\(format(stats.p95FrameMs))"
                + " cols=\(Self.columns) rows=\(Self.viewportRows) scrollback=\(scrollbackRows)"
                + " font_pt=\(format(Double(fontSize))) renderer=metal build=\(RendererBenchmark.buildConfiguration)")
        return stats
    }

    /// A scrolled frame the display showed at `time`.
    private func presented(at time: CFTimeInterval) {
        guard completion != nil else { return }
        let hitch = counter.record(presentedAt: time)
        if hitch > 0 {
            RendererSignposts.signposter.emitEvent("hitch", "late_ms=\(hitch * 1000)")
        }
    }

    private func tick(_ link: CADisplayLink) {
        guard let completion, let renderer else { return }
        let start = runStart ?? link.timestamp
        runStart = start
        let elapsed = link.timestamp - start
        guard elapsed < seconds else {
            scrolledSeconds = elapsed
            self.completion = nil
            completion.resume()
            return
        }
        if !reversedAtHalf, elapsed >= seconds / 2 {
            reversedAtHalf = true
            direction = -1
        }
        let offset = renderer.scrollOffsetRows
        if offset + direction > renderer.maxScrollOffset || offset + direction < 0 { direction = -direction }
        renderer.setScrollOffset(rows: offset + direction)
    }
}

/// The `NSObject` target a `CADisplayLink` needs, forwarding each callback.
@MainActor
private final class DisplayLinkTarget: NSObject {
    private let onTick: (CADisplayLink) -> Void

    init(onTick: @escaping (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}
#endif
