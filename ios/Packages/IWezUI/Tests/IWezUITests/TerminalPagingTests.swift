import CoreGraphics
import IWezModel
import Testing
@testable import IWezUI

@Suite struct TerminalPagingTests {
    private let width: CGFloat = 400

    private func direction(dx: CGFloat, dy: CGFloat = 0, vx: CGFloat, held: Double = 0.05) -> PageDirection? {
        PagingGesture.direction(
            translation: CGPoint(x: dx, y: dy), velocity: CGPoint(x: vx, y: 0), width: width, heldBeforeMoving: held)
    }

    @Test func aFastFlickPagesEvenWhenShort() {
        #expect(direction(dx: -30, vx: -900) == .next)
        #expect(direction(dx: 30, vx: 900) == .previous)
    }

    @Test func aSlowDragPagesOnlyPast35PercentOfTheWidth() {
        #expect(direction(dx: -136, vx: -100) == nil)
        #expect(direction(dx: -144, vx: -100) == .next)
        #expect(direction(dx: 136, vx: 0) == nil)
        #expect(direction(dx: 144, vx: 0) == .previous)
    }

    @Test func speedIsMeasuredAgainst400PointsPerSecond() {
        #expect(direction(dx: -30, vx: -390) == nil)
        #expect(direction(dx: -30, vx: -410) == .next)
    }

    @Test func flickingBackCancelsALongDrag() {
        #expect(direction(dx: -200, vx: 800) == nil)
    }

    @Test func aMostlyVerticalDragNeverPages() {
        #expect(direction(dx: -100, dy: 140, vx: -2000) == nil)
    }

    @Test func aLongPressBeatsAFlick() {
        #expect(direction(dx: -200, vx: -2000, held: 0.5) == nil)
        #expect(direction(dx: -200, vx: -2000, held: 0.3) == .next)
    }

    @Test func axisLocksToTheDominantDirectionSinceTouchDown() {
        let down = CGPoint(x: 796, y: 183)
        #expect(PagingGesture.axis(from: down, to: CGPoint(x: 784, y: 188)) == .horizontal)
        #expect(PagingGesture.axis(from: down, to: CGPoint(x: 793, y: 172)) == .vertical)
        // A pan can report a translation of (0, 0) when it begins although the finger has moved
        // 16 pt left; the axis comes from the finger's movement, so that drag still pages.
        #expect(PagingGesture.axis(from: down, to: CGPoint(x: 780, y: 183)) == .horizontal)
        #expect(PagingGesture.axis(from: down, to: down) == .vertical)
    }

    @Test func gesturesKeepClearOfTheEdges() {
        let window = CGSize(width: 402, height: 874)
        // Left-edge dead zone: horizontal drags only.
        #expect(!PagingGesture.accepts(start: CGPoint(x: 10, y: 400), windowSize: window, axis: .horizontal))
        #expect(PagingGesture.accepts(start: CGPoint(x: 10, y: 400), windowSize: window, axis: .vertical))
        #expect(PagingGesture.accepts(start: CGPoint(x: 20, y: 400), windowSize: window, axis: .horizontal))
        // 24 pt at the top and bottom: every drag.
        #expect(!PagingGesture.accepts(start: CGPoint(x: 200, y: 20), windowSize: window, axis: .vertical))
        #expect(!PagingGesture.accepts(start: CGPoint(x: 200, y: 860), windowSize: window, axis: .horizontal))
        #expect(PagingGesture.accepts(start: CGPoint(x: 200, y: 850), windowSize: window, axis: .horizontal))
    }

    /// Two fingers side by side scrolling down: the drag is judged from the centroid of where they
    /// went down, the point the pan's location moves from, so it is vertical (§7.3: two fingers
    /// always pan or scroll).
    @Test func aTwoFingerDragIsJudgedFromTheCentroidOfItsTouches() throws {
        var touchDown = PanTouchDown()
        touchDown.touchWentDown(at: CGPoint(x: 100, y: 400), maximumTouches: 2)
        touchDown.touchWentDown(at: CGPoint(x: 220, y: 400), maximumTouches: 2)
        let start = try #require(touchDown.start)
        #expect(start == CGPoint(x: 160, y: 400))
        // Both fingers moved 40 pt down.
        #expect(PagingGesture.axis(from: start, to: CGPoint(x: 160, y: 440)) == .vertical)
    }

    /// A one-finger pan keeps its first touch when another finger (a palm) lands, and the touch
    /// sequence after a reset starts afresh.
    @Test func aOneFingerPanKeepsItsFirstTouchUntilItResets() {
        var touchDown = PanTouchDown()
        touchDown.touchWentDown(at: CGPoint(x: 300, y: 400), maximumTouches: 1)
        touchDown.touchWentDown(at: CGPoint(x: 10, y: 400), maximumTouches: 1)
        #expect(touchDown.start == CGPoint(x: 300, y: 400))
        touchDown.reset()
        #expect(touchDown.start == nil)
        touchDown.touchWentDown(at: CGPoint(x: 50, y: 500), maximumTouches: 1)
        #expect(touchDown.start == CGPoint(x: 50, y: 500))
    }
}

/// The pane view the screen's commands act on through a page transition (`NewestClaim`,
/// `TerminalPaneViewLink`, §7.6): a page and a page back before the transition ends can leave
/// SwiftUI showing the older view again without making a new one.
@Suite struct PaneViewClaimTests {
    private final class View {
        var inWindow = true
    }

    @Test func theNewestViewOnScreenHasTheRoleAndTheOlderOneGetsItBack() {
        var claims = NewestClaim<View>()
        let first = View()
        let second = View()
        claims.claim(first)
        claims.claim(second)
        // Both on screen mid-transition: the newest wins.
        #expect(claims.current { $0.inWindow } === second)
        // The page back cancelled the first view's removal; the second leaves the window.
        second.inWindow = false
        #expect(claims.current { $0.inWindow } === first)
        // It comes back into a window and claims again.
        second.inWindow = true
        claims.claim(second)
        #expect(claims.current { $0.inWindow } === second)
        // None on screen: the newest alive.
        first.inWindow = false
        second.inWindow = false
        #expect(claims.current { $0.inWindow } === second)
    }

    @Test func aViewThatWentAwayHoldsNothing() {
        var claims = NewestClaim<View>()
        let kept = View()
        claims.claim(kept)
        do {
            let gone = View()
            claims.claim(gone)
            #expect(claims.current { $0.inWindow } === gone)
        }
        #expect(claims.current { $0.inWindow } === kept)
        #expect(NewestClaim<View>().current { $0.inWindow } == nil)
    }
}
