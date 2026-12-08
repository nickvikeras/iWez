#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A terminal screen as the exercise drives it: every call goes to the screen's own key-input
/// view, input controller, commands, pane view, accessory bar, Reader entry and workspace
/// overview, the objects its gestures, keyboard and menus reach.
@MainActor
final class TerminalExerciseScreen: ExerciseScreen {
    let input: TerminalInputController
    let session: TerminalSession
    let keyboard: TerminalKeyboard
    /// The screen's §7.6 commands (the menu bar's Cmd shortcuts reach them) and its pane view link.
    let commands: TerminalScreenCommands
    /// The pane menu's Reader entry (§10.5 "Reading").
    let reader: ReaderEntry
    /// The workspace overview's model (§10.5): its cards' taps call `open(_:)`.
    let overview: WorkspaceOverviewModel
    /// What the bottom bar's long-press, pinch-to-overview and Cmd+Shift+\ call (§7.3, §10.5).
    let showOverview: @MainActor () -> Void
    private let isCopySheetShown: Binding<Bool>
    private let isOverviewShown: Binding<Bool>

    init(
        session: TerminalSession, input: TerminalInputController, keyboard: TerminalKeyboard,
        commands: TerminalScreenCommands, reader: ReaderEntry, isCopySheetShown: Binding<Bool>,
        overview: WorkspaceOverviewModel, isOverviewShown: Binding<Bool>, showOverview: @escaping @MainActor () -> Void
    ) {
        self.session = session
        self.input = input
        self.keyboard = keyboard
        self.commands = commands
        self.reader = reader
        self.isCopySheetShown = isCopySheetShown
        self.overview = overview
        self.isOverviewShown = isOverviewShown
        self.showOverview = showOverview
    }

    /// The screen's session, which lives as long as the screen.
    var id: ObjectIdentifier { ObjectIdentifier(session) }
    var pane: PaneRef { session.current }
    var hasFrame: Bool { session.currentFeed.hasFrame }

    func focusTerminal() {
        keyboard.focusTerminal()
    }

    func unfocusTerminal() {
        keyboard.unfocusTerminal()
    }

    func insertText(_ text: String) {
        keyboard.keyInput.insertText(text)
    }

    func deleteBackward() {
        keyboard.keyInput.deleteBackward()
    }

    /// The press through the key-input view's own hardware path (`handleHardwarePress`, which
    /// `pressesBegan` uses): mapped, arming first, then sent.
    func press(_ key: HardwareKeyPress) -> Bool {
        if case .send = keyboard.keyInput.handleHardwarePress(key) { return true }
        return false
    }

    func hardwareKeyWillSend() {
        keyboard.keyInput.onHardwareKeyPress()
    }

    /// Puts `text` on the pasteboard and pastes it into the key-input view, as Cmd+V does.
    func paste(_ text: String) {
        UIPasteboard.general.string = text
        keyboard.keyInput.paste(nil)
    }

    func setCopySheetShown(_ shown: Bool) {
        isCopySheetShown.wrappedValue = shown
    }

    var copySheet: CopySheetModel { commands.copySheet }

    /// What the pane menu's Resize to phone reads (`TerminalScreenCommands.phoneFitSize`, the
    /// screen's content area), once the pane view draws the pane on screen.
    var phoneFitSize: TerminalSize? { paneView == nil ? nil : commands.phoneFitSize }

    /// The screen's `onChange(of: session.current)` then calls `ActionController.leftPane`.
    func go(to pane: PaneRef) {
        session.go(to: pane)
    }

    /// The overview's cover is up.
    var overviewIsShown: Bool { isOverviewShown.wrappedValue }

    /// The overview's Done, or its dismissal after a card's tap.
    func closeOverview() {
        isOverviewShown.wrappedValue = false
    }

    // MARK: Pane view, accessory bar

    var copySheetIsShown: Bool { isCopySheetShown.wrappedValue }

    /// The pane view showing the pane on screen, once it draws that pane's feed in a window.
    var paneView: TerminalPaneUIView? {
        guard let view = commands.paneView.view, view.feed === session.currentFeed, view.window != nil,
              view.bounds.width > 0, view.bounds.height > 0
        else { return nil }
        return view
    }

    /// The docked accessory bar's key for `key` (§7.5), once the bar is in a window.
    func dockedBarKey(_ key: AccessoryBarKey) -> UIControl? {
        let bar = keyboard.dockedBar
        guard bar.window != nil, bar.bounds.width > 0 else { return nil }
        return Self.controls(in: bar).first { $0.accessibilityLabel == key.accessibilityLabel && $0.bounds.width > 0 }
    }

    private static func controls(in view: UIView) -> [UIControl] {
        view.subviews.flatMap { subview -> [UIControl] in
            (subview as? UIControl).map { [$0] } ?? controls(in: subview)
        }
    }
}

/// One finger on a control, fed to the control's own touch tracking (`beginTracking`,
/// `continueTracking`, `endTracking`), which is where the accessory bar's keys and D-pad read
/// their gestures (§7.5). It goes down at the control's centre.
@MainActor
final class ExerciseFinger {
    private let control: UIControl
    private let touch: ExerciseTouch
    private let start: CGPoint

    init(on control: UIControl) {
        self.control = control
        start = CGPoint(x: control.bounds.midX, y: control.bounds.midY)
        touch = ExerciseTouch(control: control, point: start)
        _ = control.beginTracking(touch, with: nil)
    }

