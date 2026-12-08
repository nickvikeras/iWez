@testable import IWezRender
import XCTest

/// §6.2, §6.5 (120 Hz scrolling): a change another display-link callback makes after the frame
/// clock's tick is drawn in that same refresh, and a refresh never gets two frames.
final class FramePacingTests: XCTestCase {
    private let period = 1.0 / 120

    func testARequestAfterAnIdleTickIsDrawnInThatRefresh() {
        var pacing = FramePacing()
        // The clock's tick at the start of the refresh found nothing to draw.
        pacing.tick(timestamp: 10, targetTimestamp: 10 + period)
        // A scroll link's callback in the same refresh asks for a frame.
        XCTAssertTrue(pacing.drawsInCurrentRefresh(at: 10 + 0.0005))
        pacing.didDraw()
        XCTAssertFalse(pacing.drawsInCurrentRefresh(at: 10 + 0.001), "one frame per refresh")
        pacing.tick(timestamp: 10 + period, targetTimestamp: 10 + 2 * period)
        XCTAssertTrue(pacing.drawsInCurrentRefresh(at: 10 + period + 0.0005), "the next refresh draws again")
    }

    func testARequestTooLateInTheRefreshWaitsForTheNextTick() {
        var pacing = FramePacing()
        pacing.tick(timestamp: 10, targetTimestamp: 10 + period)
        XCTAssertTrue(pacing.drawsInCurrentRefresh(at: 10 + period * 0.49))
        XCTAssertFalse(pacing.drawsInCurrentRefresh(at: 10 + period * 0.51), "less than half the refresh is left")
        XCTAssertFalse(pacing.drawsInCurrentRefresh(at: 10 + period * 3), "the clock stopped ticking")
    }

    func testATickThatDrewLeavesNothingForTheRefresh() {
        var pacing = FramePacing()
        XCTAssertFalse(pacing.drawsInCurrentRefresh(at: 0), "before any tick the clock's first tick draws")
        pacing.tick(timestamp: 10, targetTimestamp: 10 + period)
        pacing.didDraw()
        XCTAssertFalse(pacing.drawsInCurrentRefresh(at: 10 + 0.0005))
    }
}
