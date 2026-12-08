import CoreGraphics
import Testing
@testable import IWezUI

/// A 2-finger drag and the pinch that recognizes with it (DESIGN §7.3).
@Suite struct TwoFingerDragTests {
    private static let decision = ContentGestureDecision(
        device: .phoneLandscape, canPanHorizontally: false, inputArmed: false, mouseGrabbed: false,
        settings: ContentGestureSettings(twoFingerTabSwipe: true, pinchToOverview: true))

    /// A pinch that zooms leaves the drag a free pan that keeps its momentum on release.
    @Test func aDragInAZoomingPinchPansAndKeepsItsMomentum() {
        var drag = TwoFingerDrag(decision: Self.decision, pinching: true)
        #expect(drag.move(by: CGPoint(x: 4, y: 30)) == CGPoint(x: 4, y: 30))
        #expect(drag.release(velocity: CGPoint(x: 0, y: 900), width: 800) == .momentum(CGPoint(x: 0, y: 900)))
    }

    /// Once the pinch opens the overview, the rest of the drag moves nothing and lifts with
    /// nothing: no momentum behind the overview.
    @Test func aDragStopsWhenItsPinchOpensTheOverview() {
        var drag = TwoFingerDrag(decision: Self.decision, pinching: true)
        _ = drag.move(by: CGPoint(x: 4, y: 30))
        drag.pinchOpenedOverview()
        #expect(drag.move(by: CGPoint(x: 0, y: 20)) == nil)
        #expect(drag.release(velocity: CGPoint(x: 0, y: 900), width: 800) == .none)
    }

    /// A drag that began before the pinch, while it could still become a tab swipe, stops too.
    @Test func aDragBegunBeforeThePinchStopsWhenTheOverviewOpens() {
        var drag = TwoFingerDrag(decision: Self.decision, pinching: false)
        drag.pinchBegan()
        #expect(drag.move(by: CGPoint(x: -30, y: 0)) == CGPoint(x: -30, y: 0))
        drag.pinchOpenedOverview()
        #expect(drag.move(by: CGPoint(x: -200, y: 0)) == nil)
        #expect(drag.release(velocity: CGPoint(x: -1500, y: 0), width: 800) == .none)
    }
}

/// The view's position when a pinch opens the overview (DESIGN §7.3): what it was when the pinch
/// began, whatever the 2-finger drag moved meanwhile.
@Suite struct PinchOverviewPositionTests {
    private func zoomedViewport() -> TerminalViewport {
        var viewport = TerminalViewport()
        viewport.update(
            viewSize: CGSize(width: 400, height: 600), contentSize: CGSize(width: 800, height: 800), cellWidth: 10,
            cellHeight: 20, maxScrollbackRows: 100)
        viewport.setCursorFollowingMode(true)
        return viewport
    }

    @Test func theOverviewPutsBackThePositionAndCursorFollowingFromThePinchsStart() {
        var viewport = zoomedViewport()
        viewport.pan(by: -120)
        viewport.settle()
        let atPinchStart = viewport
        viewport.stopFollowingCursor()
        // The fingers' midpoint drifts: the drag pans left and scrolls down into the scrollback.
        viewport.pan(by: -90)
        viewport.scroll(by: 300)
        #expect(viewport.surfaceOrigin != atPinchStart.surfaceOrigin)

        viewport.restorePosition(from: atPinchStart)
        #expect(viewport.surfaceOrigin == atPinchStart.surfaceOrigin)
        #expect(viewport.scrollbackRows == atPinchStart.scrollbackRows)
        #expect(viewport.isAtLiveBottom)
    }

    @Test func aRestoredLiveViewKeepsFollowingTheCursorAndTheCurrentSizes() {
        var viewport = zoomedViewport()
        let atPinchStart = viewport
        viewport.stopFollowingCursor()
        viewport.scroll(by: 200)
        // Output arrived during the pinch: more scrollback behind the view.
        viewport.update(
            viewSize: CGSize(width: 400, height: 600), contentSize: CGSize(width: 800, height: 800), cellWidth: 10,
            cellHeight: 20, maxScrollbackRows: 140)

        viewport.restorePosition(from: atPinchStart)
        #expect(viewport.followsCursor)
        #expect(viewport.isAtLiveBottom)
        #expect(viewport.maxScrollbackRows == 140)
    }
}
