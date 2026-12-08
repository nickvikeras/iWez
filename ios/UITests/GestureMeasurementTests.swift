import XCTest

/// Measures the §7.3 paging recognizers with real 149- and 299-column panes (DESIGN §12.2
/// "Gesture thresholds"): horizontal drags on the bottom bar and the content area over a grid of
/// drag speeds and travels, dense around the design's 400 pt/s and 35 % of the width, plus
/// 30°/60° diagonals, vertical drags, starts near the left edge and a rest before moving. The speed
/// is XCUITest's `withVelocity`, the speed of the synthesized drag; the recognizer judges its own
/// release velocity. Every sample is one `gesture surface=… cols=… velocity=… travel=… angle=…
/// start_x=… paged=…` line in the test log and in an attachment (`start_x` in window points,
/// `start_x_element` from the surface element's left edge), and every repair of the screen between
/// samples is a `gesture-note …` line; the thresholds are chosen from that table. Only the design's
/// hard rules are assertions:
/// - a vertical-dominant drag (60° or 90°) never pages (axis-locked);
/// - a drag starting in the 20 pt left-edge dead zone (window x < 20) never pages, and on the bar
///   at least one such drag starts on the bar itself (one off the bar tests nothing);
/// - a finger resting 0.6 s before moving never pages (a long-press beats a flick);
/// - 150 pt/s over 15 % never pages;
/// - where paging applies, each §7.3 rule alone pages, with wide margins: 1200 pt/s pages at any
///   travel of the grid (the speed rule, over 400 pt/s), and a travel of 60 % pages at any speed
///   of the grid (the travel rule, over 35 % of the width);
/// - the content never pages on iPad, nor at 1:1 (a 299-column pane in iPhone landscape, §7.4).
///
/// iPhone: the bar in portrait; the content in landscape, where the §7.4 defaults are fit-width
/// for 149 columns and 1:1 for 299. iPad: portrait for both surfaces (pinned: a device left to its
/// own sensor turns mid-grid and mixes both orientations into one table; in portrait the sidebar
/// leaves the bar reaching into the dead zone); content swipes are off by
/// design (§7.3), so the full grid runs on the bar and a small one on the content. Every sample
/// starts from the same state: the start pane in the surface's orientation, the soft keyboard down
/// (it collapses the bottom bar, §7.3), the bar hittable, and neither the workspace overview (a
/// rest on the bar past its long-press opens it, §10.5) nor a selection's edit menu (a long-press
/// on the content) on screen; the rest samples run last. A sample that rested 0.3 s or more, or
/// left the terminal, records `overlay=overview|edit-menu|none`; the others `overlay=-` (not
/// looked for).
final class GestureMeasurementTests: XCTestCase {
    @MainActor func testBottomBar149Columns() throws {
        try runGrid(surface: .bar, columns: 149)
    }

    @MainActor func testBottomBar299Columns() throws {
        try runGrid(surface: .bar, columns: 299)
    }

    @MainActor func testContent149Columns() throws {
        try runGrid(surface: .content, columns: 149)
    }

    @MainActor func testContent299Columns() throws {
        try runGrid(surface: .content, columns: 299)
    }

    // MARK: Grid

    enum Surface: String {
        case bar
        case content
    }

    enum Direction: String {
        /// A swipe left: the next pane.
        case next
        /// A swipe right: the previous pane.
        case previous
    }

    /// Where a sample's finger goes down.
    enum Start: Equatable {
        /// 16 pt inside the surface's far side (the side the drag moves away from).
        case farSide
        /// At this x, in window points.
        case window(Double)
        /// This far inside the surface's left edge: the surface's first points, inside the 20 pt
        /// dead zone whenever the surface reaches into it.
        case surfaceLeftEdge(inset: Double)
    }

    struct Sample {
        /// XCUITest's drag speed along the path, in pt/s.
        var velocity: Double
        /// The horizontal travel as a fraction of the reference width; for 90°, the vertical travel.
        var travel: Double
        /// Degrees above the horizontal.
        var angle: Double = 0
        var start: Start = .farSide
        /// How long the finger rests before it moves.
        var hold: TimeInterval = 0.05
        var direction: Direction = .next
    }

