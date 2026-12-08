import IWezModel

/// The input chip's text (§6.6) in two parts: `kept`, which never truncates (up to and including
/// the host alias), and `rest` (" › workspace › tab"), which truncates in its middle when the
/// header is narrow.
struct TerminalInputChipLabel: Equatable {
    enum Style: Equatable {
        /// Input is armed for the pane.
        case armed
        /// Another window claimed the pane's input lock (§7.7).
        case claimedElsewhere
        /// Input is off (the host is not live).
        case off
    }

    var kept: String
    var rest: String
    var style: Style

    var text: String { kept + rest }

    /// "⌨︎ typing into mac" and " › app › tests".
    static func armed(host: String, workspace: String?, tab: String?) -> TerminalInputChipLabel {
        let kept = TerminalInputText.chip(host: host, workspace: nil, tab: nil)
        let full = TerminalInputText.chip(host: host, workspace: workspace, tab: tab)
        guard full.hasPrefix(kept) else { return TerminalInputChipLabel(kept: full, rest: "", style: .armed) }
        return TerminalInputChipLabel(kept: kept, rest: String(full.dropFirst(kept.count)), style: .armed)
    }

    /// The chip of `input`'s screen, nil while it shows none.
    @MainActor
    static func of(_ input: TerminalInputController, stores: IWezStores) -> TerminalInputChipLabel? {
        guard let text = input.chipText else { return nil }
        if let pane = input.armedPane {
            let location = stores.model.location(of: pane)
            return armed(
                host: stores.hosts.status(of: pane.host)?.alias ?? "", workspace: location?.workspace.name,
                tab: location?.tab.name)
        }
        return TerminalInputChipLabel(kept: text, rest: "", style: input.claimedElsewhere != nil ? .claimedElsewhere : .off)
    }
}

#if canImport(UIKit)
import SwiftUI
import UIKit

/// A horizontal paging swipe for the header capsule and the bottom bar (DESIGN §7.3): direct
/// touches only, axis-locked, speed or travel thresholds, clear of the screen edges, and a finger
/// that rested first never pages. Plays the page's haptic, and reports when the swipe begins and
/// ends (the key row's 0.3 s rule, §6.6), whether or not it pages.
struct PagingSwipeGesture: UIGestureRecognizerRepresentable {
    /// Returns the haptic of the page it made, nil when there is nothing that way.
    let onPage: @MainActor (PageDirection) -> PageHaptic?
    /// True when the swipe begins, false when it ends or is cancelled.
    let onActiveChange: @MainActor (Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        guard let view = recognizer.view else { return }
        switch recognizer.state {
        case .began:
            context.coordinator.held = ProcessInfo.processInfo.systemUptime - context.coordinator.touchDown
            onActiveChange(true)
        case .ended:
            onActiveChange(false)
            let width = view.window?.bounds.width ?? view.bounds.width
            guard let direction = PagingGesture.direction(
                translation: recognizer.translation(in: view), velocity: recognizer.velocity(in: view), width: width,
                heldBeforeMoving: context.coordinator.held),
                let haptic = onPage(direction)
            else { return }
            haptic.play(in: view)
        case .cancelled:
            onActiveChange(false)
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        fileprivate var touchDown: TimeInterval = 0
        /// Where the finger went down, in window points: the start the edge rules judge.
        fileprivate var touchDownLocation: CGPoint = .zero
        fileprivate var held: TimeInterval = 0

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            touchDown = touch.timestamp
            touchDownLocation = touch.location(in: nil)
            return true
        }

        /// Judged from the touch-down point: the pan's translation when it asks to begin does not
        /// cover all the movement since then and can be zero.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer, let window = pan.view?.window else { return false }
            let axis = PagingGesture.axis(from: touchDownLocation, to: pan.location(in: window))
            guard axis == .horizontal else { return false }
            return PagingGesture.accepts(start: touchDownLocation, windowSize: window.bounds.size, axis: .horizontal)
        }
    }
}

