#if canImport(UIKit)
import IWezModel
import UIKit

/// The accessory bar (§7.5), laid out from an `AccessoryBarConfiguration` and rebuilt when it
/// changes: the fixed keys share the width on the left, and the rest scroll horizontally on the
/// right. Modifier keys show a one-shot as highlighted and a lock as highlighted and underlined.
/// A key with a swipe-up alternate shows it small in its corner and sends it for an upward swipe
/// (`AccessoryKeySwipe`); VoiceOver offers it as a custom action. The D-pad key sends arrows
/// through the same path as the arrow keys (`DPadTracker`), so latched modifiers apply. The paste
/// key shows the system edit menu at the key with its standard Paste, which the bar takes and hands
/// to `onPaste`. The bar serves as the key-input view's `inputAccessoryView` and, with the keyboard
/// hidden, docked at the bottom of the terminal (§7.3).
@MainActor
public final class AccessoryBarView: UIInputView {
    public static let height: CGFloat = 44
    /// How much of the scrolling group shows beside the fixed keys.
    static let scrollingGroupWidth: CGFloat = 96
    static let scrollingKeyWidth: CGFloat = 48

    public let latch: ModifierLatch
    /// The keys; setting a different configuration rebuilds the bar.
    public var configuration: AccessoryBarConfiguration {
        didSet {
            guard configuration != oldValue else { return }
            buildLayout()
        }
    }

    private let onInput: ([InputItem]) -> Void
    private let onComposer: () -> Void
    private let onPaste: () -> Void
    /// Shows the edit menu with Paste for the paste key.
    private lazy var pasteMenu = UIEditMenuInteraction(delegate: self)
    private weak var pasteKey: UIView?
    private var modifierButtons: [LatchModifier: UIButton] = [:]
    private var groupViews: [UIView] = []

    /// `onInput` receives what a sending key produces, with the latch's modifiers consumed;
    /// `onComposer` runs for the ✎ key; `onPaste` runs for the Paste of the paste key's edit menu,
    /// inside the system's paste action, so it may read the pasteboard without iOS asking.
    public init(
        latch: ModifierLatch,
        configuration: AccessoryBarConfiguration = .default,
        onInput: @escaping ([InputItem]) -> Void,
        onComposer: @escaping () -> Void,
        onPaste: @escaping () -> Void
    ) {
        self.latch = latch
        self.configuration = configuration
        self.onInput = onInput
        self.onComposer = onComposer
        self.onPaste = onPaste
        super.init(
            frame: CGRect(x: 0, y: 0, width: 0, height: Self.height),
            inputViewStyle: .keyboard
        )
        allowsSelfSizing = true
        autoresizingMask = .flexibleHeight
        addInteraction(pasteMenu)
        buildLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AccessoryBarView is built in code")
    }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.height)
    }

    private func buildLayout() {
        groupViews.forEach { $0.removeFromSuperview() }
        groupViews = []
        modifierButtons = [:]

        let fixedGroup = makeGroup(configuration.fixed)
        let scrollingGroup = makeGroup(configuration.scrollable)
        let scrollView = AccessoryBarScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(scrollingGroup)

        addSubview(fixedGroup)
        addSubview(scrollView)
        groupViews = [fixedGroup, scrollView]
        let content = scrollView.contentLayoutGuide
        // With no fixed keys the scrolling keys take the whole bar; with no scrolling keys the
        // fixed keys do.
        let scrollingWidth = if configuration.fixed.isEmpty {
            scrollView.widthAnchor.constraint(equalTo: safeAreaLayoutGuide.widthAnchor)
        } else if configuration.scrollable.isEmpty {
            scrollView.widthAnchor.constraint(equalToConstant: 0)
        } else {
            scrollView.widthAnchor.constraint(equalToConstant: Self.scrollingGroupWidth)
        }
        NSLayoutConstraint.activate([
            fixedGroup.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            fixedGroup.topAnchor.constraint(equalTo: topAnchor),
            fixedGroup.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: fixedGroup.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollingWidth,
            scrollingGroup.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollingGroup.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollingGroup.topAnchor.constraint(equalTo: content.topAnchor),
            scrollingGroup.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scrollingGroup.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            scrollingGroup.widthAnchor.constraint(
                equalToConstant: Self.scrollingKeyWidth * CGFloat(configuration.scrollable.count)
            ),
        ])
        setNeedsUpdateProperties()
    }

    private func makeGroup(_ items: [AccessoryBarItem]) -> UIStackView {
        let group = UIStackView(arrangedSubviews: items.map(makeKey))
        group.axis = .horizontal
        group.distribution = .fillEqually
        group.translatesAutoresizingMaskIntoConstraints = false
        return group
    }

    private func makeKey(for item: AccessoryBarItem) -> UIView {
        if item.key.action == .dPad {
            return DPadKeyView { [weak self] direction in self?.perform(direction.key.action) }
        }
        let button = AccessoryKeyButton(item: item) { [weak self] action in self?.perform(action) }
        if case let .modifier(modifier) = item.key.action { modifierButtons[modifier] = button }
        if item.key.action == .paste { pasteKey = button }
        return button
    }

    private func perform(_ action: AccessoryKeyAction) {
        switch action {
        case let .modifier(modifier):
            latch.tap(modifier, at: .now)
        case .composer:
            onComposer()
        case .paste:
            showPasteMenu()
        case .dPad:
            break
        case .send:
            let items = action.items(adding: latch.consume())
            UIDevice.current.playInputClick()
            onInput(items)
        }
    }

    /// The edit menu at the paste key (§7.5). Its Paste is the system's own, so iOS does not ask
    /// for permission when `onPaste` reads the pasteboard; it offers Paste only while the
    /// pasteboard holds text or an image, and shows nothing otherwise. The menu holds Paste alone:
    /// over the soft keyboard the responder chain reaches the terminal, which offers Copy too.
    private func showPasteMenu() {
        guard let pasteKey, pasteKey.window != nil else { return }
        let anchor = pasteKey.convert(CGPoint(x: pasteKey.bounds.midX, y: pasteKey.bounds.minY), to: self)
        pasteMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: anchor))
    }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            let pasteboard = UIPasteboard.general
            return pasteboard.hasStrings || pasteboard.hasImages
        }
        return super.canPerformAction(action, withSender: sender)
    }

    public override func paste(_ sender: Any?) {
        onPaste()
    }

    /// Reads the latch, so UIKit's observation tracking calls this again when a modifier changes.
    public override func updateProperties() {
        super.updateProperties()
        for (modifier, button) in modifierButtons {
            let state = latch.state(of: modifier)
            guard var configuration = button.configuration else { continue }
            configuration.background.backgroundColor = state == .off ? .clear : .tintColor.withAlphaComponent(0.3)
            var attributes = AttributeContainer()
            attributes.underlineStyle = state == .locked ? .single : nil
            configuration.attributedTitle = AttributedString(configuration.title ?? "", attributes: attributes)
            button.configuration = configuration
            button.accessibilityValue = switch state {
            case .off: nil
            case .oneShot: "on for the next key"
            case .locked: "locked"
            }
            if state == .off {
                button.accessibilityTraits.remove(.selected)
            } else {
                button.accessibilityTraits.insert(.selected)
            }
        }
    }
}