    static let velocities: [Double] = [150, 250, 300, 350, 375, 400, 425, 450, 500, 700, 1200]
    static let travels: [Double] = [0.15, 0.25, 0.30, 0.33, 0.35, 0.37, 0.40, 0.60]

    /// Starts at and just outside the 20 pt left-edge dead zone (§7.3), plus the surface's own
    /// first points.
    static let edgeStarts: [Start] = [
        .window(5), .window(10), .window(15), .surfaceLeftEdge(inset: 3), .window(25), .window(30),
    ]

    /// The speed-by-travel grid, then the diagonals, verticals, edge starts and rests.
    static func fullGrid(restSamples: Bool) -> [Sample] {
        var samples: [Sample] = []
        for velocity in velocities {
            for travel in travels { samples.append(Sample(velocity: velocity, travel: travel)) }
        }
        for angle in [30.0, 60.0] {
            for velocity in [250.0, 450.0, 1200.0] {
                for travel in [0.25, 0.40] { samples.append(Sample(velocity: velocity, travel: travel, angle: angle)) }
            }
        }
        for velocity in [250.0, 1200.0] {
            for travel in [0.25, 0.40] { samples.append(Sample(velocity: velocity, travel: travel, angle: 90)) }
        }
        for start in edgeStarts {
            samples.append(Sample(velocity: 1200, travel: 0.60, start: start, direction: .previous))
        }
        if restSamples {
            for hold in [0.3, 0.6] { samples.append(Sample(velocity: 1200, travel: 0.60, hold: hold)) }
        }
        return samples
    }

    /// For surfaces that must never page: a few samples well above both thresholds, plus a vertical.
    static let smallGrid: [Sample] = [
        Sample(velocity: 450, travel: 0.40), Sample(velocity: 700, travel: 0.40),
        Sample(velocity: 1200, travel: 0.40), Sample(velocity: 1200, travel: 0.60),
        Sample(velocity: 250, travel: 0.60), Sample(velocity: 1200, travel: 0.40, angle: 90),
    ]

    // MARK: Run

    @MainActor
    private func runGrid(surface: Surface, columns: Int) throws {
        let config = try UITestConfig.load()
        let pane = columns == 149 ? config.gesture149 : config.gesture299
        let isPad = IWezApp.isPad
        // iPad: portrait, where the sidebar leaves the bar reaching into the 20 pt dead zone.
        let orientation: UIDeviceOrientation = isPad || surface == .bar ? .portrait : .landscapeRight
        XCUIDevice.shared.orientation = orientation

        // Where a horizontal drag may page: the bar always; the content only on iPhone in
        // fit-width, which §7.4 picks in landscape for 149 columns and not for 299.
        let pages = surface == .bar || (!isPad && columns == 149)
        let samples: [Sample]
        if pages {
            samples = Self.fullGrid(restSamples: surface == .bar)
        } else {
            samples = Self.smallGrid
        }

        var run = try XCTUnwrap(
            GestureRun(config: config, pane: pane, surface: surface, columns: columns, orientation: orientation))
        for sample in samples {
            run.perform(sample, pagesExpected: pages)
        }
        // The bar's edge starts must test the dead zone: at least one lands on the bar at x < 20.
        if surface == .bar {
            XCTAssertGreaterThan(
                run.deadZoneSamplesOnSurface, 0,
                "§7.3 20 pt left-edge dead zone untested: no drag starting at x < 20 landed on the bar")
        }
        attach(run.lines.joined(separator: "\n") + "\n", name: "gestures-\(surface.rawValue)-\(columns)")
    }
}

/// One surface's measurement: the app on the start pane (the middle of three), one sample at a
/// time, each from the same state (see `prepare`).
@MainActor
private struct GestureRun {
    typealias Sample = GestureMeasurementTests.Sample

    /// The app decides alone whether a hardware keyboard is attached, and the simulator may report
    /// the Mac's; with one attached the app focuses the terminal after a page (§6.6). Saying there is
    /// none leaves a content tap as the only way the soft keyboard comes up.
    static let launchArguments = ["-iwez.hardwareKeyboard", "NO"]