/// The header capsule (§7.2): `host · workspace › tab`, the pane dots grouped by tab with the
/// current pane's dot highlighted, the input chip and the phone-size chip (§10.6) beside the dots
/// while they show, and the ⌨︎ button. A horizontal swipe on it switches workspaces (§7.3). While
/// the keyboard is up the bottom bar is gone, and the dots jump to their pane.
struct TerminalHeader: View {
    let title: String
    let tabs: [ShownTab]
    let current: PaneRef
    let dotsTappable: Bool
    let onSelectPane: @MainActor (PaneRef) -> Void
    let onSwitchWorkspace: @MainActor (PageDirection) -> PageHaptic?
    /// The workspace swipe began (true) or ended (false).
    let onSwipeActive: @MainActor (Bool) -> Void
    let keyboardButton: TerminalKeyboardButton
    let inputChip: TerminalInputChip?
    var phoneSizeChip: TerminalPhoneSizeChip?

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 3) {
                summary
                if !tabs.isEmpty || inputChip != nil || phoneSizeChip != nil {
                    HStack(spacing: 6) {
                        if !tabs.isEmpty {
                            dots
                                .fixedSize()
                                .accessibilityHidden(true)
                        }
                        inputChip
                        phoneSizeChip
                    }
                }
            }
            keyboardButton
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .contentShape(Capsule())
        .gesture(PagingSwipeGesture(onPage: onSwitchWorkspace, onActiveChange: onSwipeActive))
    }

    /// The header's accessibility element: the title, with the pane position as its value. The
    /// dots are hidden from accessibility; their jumps are the element's pane actions.
    private var summary: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityLabel(title)
            .accessibilityValue(positionDescription)
            .accessibilityIdentifier("terminal.header")
            .accessibilityAction(named: "Next workspace") { _ = onSwitchWorkspace(.next) }
            .accessibilityAction(named: "Previous workspace") { _ = onSwitchWorkspace(.previous) }
            .accessibilityActions {
                if dotsTappable, let next = neighbour(1) {
                    Button("Next pane") { onSelectPane(next) }
                }
                if dotsTappable, let previous = neighbour(-1) {
                    Button("Previous pane") { onSelectPane(previous) }
                }
            }
    }

    private var dots: some View {
        HStack(spacing: dotsTappable ? 2 : 8) {
            ForEach(tabs) { tab in
                HStack(spacing: dotsTappable ? 0 : 3) {
                    ForEach(tab.panes) { pane in dot(pane.ref) }
                }
            }
        }
    }

    @ViewBuilder
    private func dot(_ pane: PaneRef) -> some View {
        let circle = Circle()
            .fill(pane == current ? Color.primary : Color.secondary.opacity(0.45))
            .frame(width: 6, height: 6)
        if dotsTappable {
            Button { onSelectPane(pane) } label: {
                circle
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            circle
        }
    }

    private var panes: [PaneRef] { tabs.flatMap(\.panes).map(\.ref) }

    private func neighbour(_ offset: Int) -> PaneRef? {
        guard let index = panes.firstIndex(of: current), panes.indices.contains(index + offset) else { return nil }
        return panes[index + offset]
    }

    private var positionDescription: String {
        guard let index = panes.firstIndex(of: current) else { return "" }
        return "pane \(index + 1) of \(panes.count)"
    }
}

/// The header's ⌨︎ button (§6.6, §7.2): raises or hides the accessory bar without the keyboard,
/// hides the soft keyboard while it is up, or focuses the terminal for a hardware keyboard.
/// Disabled while the host is not live and nothing is up to hide (§4.6).
struct TerminalKeyboardButton: View {
    let systemImage: String
    let label: String
    let isEnabled: Bool
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.5))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier("terminal.keyboardButton")
    }
}

/// The input chip (§6.6): "⌨︎ typing into mac › app › tests" while input is armed, "⌨︎ typing
/// in another window" once another window claimed the pane (§7.7), or why input is off while the
/// user is set up to type into a host that is not live. The part up to the host alias never
/// truncates; a narrow header truncates the middle of the workspace and tab instead. It sits in the
/// header capsule, over its material, in semantic colours that read in light and dark appearance:
/// primary text on the accent tint while armed, primary text on an orange tint while another
/// window types into the pane, secondary text on the system fill otherwise.
struct TerminalInputChip: View {
    let label: TerminalInputChipLabel

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: label.kept)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            if !label.rest.isEmpty {
                Text(verbatim: label.rest)
                    .truncationMode(.middle)
            }
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
        .foregroundStyle(label.style == .off ? Color.secondary : Color.primary)
        .padding(.horizontal, 7)
        .padding(.vertical, 1)
        .background(background, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.text.replacingOccurrences(of: "⌨︎ ", with: ""))
        .accessibilityIdentifier("terminal.inputChip")
    }

    private var background: Color {
        switch label.style {
        case .armed: Color.accentColor.opacity(0.2)
        case .claimedElsewhere: Color.orange.opacity(0.28)
        case .off: Color(uiColor: .tertiarySystemFill)
        }
    }
}