extension AccessoryBarView: UIInputViewAudioFeedback {
    public var enableInputClicksWhenVisible: Bool { true }
}

extension AccessoryBarView: @MainActor UIEditMenuInteractionDelegate {
    public func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        UIMenu(children: Self.pasteCommands(in: suggestedActions))
    }

    /// The system's Paste commands among `elements`, from nested menus too.
    private static func pasteCommands(in elements: [UIMenuElement]) -> [UIMenuElement] {
        elements.flatMap { element -> [UIMenuElement] in
            if let command = element as? UICommand {
                return command.action == #selector(paste(_:)) ? [command] : []
            }
            if let menu = element as? UIMenu { return pasteCommands(in: menu.children) }
            return []
        }
    }
}

/// The scrolling group's scroll view. Keys get their touches at once (no delay, so a key's own
/// swipe measures from the real touch-down point). It scrolls only for a drag that starts mostly
/// sideways and not on the D-pad; such a drag cancels the key it started on. An upward swipe on a
/// key stays with the key (its swipe-up alternate), and a drag on the D-pad stays with the D-pad.
private final class AccessoryBarScrollView: UIScrollView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        delaysContentTouches = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AccessoryBarScrollView is built in code")
    }

    /// A scroll takes the touch from a key (by default a control keeps it), never from the D-pad.
    override func touchesShouldCancel(in view: UIView) -> Bool {
        var current: UIView? = view
        while let candidate = current, candidate !== self {
            if candidate is DPadKeyView { return false }
            current = candidate.superview
        }
        return true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === panGestureRecognizer else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let translation = panGestureRecognizer.translation(in: self)
        let location = panGestureRecognizer.location(in: self)
        let start = CGPoint(x: location.x - translation.x, y: location.y - translation.y)
        var touched = hitTest(start, with: nil)
        while let view = touched, view !== self {
            if view is DPadKeyView { return false }
            touched = view.superview
        }
        let velocity = panGestureRecognizer.velocity(in: self)
        if abs(velocity.y) > abs(velocity.x) { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

/// One accessory bar key other than the D-pad. It tracks its own touch instead of using
/// `.touchUpInside`, so an upward swipe that leaves the key still sends its alternate.
private final class AccessoryKeyButton: UIButton {
    private let item: AccessoryBarItem
    private let onAction: (AccessoryKeyAction) -> Void
    private var touchStart: CGPoint?

    init(item: AccessoryBarItem, onAction: @escaping (AccessoryKeyAction) -> Void) {
        self.item = item
        self.onAction = onAction
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.plain()
        configuration.title = item.key.label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 1, bottom: 2, trailing: 1)
        configuration.titleLineBreakMode = .byClipping
        configuration.baseForegroundColor = .label
        configuration.background.cornerRadius = 6
        self.configuration = configuration
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.6
        accessibilityLabel = item.key.accessibilityLabel
        if let alternate = item.alternate {
            addAlternateCap(alternate)
            accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: alternate.accessibilityLabel) { [weak self] _ in
                    self?.onAction(alternate.action)
                    return true
                },
            ]
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AccessoryKeyButton is built in code")
    }

    private func addAlternateCap(_ alternate: AccessoryBarKey) {
        let cap = UILabel()
        cap.text = alternate.label
        cap.font = .systemFont(ofSize: 9)
        cap.textColor = .secondaryLabel
        cap.adjustsFontSizeToFitWidth = true
        cap.minimumScaleFactor = 0.6
        cap.isAccessibilityElement = false
        cap.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cap)
        NSLayoutConstraint.activate([
            cap.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            cap.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            cap.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 2),
        ])
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        touchStart = touch.location(in: self)
        return super.beginTracking(touch, with: event)
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        guard let start = touchStart, let touch else { return }
        touchStart = nil
        let location = touch.location(in: self)
        let translation = CGPoint(x: location.x - start.x, y: location.y - start.y)
        if let action = item.action(afterTouchMovedBy: translation, liftedOnKey: isTouchInside) {
            onAction(action)
        }
    }

    override func cancelTracking(with event: UIEvent?) {
        touchStart = nil
        super.cancelTracking(with: event)
    }

    /// VoiceOver's activate is a tap.
    override func accessibilityActivate() -> Bool {
        onAction(item.key.action)
        return true
    }
}