    /// A way the screen differs from the state every sample starts from.
    private enum Deviation: String {
        /// A rest on the bottom bar past its long-press opened the workspace overview (§10.5).
        case overview
        /// A long-press on the content left a word selection and the edit menu (§10.5).
        case editMenu = "edit-menu"
        case offTerminal = "off-terminal"
        case orientation = "wrong-orientation"
        case softKeyboard = "soft-keyboard-up"
        case noBar = "no-hittable-bar"
        case offStart = "off-start-pane"
    }

    let config: UITestConfig
    let pane: UInt64
    let surface: GestureMeasurementTests.Surface
    let columns: Int
    /// The orientation the surface is measured in.
    let orientation: UIDeviceOrientation
    var screen: TerminalScreenElements
    let start: PanePosition
    /// Every `gesture …` and `gesture-note …` line, in order.
    private(set) var lines: [String] = []
    /// What last acted on the app, for the notes: launch, sample, return, relaunch, rotate or
    /// hide-keyboard.
    private var lastAction = "launch"
    /// Set once the start state could not be restored; the remaining samples are skipped.
    private var stopped = false
    /// The last sample may have left the overview or an edit menu up: it rested on the surface
    /// (0.3 s or more) or left the terminal. Only then are the overlays looked for, since each look
    /// costs XCUITest queries on every sample of a long grid.
    private var overlayPossible = false
    /// Samples that started inside the 20 pt left-edge dead zone and on the surface: the only ones
    /// that test the dead zone.
    private(set) var deadZoneSamplesOnSurface = 0

    init?(
        config: UITestConfig, pane: UInt64, surface: GestureMeasurementTests.Surface, columns: Int,
        orientation: UIDeviceOrientation
    ) {
        guard let launched = IWezApp.launchTerminal(config, pane: pane, extraArguments: Self.launchArguments) else {
            return nil
        }
        let start = launched.position
        guard start.count >= 3, start.index > 1, start.index < start.count else {
            XCTFail("pane \(pane) is \(start); the gesture fixture needs a pane with a neighbour on each side")
            return nil
        }
        self.config = config
        self.pane = pane
        self.surface = surface
        self.columns = columns
        self.orientation = orientation
        self.screen = launched.screen
        self.start = start
    }

    /// Performs `sample` from the start state, records its `gesture …` line and checks the §7.3
    /// hard rules.
    mutating func perform(_ sample: Sample, pagesExpected: Bool) {
        guard !stopped, prepare() else { return }
        let window = screen.window.frame
        let target = (surface == .bar ? screen.bottomBar : screen.content).frame
        let referenceWidth = surface == .bar ? window.width : target.width

        // Window coordinates.
        let y = Double(target.midY - window.minY)
        let surfaceMinX = Double(max(target.minX, window.minX) - window.minX)
        let startX: Double
        switch sample.start {
        case .farSide:
            startX = sample.direction == .next
                ? Double(min(target.maxX, window.maxX) - window.minX - 16)
                : surfaceMinX + 16
        case let .window(x):
            startX = x
        case let .surfaceLeftEdge(inset):
            startX = surfaceMinX + inset
        }
        let sign: Double = sample.direction == .next ? -1 : 1
        var dx: Double
        var dy: Double
        if sample.angle >= 90 {
            dx = 0
            dy = -sample.travel * referenceWidth
        } else {
            dx = sign * sample.travel * referenceWidth
            dy = -abs(dx) * tan(sample.angle * .pi / 180)
        }
        // Keep the end inside the window and clear of the top and bottom 30 pt, at the same angle.
        var scale = 1.0
        let endX = startX + dx
        if endX < 4 { scale = min(scale, (startX - 4) / -dx) }
        if endX > window.width - 4 { scale = min(scale, (window.width - 4 - startX) / dx) }
        if y + dy < 30 { scale = min(scale, (y - 30) / -dy) }
        scale = max(scale, 0)
        dx *= scale
        dy *= scale
        let travel = sample.angle >= 90 ? abs(dy) / referenceWidth : abs(dx) / referenceWidth
        let onSurface = target.contains(CGPoint(x: startX + window.minX, y: y + window.minY))
        if startX < 20, onSurface { deadZoneSamplesOnSurface += 1 }

        let origin = screen.window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        let from = origin.withOffset(CGVector(dx: startX, dy: y))
        let to = origin.withOffset(CGVector(dx: startX + dx, dy: y + dy))
        let before = screen.position
        lastAction = "sample"
        from.press(
            forDuration: sample.hold, thenDragTo: to, withVelocity: XCUIGestureVelocity(rawValue: sample.velocity),
            thenHoldForDuration: 0)
        let after = screen.waitForPositionChange(from: before, timeout: 0.8)
        let onTerminal = after != nil
        let paged = onTerminal && after != before
        let keyboardUp = screen.app.keyboards.count > 0
        overlayPossible = sample.hold >= 0.3 || !onTerminal
        let overlay = overlayPossible ? currentOverlay()?.rawValue ?? "none" : "-"
        if overlay == "none" { overlayPossible = false }

        let orientationName = window.width > window.height ? "landscape" : "portrait"
        let line = String(
            format: "gesture surface=%@ cols=%d velocity=%.0f travel=%.3f angle=%.0f start_x=%.0f start_x_element=%.0f "
                + "paged=%@ hold=%.2f direction=%@ ref_width=%.0f on_surface=%@ surface_min_x=%.0f keyboard=%@ "
                + "from=%@ to=%@ screen=%@ orientation=%@ device=%@ overlay=%@",
            surface.rawValue, columns, sample.velocity, travel, sample.angle, startX, startX - surfaceMinX,
            paged ? "yes" : "no", sample.hold, sample.direction.rawValue, referenceWidth, onSurface ? "yes" : "no",
            surfaceMinX, keyboardUp ? "yes" : "no",
            before.map(String.init(describing:)) ?? "none", after.map(String.init(describing:)) ?? "none",
            onTerminal ? "terminal" : "other", orientationName, IWezApp.isPad ? "pad" : "phone", overlay)
        print(line)
        lines.append(line)

        checkHardRules(sample, travel: travel, startX: startX, paged: paged, pagesExpected: pagesExpected, line: line)
        if paged, !keyboardUp { returnToStart() }
        Thread.sleep(forTimeInterval: 0.3)
    }

