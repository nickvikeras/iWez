#if canImport(UIKit)
import IWezInput
import IWezModel
import IWezRender
import UIKit

/// The M2 exercise's content-gesture steps (DESIGN §7.3): wheel notches on a pane that grabs the
/// mouse, and the two prototype gestures behind their Settings switches. Each drives the pane
/// view's own gesture handlers (`handleOneFinger`, `freePanGesture`, `handlePinch`) with a
/// synthetic recognizer (`ExercisePan`, `ExercisePinch`), so the view's `ContentGestureDecision`,
/// wheel notches, tab pager and overview opener run as they do for a finger.
extension ExerciseRunner {
    // MARK: Wheel

    /// A 1-finger vertical drag on the mouse-grabbing pane (`fixtures/mouse.pl`, §7.3, §4.3):
    /// (a) with input not armed it scrolls the pane's scrollback locally and hands no wheel item to
    /// the screen's input; (b) with input armed (the docked accessory bar) the same kind of drag
    /// turns ``M2ExercisePlan/wheelNotches`` notches, each one `SendMouseEvent` whose SGR report the
    /// fixture echoes; (c) armed on the key-echo pane, which does not grab the mouse, it hands none.
    /// `*_items` are the wheel items the pane view produced; `*_events` the reports that reached
    /// the fixture (its own feed, a §4.3 read).
    func wheel(screen: TerminalExerciseScreen, launch: PaneRef) async throws -> StepResult {
        guard let mouseID = exercisePanes[M2ExercisePlan.mouseRole] else {
            return StepResult(ok: false, details: "pane=\(launch.pane) reason=no-mouse-pane")
        }
        let mouse = PaneRef(host: launch.host, pane: mouseID)
        guard let view = try await show(mouse, on: screen) else { return Self.notShown(mouse) }
        let grabbed = try await waitUntil(timing.stateTimeout) {
            ContentGestureDecision.mouseGrabbed(modeBits: view.renderer.store.modeBits)
        }
        let feed = screen.session.feed(for: mouse)
        let wheelEvents = { M2ExercisePlan.wheelEvents(in: Self.visibleLines(feed)) }
        let notches = M2ExercisePlan.wheelNotches
        let eventsBefore = try await settled(wheelEvents)

        // (a) Not armed: local scrollback, then back to the live rows.
        let unarmed = screen.input.armedPane == nil
        try ensureAllowed()
        let topBefore = view.rowsOnScreen.top
        let unarmedItems = verticalDrag(on: view, cells: CGFloat(M2ExercisePlan.scrollCells))
        let scrolled = abs(topBefore - view.rowsOnScreen.top)
        _ = verticalDrag(on: view, cells: -CGFloat(M2ExercisePlan.scrollCells))
        let eventsUnarmed = try await settled(wheelEvents)

        // (b) Armed on the grabbing pane: exactly `notches` notches.
        let armed = try await dockBar(screen, pane: mouse)
        var armedItems = 0
        if armed, let armedView = screen.paneView {
            try ensureAllowed()
            armedItems = verticalDrag(on: armedView, cells: CGFloat(notches) + 0.5)
        }
        _ = try await waitUntil(timing.stateTimeout) { wheelEvents() >= eventsUnarmed + armedItems }
        let eventsArmed = try await settled(wheelEvents)
        screen.input.setAccessoryBarRequested(false)
        let mouseDisarmed = try await waitUntil(timing.stateTimeout) { screen.input.armedPane == nil }

        // (c) Armed on a pane that does not grab the mouse: a scroll, no wheel item.
        var plainArmed = false
        var plainGrabbed = true
        var plainItems = -1
        if try await show(launch, on: screen) != nil {
            plainArmed = try await dockBar(screen, pane: launch)
            if plainArmed, let plainView = screen.paneView {
                plainGrabbed = ContentGestureDecision.mouseGrabbed(modeBits: plainView.renderer.store.modeBits)
                try ensureAllowed()
                plainItems = verticalDrag(on: plainView, cells: CGFloat(notches) + 0.5)
            }
        }
        screen.input.setAccessoryBarRequested(false)
        let plainDisarmed = try await waitUntil(timing.stateTimeout) { screen.input.armedPane == nil }

        let unarmedEvents = eventsUnarmed - eventsBefore
        let fixtureEvents = eventsArmed - eventsUnarmed
        let disarmed = mouseDisarmed && plainDisarmed
        return StepResult(
            ok: grabbed && unarmed && unarmedItems == 0 && scrolled > 0 && unarmedEvents == 0 && armed
                && armedItems == notches && fixtureEvents == notches && plainArmed && !plainGrabbed && plainItems == 0
                && disarmed,
            details: "pane=\(mouse.pane) grabbed=\(Self.yesNo(grabbed)) notches=\(notches) unarmed=\(Self.yesNo(unarmed))"
                + " unarmed_items=\(unarmedItems) unarmed_scrolled=\(scrolled) unarmed_events=\(unarmedEvents)"
                + " armed=\(Self.yesNo(armed)) armed_items=\(armedItems) fixture_events=\(fixtureEvents)"
                + " plain=\(launch.pane) plain_armed=\(Self.yesNo(plainArmed)) plain_grabbed=\(Self.yesNo(plainGrabbed))"
                + " plain_items=\(plainItems) disarmed=\(Self.yesNo(disarmed))")
    }