    /// The finger is `translation` away from where it went down (y grows downward).
    func move(by translation: CGPoint) {
        touch.point = CGPoint(x: start.x + translation.x, y: start.y + translation.y)
        _ = control.continueTracking(touch, with: nil)
    }

    func lift() {
        control.endTracking(touch, with: nil)
    }
}

/// A touch at a point the exercise sets, in the control's own coordinates.
private final class ExerciseTouch: UITouch {
    private weak var control: UIControl?
    var point: CGPoint

    init(control: UIControl, point: CGPoint) {
        self.control = control
        self.point = point
        super.init()
    }

    override func location(in view: UIView?) -> CGPoint {
        guard let control, let view, view !== control else { return point }
        return control.convert(point, to: view)
    }

    override func previousLocation(in view: UIView?) -> CGPoint {
        location(in: view)
    }

    override var view: UIView? { control }
    override var window: UIWindow? { control?.window }
}

/// Where a synthetic recognizer's touches are: a point in the pane view's coordinates, converted
/// for any other view (nil: the window).
@MainActor
private func exerciseLocation(_ point: CGPoint, of paneView: UIView?, in view: UIView?) -> CGPoint {
    guard let paneView, view !== paneView else { return point }
    return paneView.convert(point, to: view)
}

/// A pan the exercise moves itself and hands to a pane view's own gesture handler as its
/// recognizer (§7.3 content gestures): its state, translation, velocity and location are what the
/// exercise sets, in the pane view's coordinates, as UIKit reports them to a handler (the
/// translation since the handler last reset it).
@MainActor
final class ExercisePan: UIPanGestureRecognizer {
    private weak var paneView: UIView?
    private let start: CGPoint
    private let touches: Int
    private var moved = CGPoint.zero
    private var unread = CGPoint.zero
    private var speed = CGPoint.zero
    private var phase: UIGestureRecognizer.State = .possible

    /// `touches` fingers (1 or 2) going down at `start` on `paneView`.
    init(on paneView: UIView, at start: CGPoint, touches: Int) {
        self.paneView = paneView
        self.start = start
        self.touches = touches
        super.init(target: nil, action: nil)
    }

    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }

    override var numberOfTouches: Int { touches }

    override func translation(in view: UIView?) -> CGPoint { unread }

    override func setTranslation(_ translation: CGPoint, in view: UIView?) { unread = translation }

    override func velocity(in view: UIView?) -> CGPoint { speed }

    override func location(in view: UIView?) -> CGPoint {
        exerciseLocation(CGPoint(x: start.x + moved.x, y: start.y + moved.y), of: paneView, in: view)
    }

    /// A drag through `handler`: it begins with the first of `steps` (movements in points), changes
    /// with each further one and ends, without moving, at `velocity` (points per second).
    func drag(_ steps: [CGPoint], velocity: CGPoint, through handler: (UIPanGestureRecognizer) -> Void) {
        for (index, step) in steps.enumerated() {
            moved.x += step.x
            moved.y += step.y
            unread.x += step.x
            unread.y += step.y
            phase = index == 0 ? .began : .changed
            handler(self)
        }
        speed = velocity
        phase = .ended
        handler(self)
    }
}

/// A pinch the exercise scales itself and hands to a pane view's pinch handler (§7.3), centred
/// at a point in the pane view's coordinates.
@MainActor
final class ExercisePinch: UIPinchGestureRecognizer {
    private weak var paneView: UIView?
    private let center: CGPoint
    private var phase: UIGestureRecognizer.State = .possible
    private var currentScale: CGFloat = 1

    init(on paneView: UIView, at center: CGPoint) {
        self.paneView = paneView
        self.center = center
        super.init(target: nil, action: nil)
    }

    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }

    override var scale: CGFloat {
        get { currentScale }
        set { currentScale = newValue }
    }

    override var velocity: CGFloat { 0 }

    override var numberOfTouches: Int { 2 }

    override func location(in view: UIView?) -> CGPoint {
        exerciseLocation(center, of: paneView, in: view)
    }

    /// A pinch through `handler`: it begins at scale 1, moves through `scales` and ends at the last.
    func pinch(_ scales: [CGFloat], through handler: (UIPinchGestureRecognizer) -> Void) {
        currentScale = 1
        phase = .began
        handler(self)
        for scale in scales {
            currentScale = scale
            phase = .changed
            handler(self)
        }
        phase = .ended
        handler(self)
    }
}

/// A single tap the exercise hands to a pane view's tap handler, at a point in the pane view's
/// coordinates.
@MainActor
final class ExerciseTap: UITapGestureRecognizer {
    private weak var paneView: UIView?
    private let point: CGPoint

    init(on paneView: UIView, at point: CGPoint) {
        self.paneView = paneView
        self.point = point
        super.init(target: nil, action: nil)
    }

    override var state: UIGestureRecognizer.State {
        get { .ended }
        set {}
    }

    override func location(in view: UIView?) -> CGPoint {
        exerciseLocation(point, of: paneView, in: view)
    }
}

extension View {
    /// Hands the scene's action controller to `runner`. Apply it inside the root's
    /// `.actionSheets()`, which puts the controller in the environment.
    func exerciseActions(_ runner: ExerciseRunner?) -> some View {
        modifier(ExerciseActionsAttachment(runner: runner))
    }
}

private struct ExerciseActionsAttachment: ViewModifier {
    let runner: ExerciseRunner?
    @Environment(ActionController.self) private var actions: ActionController?

    func body(content: Content) -> some View {
        content.onChange(of: actions.map(ObjectIdentifier.init), initial: true) {
            runner?.actions = actions
        }
    }
}
#endif