    private func checkHardRules(
        _ sample: Sample, travel: Double, startX: Double, paged: Bool, pagesExpected: Bool, line: String
    ) {
        if sample.angle >= 60 {
            XCTAssertFalse(paged, "§7.3 axis-locked: a vertical-dominant drag paged: \(line)")
        }
        if startX < 20 {
            XCTAssertFalse(paged, "§7.3 20 pt left-edge dead zone: a drag starting there paged: \(line)")
        }
        if sample.hold >= 0.6 {
            XCTAssertFalse(paged, "§7.3 a long-press beats a flick: a drag after a 0.6 s rest paged: \(line)")
        }
        if sample.velocity <= 150, travel <= 0.16, sample.angle == 0 {
            XCTAssertFalse(paged, "§7.3 well below both thresholds, yet paged: \(line)")
        }
        if !pagesExpected {
            XCTAssertFalse(paged, "§7.3/§7.4 this surface never pages (iPad content, or content at 1:1): \(line)")
        } else if sample.angle == 0, sample.hold < 0.1, sample.start == .farSide {
            // §7.3 pages on speed or travel, so each rule alone must page.
            if sample.velocity >= 1200 {
                XCTAssertTrue(paged, "§7.3 far above the speed threshold, yet no page: \(line)")
            }
            if travel >= 0.55 {
                XCTAssertTrue(paged, "§7.3 far past the travel threshold, yet no page: \(line)")
            }
        }
    }

    // MARK: The start state

    /// The overview or the edit menu, when one is up.
    private func currentOverlay() -> Deviation? {
        if screen.overview.exists { return .overview }
        if screen.editMenuItem("Select Visible").exists { return .editMenu }
        return nil
    }

    /// The first way the screen differs from the start state, nil when it is in it.
    private func deviation() -> Deviation? {
        if overlayPossible, let overlay = currentOverlay() { return overlay }
        guard screen.position != nil else { return .offTerminal }
        let frame = screen.window.frame
        if (frame.width > frame.height) != orientation.isLandscape { return .orientation }
        if screen.app.keyboards.count > 0 { return .softKeyboard }
        let surfaceElement = surface == .bar ? screen.bottomBar : screen.content
        guard screen.bottomBar.exists, screen.bottomBar.isHittable, surfaceElement.exists else { return .noBar }
        if screen.position != start { return .offStart }
        return nil
    }