    /// One finger dragged `cells` cell heights down (up when negative) through the middle of
    /// `view`, in four movements, lifted without speed. Returns the wheel items the view handed to
    /// the screen's input meanwhile (`onWheel`, which the drag runs through synchronously).
    private func verticalDrag(on view: TerminalPaneUIView, cells: CGFloat) -> Int {
        let travel = cells * view.renderer.metrics.cellHeight
        let start = CGPoint(x: view.bounds.midX, y: view.bounds.midY - travel / 2)
        let items = ExerciseCount()
        let send = view.onWheel
        view.onWheel = { wheel in
            items.value += wheel.count
            send(wheel)
        }
        let steps = Array(repeating: CGPoint(x: 0, y: travel / 4), count: 4)
        ExercisePan(on: view, at: start, touches: 1).drag(steps, velocity: .zero) { view.handleOneFinger($0) }
        view.onWheel = send
        return items.value
    }

    // MARK: Two-finger tab swipe

    /// A 2-finger swipe left across the `split` fixture's first pane (§7.3 prototype gesture), a
    /// pane whose tab holds more panes, so a tab page (to the next tab's first pane, `next_tab=`)
    /// and a pane page (to the same tab's next pane, `next_pane=`) land on different panes. With
    /// the Settings switch off it never pages. With it on (set on `AppSettings`, as the Settings
    /// toggle does) it pages to the next tab, not the next pane, except on iPad (`device=pad`),
    /// which has no content swipes (§7.3): there it stays (`reason=pad-no-content-swipes`).
    /// Elsewhere the swipe needs a view that cannot pan horizontally, so a double tap first puts a
    /// view that can at fit-width; a view still able to pan fails (`reason=cannot-fit-width`).
    /// After a page the step waits for the landed tab's view and the end of the page transition,
    /// then pages back with the tab pager (Cmd+Shift+[), so the swiped pane is on screen again
    /// (`back=yes`). The zoom and the switch end as they were (Cmd+0, off).
    func tabSwipe(screen: TerminalExerciseScreen, launch: PaneRef) async throws -> StepResult {
        guard let settings else { return StepResult(ok: false, details: "pane=\(launch.pane) reason=no-settings") }
        guard let splitID = exercisePanes[M2ExercisePlan.splitRole] else {
            return StepResult(ok: false, details: "pane=\(launch.pane) reason=no-split-pane")
        }
        let pane = PaneRef(host: launch.host, pane: splitID)
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        let device = Self.deviceClass(of: view)
        let nextTab = screen.session.sequence?.firstPane(ofTabOffset: 1, from: pane)
        let nextPane = screen.session.sequence?.step(from: pane, .next)?.pane
        let expectsPage = device != .pad
        if expectsPage, view.gestureDecision.canPanHorizontally {
            // The double tap toggles 1:1 and fit-width (§7.3).
            view.handleDoubleTap(ExerciseTap(on: view, at: CGPoint(x: view.bounds.midX, y: view.bounds.midY)))
            _ = try await drawn(view)
        }
        let pannable = view.gestureDecision.canPanHorizontally

        let offApplied = try await setTabSwipe(false, settings: settings, screen: screen)
        let offPage = try await twoFingerSwipe(screen: screen, pane: pane)
        _ = try await show(pane, on: screen)

        let onApplied = try await setTabSwipe(true, settings: settings, screen: screen)
        let onPage = try await twoFingerSwipe(screen: screen, pane: pane)
        let switchOff = try await setTabSwipe(false, settings: settings, screen: screen)
        let back = try await pageBack(from: onPage, to: pane, screen: screen)
        if back { screen.commands.resetFontSize() }

        let onPaged = onPage != nil
        let landed = onPage == nil || (onPage == nextTab && onPage != nextPane)
        var reason = ""
        if !expectsPage {
            reason = " reason=pad-no-content-swipes"
        } else if pannable {
            reason = " reason=cannot-fit-width"
        } else if nextTab == nil || nextPane == nil || nextTab == nextPane {
            reason = " reason=no-same-tab-successor"
        }
        return StepResult(
            ok: offApplied && onApplied && offPage == nil && onPaged == expectsPage && landed && switchOff && back
                && !(expectsPage && (pannable || nextTab == nil || nextPane == nil || nextTab == nextPane)),
            details: "pane=\(pane.pane) device=\(Self.token(device)) pannable=\(Self.yesNo(pannable))"
                + " off=\(offPage == nil ? "stay" : "page") on=\(onPaged ? "page" : "stay")"
                + " on_expected=\(expectsPage ? "page" : "stay") landed=\(onPage.map { String($0.pane) } ?? "-")"
                + " next_tab=\(nextTab.map { String($0.pane) } ?? "-") next_pane=\(nextPane.map { String($0.pane) } ?? "-")"
                + " switch=\(switchOff ? "off" : "on") back=\(Self.yesNo(back))" + reason)
    }