/// The D-pad key `✥` (§7.5): feeds its touch to a `DPadTracker` and sends the arrows it yields,
/// repeating on the tracker's schedule while the finger stays out.
private final class DPadKeyView: UIControl {
    private let onArrow: (DPadDirection) -> Void
    private var tracker = DPadTracker()
    private var touchStart: CGPoint?
    private var repeatTask: Task<Void, Never>?

    init(onArrow: @escaping (DPadDirection) -> Void) {
        self.onArrow = onArrow
        super.init(frame: .zero)
        let cap = UILabel()
        cap.text = AccessoryBarKey.dPad.label
        cap.textAlignment = .center
        cap.textColor = .label
        cap.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cap)
        NSLayoutConstraint.activate([
            cap.centerXAnchor.constraint(equalTo: centerXAnchor),
            cap.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        layer.cornerRadius = 6
        isAccessibilityElement = true
        accessibilityLabel = AccessoryBarKey.dPad.accessibilityLabel
        accessibilityTraits = .adjustable
        accessibilityHint = "Swipe up or down to send an up or down arrow."
        accessibilityCustomActions = [DPadDirection.left, .right].map { direction in
            UIAccessibilityCustomAction(name: direction.key.accessibilityLabel) { [weak self] _ in
                self?.onArrow(direction)
                return true
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("DPadKeyView is built in code")
    }

    override func accessibilityIncrement() {
        onArrow(.up)
    }

    override func accessibilityDecrement() {
        onArrow(.down)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        touchStart = touch.location(in: self)
        tracker = DPadTracker()
        backgroundColor = .tintColor.withAlphaComponent(0.2)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard let start = touchStart else { return false }
        let location = touch.location(in: self)
        let translation = CGPoint(x: location.x - start.x, y: location.y - start.y)
        if let arrow = tracker.move(to: translation, at: .now) {
            onArrow(arrow)
            scheduleRepeats()
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        finish()
    }

    override func cancelTracking(with event: UIEvent?) {
        finish()
    }

    private func finish() {
        tracker.end()
        touchStart = nil
        repeatTask?.cancel()
        repeatTask = nil
        backgroundColor = nil
    }

    /// Sleeps until each repeat the tracker schedules and sends it; stops when none is scheduled.
    private func scheduleRepeats() {
        repeatTask?.cancel()
        repeatTask = Task { [weak self] in
            while true {
                guard let due = self?.tracker.nextRepeatAt else { return }
                do { try await ContinuousClock().sleep(until: due) } catch { return }
                guard let self else { return }
                if let arrow = self.tracker.tick(at: .now) { self.onArrow(arrow) }
            }
        }
    }
}
#endif