    /// Puts the screen in the start state — the terminal on the start pane in the surface's
    /// orientation, the soft keyboard down and the bottom bar hittable — noting each repair and
    /// what acted on the app before it. False, after a test failure that stops the run, when four
    /// repairs fall short.
    private mutating func prepare() -> Bool {
        for _ in 0..<4 {
            guard let deviation = deviation() else {
                overlayPossible = false
                return true
            }
            note("\(deviation.rawValue) after=\(lastAction)")
            switch deviation {
            case .overview:
                closeOverview()
            case .editMenu:
                clearSelection()
            case .offTerminal, .noBar:
                relaunch()
            case .orientation:
                XCUIDevice.shared.orientation = orientation
                lastAction = "rotate"
                Thread.sleep(forTimeInterval: 1)
            case .softKeyboard:
                hideSoftKeyboard()
            case .offStart:
                returnToStart()
            }
        }
        guard let deviation = deviation() else {
            overlayPossible = false
            return true
        }
        stopped = true
        note("stopped \(deviation.rawValue)")
        XCTFail(
            "gesture \(surface.rawValue) \(columns): the screen stayed \(deviation.rawValue) after four repairs; "
                + "the remaining samples were skipped")
        return false
    }

    /// The header's ⌨︎ button hides the soft keyboard while it is up (§6.6).
    private mutating func hideSoftKeyboard() {
        let button = screen.keyboardButton
        if button.exists, button.isHittable { button.tap() }
        lastAction = "hide-keyboard"
        _ = screen.app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
    }

    /// The overview's Done (§10.5); the terminal is back underneath.
    private mutating func closeOverview() {
        let done = screen.overviewDone
        if done.exists, done.isHittable { done.tap() }
        lastAction = "close-overview"
        _ = screen.overview.waitForNonExistence(timeout: 3)
    }

    /// One tap on the content away from the sample rows clears the selection and closes the edit
    /// menu without raising the keyboard (§10.5).
    private mutating func clearSelection() {
        screen.content.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        lastAction = "clear-selection"
        _ = screen.editMenuItem("Select Visible").waitForNonExistence(timeout: 3)
    }

    /// Back to the start pane: up to two fast bar swipes toward it, else a relaunch.
    private mutating func returnToStart() {
        lastAction = "return"
        for _ in 0..<2 {
            guard let current = screen.position else { break }
            if current == start { return }
            guard screen.bottomBar.exists, screen.bottomBar.isHittable else { break }
            let bar = screen.bottomBar.frame
            let window = screen.window.frame
            let origin = screen.window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            let y = bar.midY - window.minY
            let left = max(bar.minX, window.minX) - window.minX + 24
            let right = min(bar.maxX, window.maxX) - window.minX - 24
            // Past the start pane (higher index): swipe right, to the previous pane.
            let (fromX, toX) = current.index > start.index ? (left, right) : (right, left)
            origin.withOffset(CGVector(dx: fromX, dy: y)).press(
                forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: toX, dy: y)),
                withVelocity: XCUIGestureVelocity(rawValue: 1500), thenHoldForDuration: 0)
            _ = screen.waitForPositionChange(from: current, timeout: 1.5)
        }
        if screen.position != start { relaunch() }
    }

    /// A fresh launch on the start pane. It does not fail the test when the bar is not hittable
    /// yet (a rotation can still be settling): `prepare` looks again and repairs or stops the run.
    private mutating func relaunch() {
        note("relaunch pane=\(pane) after=\(lastAction)")
        lastAction = "relaunch"
        guard let launched = IWezApp.launchTerminal(
            config, pane: pane, extraArguments: Self.launchArguments, requiresBottomBar: false)
        else { return }
        screen = launched.screen
        XCTAssertEqual(launched.position, start, "relaunching pane \(pane) did not return to the start pane")
    }

    private mutating func note(_ text: String) {
        let line = "gesture-note surface=\(surface.rawValue) cols=\(columns) \(text)"
        print(line)
        lines.append(line)
    }
}