/// The phone-size chip (§10.6) while the viewed pane has a `PhoneSizeStore` record: its state
/// ("Phone size 60×30", "The desktop changed the size to …"), and, while offered, a tap restores
/// the desktop size. A header too narrow for the full text (an iPhone in portrait) shows the
/// compact one ("60×30 · Restore"); VoiceOver always hears the whole state.
struct TerminalPhoneSizeChip: View {
    let label: PhoneSizeChipLabel
    let onRestore: @MainActor () -> Void

    var body: some View {
        Button(action: onRestore) {
            ViewThatFits(in: .horizontal) {
                content(label.text)
                content(label.compactText)
            }
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .background(Color.orange.opacity(0.28), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!label.offersRestore)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label.accessibilityText)
        .accessibilityAddTraits(label.offersRestore ? .isButton : [])
        .accessibilityAction { if label.offersRestore { onRestore() } }
        .accessibilityIdentifier("terminal.phoneSizeChip")
    }

    private func content(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "iphone")
            Text(verbatim: text)
                .truncationMode(.middle)
            if label.offersRestore {
                Text(verbatim: "· Restore")
                    .fixedSize()
            }
        }
    }
}

/// The bottom navigation bar (§7.3, Safari-style): the pane's title verbatim; a horizontal swipe
/// pages through the tab-major sequence, a tap opens the jump palette, and a long-press opens the
/// workspace overview (§10.5). A long-press beats a flick: a finger that rested before moving
/// never pages (`PagingGesture`).
struct TerminalBottomBar: View {
    let title: String
    let canGoPrevious: Bool
    let canGoNext: Bool
    let onOpenPalette: @MainActor () -> Void
    let onPage: @MainActor (PageDirection) -> PageHaptic?
    let onOverview: @MainActor () -> Void
    /// The page swipe began (true) or ended (false).
    let onSwipeActive: @MainActor (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.left")
                .opacity(canGoPrevious ? 1 : 0.25)
            Text(title)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)
            Image(systemName: "chevron.right")
                .opacity(canGoNext ? 1 : 0.25)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(.regularMaterial, in: Capsule())
        .contentShape(Capsule())
        .gesture(
            LongPressGesture(minimumDuration: PagingGesture.longPressDuration)
                .exclusively(before: TapGesture())
                .onEnded { gesture in
                    if case .first = gesture { onOverview() } else { onOpenPalette() }
                })
        .gesture(PagingSwipeGesture(onPage: onPage, onActiveChange: onSwipeActive))
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint("Opens the jump palette")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("terminal.bottomBar")
        .accessibilityAction { onOpenPalette() }
        .accessibilityAction(named: "Next pane") { _ = onPage(.next) }
        .accessibilityAction(named: "Previous pane") { _ = onPage(.previous) }
        .accessibilityAction(named: "Workspace overview") { onOverview() }
    }
}

/// Status over the pane (§4.6, §7.2): the host's chip while it is not live, "stale · N m" while
/// the rows come from the snapshot cache, and "pane closed", a connecting state or "empty pane"
/// in the middle.
struct TerminalPaneStatus: View {
    let feed: TerminalPaneFeed
    let chip: HostChip
    let staleLabel: String?

    var body: some View {
        ZStack {
            VStack {
                HStack(spacing: 6) {
                    Spacer()
                    if feed.hasFrame, chip != .live { badge(chip.label) }
                    if feed.isRestored, let staleLabel { badge(staleLabel) }
                }
                Spacer()
            }
            .padding(8)
            center
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var center: some View {
        if feed.isGone {
            badge("pane closed")
        } else if !feed.hasFrame {
            if chip == .live {
                ProgressView()
            } else {
                badge(chip.label)
            }
        } else if feed.isEmpty {
            Text("empty pane")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
    }
}

/// Turns off the navigation controller's content back swipe while the terminal is shown, so it
/// never eats pane flicks; the left-edge back swipe stays (§7.3).
struct ContentPopGestureDisabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private weak var disabled: UIGestureRecognizer?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            disableContentPop()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            disableContentPop()
        }

        private func disableContentPop() {
            guard disabled == nil, let recognizer = navigationController?.interactiveContentPopGestureRecognizer,
                recognizer.isEnabled
            else { return }
            recognizer.isEnabled = false
            disabled = recognizer
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            disabled?.isEnabled = true
            disabled = nil
        }
    }
}
#endif