    /// Back on `pane` after a tab page landed on `landed` (nil: the screen stayed): once the landed
    /// pane's view is on screen and the page transition has had its settle time, the tab pager's
    /// previous tab (what Cmd+Shift+[ calls), then the tab strip's navigation if that did not land
    /// on `pane`. True once `pane`'s view draws on screen (bounded).
    private func pageBack(from landed: PaneRef?, to pane: PaneRef, screen: TerminalExerciseScreen) async throws -> Bool {
        if landed != nil {
            _ = try await waitUntil(timing.stateTimeout) { screen.paneView != nil }
            try await settle()
            _ = screen.commands.pageTab(.previous)
            _ = try await waitUntil(timing.stateTimeout) { screen.pane == pane && screen.paneView != nil }
        }
        return try await show(pane, on: screen) != nil
    }

    /// Sets the tab-swipe switch as the Settings toggle does and waits until the pane view on
    /// screen has it.
    private func setTabSwipe(_ on: Bool, settings: AppSettings, screen: TerminalExerciseScreen) async throws -> Bool {
        settings.twoFingerTabSwipe = on
        return try await waitUntil(timing.stateTimeout) { screen.paneView?.gestureSettings.twoFingerTabSwipe == on }
    }

    /// Two fingers swiped left across the pane view on screen, fast, through its 2-finger handler.
    /// The pane shown after it, nil when the screen stayed on `pane` for the settle time.
    private func twoFingerSwipe(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> PaneRef? {
        guard let view = screen.paneView else { return nil }
        try ensureAllowed()
        let width = view.bounds.width
        let steps = [CGPoint(x: -12, y: 0), CGPoint(x: -0.15 * width, y: 0), CGPoint(x: -0.15 * width, y: 0)]
        ExercisePan(on: view, at: CGPoint(x: 0.7 * width, y: view.bounds.midY), touches: 2)
            .drag(steps, velocity: CGPoint(x: -1200, y: 0)) { view.freePanGesture($0, twoFingers: true) }
        let moved = try await waitUntil(timing.settle) { screen.pane != pane }
        return moved ? screen.pane : nil
    }

    // MARK: Pinch to overview

    /// A pinch in to ``M2ExercisePlan/pinchScale`` on the launch pane, asking for a size well below
    /// fit-width (§7.3): with the Settings switch off it only zooms (Cmd+0 puts the size back); with
    /// it on (set on `AppSettings`) it opens the workspace overview and leaves the size as it was.
    /// The overview closes and the switch ends off.
    func pinchOverview(screen: TerminalExerciseScreen, pane: PaneRef) async throws -> StepResult {
        guard let settings else { return StepResult(ok: false, details: "pane=\(pane.pane) reason=no-settings") }
        guard let view = try await show(pane, on: screen) else { return Self.notShown(pane) }
        let renderer = view.renderer
        let start = renderer.fontSize
        let fit = TerminalZoom.fitWidthFontSize(
            columns: renderer.store.cols, width: view.bounds.width, scale: renderer.displayScale)
        // The deepest pinch the zoom allows from this size (an iPhone at 1:1 starts far above fit).
        let scale = min(M2ExercisePlan.pinchScale, TerminalZoom.minimumFontSize / max(start, 1))
        let belowFit = start * scale < fit * ContentGestureDecision.overviewFraction

        let offApplied = try await setPinchToOverview(false, settings: settings, screen: screen)
        try ensureAllowed()
        pinch(view, to: scale)
        _ = try await drawn(view)
        let offSize = renderer.fontSize
        let offOverview = try await waitUntil(timing.settle) { screen.overviewIsShown }
        if offOverview { screen.closeOverview() }
        screen.commands.resetFontSize()
        _ = try await drawn(view)
        let restored = abs(renderer.fontSize - start) < 0.001

        let onApplied = try await setPinchToOverview(true, settings: settings, screen: screen)
        var onOverview = false
        var onSize = start
        if let onView = screen.paneView {
            try ensureAllowed()
            pinch(onView, to: scale)
            onOverview = try await waitUntil(timing.stateTimeout) { screen.overviewIsShown }
            onSize = onView.renderer.fontSize
        }
        screen.closeOverview()
        let closed = try await waitUntil(timing.stateTimeout) { !screen.overviewIsShown }
        try await settle()
        let switchOff = try await setPinchToOverview(false, settings: settings, screen: screen)
        _ = try await show(pane, on: screen)

        let offZoomed = offSize < start - 0.001
        let onKept = abs(onSize - start) < 0.001
        let size = { (value: CGFloat) in String(format: "%.3f", Double(value)) }
        return StepResult(
            ok: belowFit && offApplied && offZoomed && !offOverview && restored && onApplied && onOverview && onKept
                && closed && switchOff,
            details: "pane=\(pane.pane) start_pt=\(size(start)) fit_pt=\(size(fit)) scale=\(size(scale))"
                + " below_fit=\(Self.yesNo(belowFit)) off_pt=\(size(offSize)) off_zoomed=\(Self.yesNo(offZoomed))"
                + " off_overview=\(Self.yesNo(offOverview)) restored=\(Self.yesNo(restored))"
                + " on_overview=\(Self.yesNo(onOverview)) on_zoom_kept=\(Self.yesNo(onKept)) closed=\(Self.yesNo(closed))"
                + " switch=\(switchOff ? "off" : "on")")
    }

    /// Sets the pinch-to-overview switch as the Settings toggle does and waits until the pane view
    /// on screen has it.
    private func setPinchToOverview(_ on: Bool, settings: AppSettings, screen: TerminalExerciseScreen) async throws -> Bool {
        settings.pinchToOverview = on
        return try await waitUntil(timing.stateTimeout) { screen.paneView?.gestureSettings.pinchToOverview == on }
    }

    /// Two fingers pinched in around the middle of `view` to `scale`, through its pinch handler.
    private func pinch(_ view: TerminalPaneUIView, to scale: CGFloat) {
        ExercisePinch(on: view, at: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
            .pinch([(1 + scale) / 2, scale]) { view.handlePinch($0) }
    }

    // MARK: Helpers

    /// The §7.4 device class the view's size classes give (`TerminalScreen` makes it the same way).
    static func deviceClass(of view: UIView) -> TerminalDeviceClass {
        let traits = view.traitCollection
        return TerminalDeviceClass(
            horizontalRegular: traits.horizontalSizeClass == .regular, verticalRegular: traits.verticalSizeClass != .compact)
    }

    /// `pad`, `phone-portrait` or `phone-landscape`.
    static func token(_ device: TerminalDeviceClass) -> String {
        switch device {
        case .pad: "pad"
        case .phonePortrait: "phone-portrait"
        case .phoneLandscape: "phone-landscape"
        }
    }
}
#endif
