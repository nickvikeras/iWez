#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI
import UIKit

/// The Terminal screen (DESIGN §7.2, §7.3, §7.7): the header capsule with the ⌨︎ button and the
/// input chip, one pane's content (on iPad, the tab's real splits when they fit), the key row, the
/// bottom navigation bar, and the accessory bar while input is armed. Push it on the app's
/// navigation stack (or make it the iPad detail's root); it pages between panes and switches
/// workspaces itself, and goes back when its pane closes with no neighbour to page to.
///
/// Input follows §6.6 through a `TerminalInputController`: a tap on the content raises the soft
/// keyboard, the ⌨︎ button docks the accessory bar without it, and a hardware keyboard types into
/// the focused terminal. Every pane change, the scene leaving the foreground, the screen going
/// away and the host not being live disarm input.
///
/// The environment must hold `HostDirectory`, `AppRouter`, `InputSettings` and `ComposerDrafts`.
/// The screen applies `.actionSheets()`, which reuses a controller installed higher up. It
/// publishes its §7.6 commands as `.focusedSceneValue(\.terminalCommands, …)`.
public struct TerminalScreen: View {
    @State private var session: TerminalSession
    @State private var input: TerminalInputController
    @State private var keyboard: TerminalKeyboard
    @State private var commands: TerminalScreenCommands
    @State private var overview: WorkspaceOverviewModel
    private let stores: IWezStores
    private let onOpenPalette: @MainActor () -> Void
    private let onShowPane: @MainActor (PaneRef) -> Void
    private let onDismiss: (@MainActor () -> Void)?

    /// - Parameters:
    ///   - pane: The pane shown first.
    ///   - stores: The app's stores.
    ///   - hostActor: The `HostActor` of a host id (the header swipe can move to another host).
    ///   - snapshots: The app's one registry of live rows for the snapshot cache.
    ///   - onOpenPalette: Opens the jump palette (a tap on the bottom bar).
    ///   - onShowPane: Called with the pane on screen when the screen appears and whenever it
    ///     shows another pane.
    ///   - onDismiss: Leaves the screen when its pane closed with no neighbour; nil uses the
    ///     navigation stack's `dismiss`.
    public init(
        pane: PaneRef, stores: IWezStores, hostActor: @escaping @MainActor (UUID) -> HostActor?,
        snapshots: TerminalSnapshotRegistry, onOpenPalette: @escaping @MainActor () -> Void,
        onShowPane: @escaping @MainActor (PaneRef) -> Void,
        onDismiss: (@MainActor () -> Void)?
    ) {
        let session = TerminalSession(pane: pane, stores: stores, hostActor: hostActor, registry: snapshots)
        let input = TerminalInputController(stores: stores, hostActor: hostActor)
        _session = State(initialValue: session)
        _input = State(initialValue: input)
        _keyboard = State(initialValue: TerminalKeyboard(input: input))
        _commands = State(initialValue: TerminalScreenCommands(session: session, input: input, paneView: TerminalPaneViewLink()))
        _overview = State(initialValue: WorkspaceOverviewModel(
            session: session, stores: stores, hostActor: hostActor, registry: snapshots))
        self.stores = stores
        self.onOpenPalette = onOpenPalette
        self.onShowPane = onShowPane
        self.onDismiss = onDismiss
    }

    public var body: some View {
        TerminalScreenContent(
            session: session, input: input, keyboard: keyboard, commands: commands, overview: overview, stores: stores,
            onOpenPalette: onOpenPalette, onShowPane: onShowPane, onDismiss: onDismiss
        )
        .actionSheets()
    }
}

/// The screen below `.actionSheets()`, so it can read the scene's `ActionController`.
private struct TerminalScreenContent: View {
    let session: TerminalSession
    let input: TerminalInputController
    let keyboard: TerminalKeyboard
    let commands: TerminalScreenCommands
    let overview: WorkspaceOverviewModel
    let stores: IWezStores
    let onOpenPalette: @MainActor () -> Void
    let onShowPane: @MainActor (PaneRef) -> Void
    let onDismiss: (@MainActor () -> Void)?

    @State private var isCopySheetShown = false
    @State private var isDeviceUnlocked = true
    @State private var reader = ReaderEntry()
    /// The workspace overview (§10.5) is up.
    @State private var isOverviewShown = false
    /// The content area's size (`TerminalScreenCommands.contentAreaSize`), kept here too so the
    /// automatic resize to phone sees it change.
    @State private var contentAreaSize: CGSize = .zero

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.displayScale) private var displayScale
    @Environment(ActionController.self) private var actions
    @Environment(InputSettings.self) private var inputSettings
    @Environment(ComposerDrafts.self) private var drafts
    @Environment(HostDirectory.self) private var directory
    /// Installed only by an agent-run exercise (`ExerciseRunner`).
    @Environment(ExerciseScreens.self) private var exerciseScreens: ExerciseScreens?
    /// The scene's router, for whether the jump palette sheet covers the screen.
    @Environment(AppRouter.self) private var router
    @Environment(\.isCoveredByAppLock) private var isCoveredByAppLock

    var body: some View {
        let current = session.current
        let location = stores.model.location(of: current)
        let autoResize = autoPhoneResizeConditions
        // Under the app lock's cover the screen stays mounted, but its commands are not offered.
        let offeredCommands: TerminalScreenCommands? = isCoveredByAppLock ? nil : commands
        content
            // Toolbar items are hosted apart from the screen, so each hides itself under the app
            // lock's cover (§6.3); the root hides the screen.
            .toolbar {
                ToolbarItem(placement: .principal) {
                    TerminalHeader(
                        title: headerTitle(for: current), tabs: location?.workspace.tabs ?? [], current: current,
                        dotsTappable: input.isSoftKeyboardUp, onSelectPane: { session.go(to: $0) },
                        onSwitchWorkspace: { session.switchWorkspace($0) },
                        onSwipeActive: { input.scrollOrPageGesture(active: $0) }, keyboardButton: keyboardButton,
                        inputChip: TerminalInputChipLabel.of(input, stores: stores).map(TerminalInputChip.init(label:)),
                        phoneSizeChip: phoneSizeChip(for: current))
                    .accessibilityHidden(isCoveredByAppLock)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    actionsMenu(location)
                        .accessibilityHidden(isCoveredByAppLock)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .top, spacing: 0) {
                if horizontalSizeClass == .regular, let location {
                    tabStrip(location.workspace, current: current)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomAccessories(location) }
            .background { TerminalGestureDeferralHost(defersBottomEdge: input.isAccessoryBarDocked) }
            .background { ContentPopGestureDisabler() }
            .background { TerminalKeyInputHost(keyboard: keyboard) }
            .focusedSceneValue(\.terminalCommands, offeredCommands)
            .focusedSceneValue(\.workspaceOverview, isCoveredByAppLock ? nil : WorkspaceOverviewOpener(open: showOverview))
            .modifier(TerminalInputPresentations(
                input: input, stores: stores, drafts: drafts, isCopySheetShown: $isCopySheetShown,
                session: session, copySheet: commands.copySheet, title: headerTitle(for:),
                afterDismiss: { keyboard.focusIfHardwareKeyboard(on: .ownPresentationClosed) }))
            .readerPresentation(
                reader, feed: session.currentFeed, title: headerTitle(for: current),
                onDismiss: { keyboard.focusIfHardwareKeyboard(on: .ownPresentationClosed) })
            .workspaceOverview(
                overview, isPresented: $isOverviewShown.hidden(whileCovered: isCoveredByAppLock),
                onDismiss: { keyboard.focusIfHardwareKeyboard(on: .ownPresentationClosed) })
            .savedCommandsPresentation(
                input: input, saved: inputSettings.savedCommands, covered: isCoveredByAppLock,
                afterDismiss: { keyboard.focusIfHardwareKeyboard(on: .ownPresentationClosed) })
            .imagePastePresentation(
                commands.imagePaste, afterDismiss: { keyboard.focusIfHardwareKeyboard(on: .ownPresentationClosed) })
            .onAppear {
                commands.actions = actions
                // Cmd+C copies the selection, or the rows on screen without one (§7.6, §10.5).
                keyboard.onCopy = { [commands, session] in
                    if let view = commands.paneView.view, view.feed === session.currentFeed, view.copySelection() { return }
                    commands.copyVisibleRows()
                }
                // The system's Close (Cmd+W) on the focused terminal asks to close the pane (§7.6, §7.10).
                keyboard.onClose = { [commands] in commands.closePane() }
                // Dictation and the keyboard's candidate UI sit at the terminal cursor (§10.5).
                keyboard.keyInput.caretRectProvider = { [commands, session, weak keyInput = keyboard.keyInput] in
                    guard let keyInput, let view = commands.paneView.view, view.feed === session.currentFeed else { return nil }
                    return view.cursorRect(in: keyInput)
                }
                // Paste with an image and no text uploads it to the host (§10.5).
                keyboard.onPasteImage = { [commands] in commands.pasteImage() }
                commands.imagePaste.uploadDirectory = { [directory] in
                    directory.records.record(id: $0)?.uploadDirectory ?? HostRecord.defaultUploadDirectory
                }
                isDeviceUnlocked = UIApplication.shared.isProtectedDataAvailable
                session.setSceneVisible(scenePhase != .background)
                session.appear()
                session.setForeground(scenePhase == .active)
                input.setSceneForeground(scenePhase == .active)
                input.show(pane: session.current)
                onShowPane(session.current)
                exerciseScreens?.appeared(TerminalExerciseScreen(
                    session: session, input: input, keyboard: keyboard, commands: commands, reader: reader,
                    isCopySheetShown: $isCopySheetShown, overview: overview, isOverviewShown: $isOverviewShown,
                    showOverview: showOverview))
            }
            .onDisappear {
                exerciseScreens?.disappeared(ObjectIdentifier(session))
                session.disappear()
                keyboard.unfocusTerminal()
                input.show(pane: nil)
                // Leaving the screen leaves the pane: its desktop size comes back (§10.6).
                actions.leftPane(session.current, now: nil)
            }
            .onChange(of: scenePhase) { _, phase in
                session.setSceneVisible(phase != .background)
                session.setForeground(phase == .active)
                input.setSceneForeground(phase == .active)
            }
            .onChange(of: session.current) { previous, pane in
                input.show(pane: pane)
                onShowPane(pane)
                // Paging or jumping away from a pane resized to the phone restores it (§10.6).
                actions.leftPane(previous, now: pane)
            }
            // Settings' "Resize to phone automatically" (§10.6).
            .modifier(AutoPhoneResizeTrigger(conditions: autoResize) { [actions] pane, fit in
                actions.resizeToPhoneAutomatically(pane, fitting: fit)
            })
            .onChange(of: stores.hosts.isLive(current.host), initial: true) { input.refreshLive() }
            .onChange(of: hardwareKeyboardAttached, initial: true) { _, attached in
                keyboard.setHardwareKeyboardAttached(attached)
            }
            .onChange(of: keyboard.keyboardFrameHeight, initial: true) { _, height in
                input.setKeyboardFrameHeight(height)
            }
            .onChange(of: inputSettings.keyMappings, initial: true) { _, mappings in
                input.keyMappings = mappings
                keyboard.keyInput.keyMappings = mappings
            }
            .onChange(of: inputSettings.accessoryBar, initial: true) { _, bar in
                keyboard.keyInput.accessoryBarConfiguration = bar
                keyboard.dockedBar.configuration = bar
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                isDeviceUnlocked = true
                input.deviceUnlocked()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                isDeviceUnlocked = false
            }
            .onChange(of: router.isPaletteShown, initial: true) { _, shown in session.setCovered(.palette, shown) }
            .onChange(of: location.map { PaneSequence(workspace: $0.workspace).panes } ?? []) { session.modelChanged() }
            .onChange(of: session.wantsDismiss) { _, wantsDismiss in
                guard wantsDismiss else { return }
                if let onDismiss { onDismiss() } else { dismiss() }
            }
            .onChange(of: session.currentHostActorID) {
                session.hostActorChanged()
                input.hostActorChanged()
            }
    }

    // MARK: Content

    /// The focused pane alone, or on iPad the tab's real splits (§7.7, `TerminalSplitArea`).
    private var content: some View {
        TerminalSplitArea(
            session: session, tab: stores.model.location(of: session.current)?.tab, device: deviceClass,
            holdsPhoneSize: stores.phoneSizes.record(for: session.current) != nil,
            commandLink: commands.paneView,
            split: { ref, link in
                ZStack {
                    paneView(ref, link: link)
                    paneStatus(ref)
                }
            },
            single: {
                ZStack {
                    paneView(session.current, link: commands.paneView)
                        .id(session.current)
                        .transition(.push(from: session.lastPageDirection == .next ? .trailing : .leading))
                    paneStatus(session.current)
                }
            })
        .animation(.snappy(duration: 0.25), value: session.current)
        .clipped()
        // Resize to phone sizes the pane for this whole area, not for the split it shows in (§10.6).
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            commands.contentAreaSize = size
            contentAreaSize = size
        }
    }

    /// One pane's content. A tap or the start of a selection in a split that is not focused focuses
    /// it, locally only, so Cmd+C copies that selection; a tap on the focused pane asks for the
    /// keyboard (§6.6, §7.7, `TerminalSplitFocus`).
    private func paneView(_ ref: PaneRef, link: TerminalPaneViewLink) -> some View {
        TerminalPaneView(
            feed: session.feed(for: ref), device: deviceClass, link: link, onPage: { session.page($0) },
            onTap: { respond(to: .tap, in: ref) },
            onOpenCopySheet: {
                session.go(to: ref)
                isCopySheetShown = true
            },
            onSelectionBegan: { respond(to: .selection, in: ref) },
            onScrollGesture: { input.scrollOrPageGesture(active: $0) },
            gestureSettings: ContentGestureSettings(directory.settings),
            inputArmed: { input.armedPane == ref },
            onWheel: { input.sendWheel($0, to: ref) },
            onTabPage: { commands.pageTab($0) },
            onOverview: { showOverview() })
    }

    private func respond(to interaction: TerminalSplitFocus.Interaction, in ref: PaneRef) {
        switch TerminalSplitFocus.response(to: interaction, in: ref, current: session.current, isInputLive: input.isLive) {
        case let .focus(pane):
            session.go(to: pane)
        case .raiseKeyboard:
            keyboard.focusTerminal()
        case .none:
            break
        }
    }

    /// The host's chip, "stale · N m", and the pane's state over one pane (§4.6).
    private func paneStatus(_ ref: PaneRef) -> some View {
        let feed = session.feed(for: ref)
        return TimelineView(.periodic(from: .now, by: 30)) { context in
            TerminalPaneStatus(
                feed: feed, chip: stores.hosts.chip(for: ref.host, now: context.date),
                staleLabel: stores.model.staleLabel(host: ref.host, now: context.date))
        }
    }

    private var deviceClass: TerminalDeviceClass {
        TerminalDeviceClass(
            horizontalRegular: horizontalSizeClass == .regular, verticalRegular: verticalSizeClass != .compact)
    }

    /// A launch option can stand in for the system's answer on agent runs (§6.6, §7.6).
    private var hardwareKeyboardAttached: Bool {
        let attached = keyboard.hardwareMonitor.isAttached
        return directory.launchOptions.hardwareKeyboardOverride ?? attached
    }

    /// `host · workspace › tab` (§7.2), names per §7.1.
    private func headerTitle(for pane: PaneRef) -> String {
        let host = stores.hosts.status(of: pane.host)?.alias ?? ""
        guard let location = stores.model.location(of: pane) else { return host }
        return "\(host) · \(location.workspace.name) › \(location.tab.name)"
    }

    /// Opens the workspace overview (§10.5). It only browses, so the terminal lets go of the keys
    /// while it is up.
    private func showOverview() {
        keyboard.unfocusTerminal()
        isOverviewShown = true
    }

    // MARK: Header

    /// The soft keyboard comes first: its keys can be on screen while a hardware keyboard is
    /// attached too, and the button then hides it.
    private var keyboardButton: TerminalKeyboardButton {
        let (systemImage, label): (String, String) =
            if input.isSoftKeyboardUp {
                ("keyboard.chevron.compact.down", "Hide keyboard")
            } else if input.isHardwareKeyboardAttached {
                input.isTerminalFocused
                    ? ("keyboard.fill", "Stop typing into the terminal") : ("keyboard", "Type into the terminal")
            } else if input.isAccessoryBarDocked {
                ("keyboard.fill", "Hide accessory bar")
            } else {
                ("keyboard", "Show accessory bar")
            }
        return TerminalKeyboardButton(
            systemImage: systemImage, label: label, isEnabled: input.isLive || input.wantsInput,
            action: keyboardButtonTapped)
    }

    private func keyboardButtonTapped() {
        if input.isSoftKeyboardUp {
            keyboard.unfocusTerminal()
            input.setAccessoryBarRequested(false)
        } else if input.isHardwareKeyboardAttached {
            if input.isTerminalFocused { keyboard.unfocusTerminal() } else { keyboard.focusTerminal() }
        } else {
            input.setAccessoryBarRequested(!input.accessoryBarRequested)
        }
    }

    /// The pane menu and the tab menu (§7.10).
    private func actionsMenu(_ location: (workspace: ShownWorkspace, tab: ShownTab, pane: ShownPane)?) -> some View {
        Menu {
            if let location {
                Section("Pane") {
                    PaneActionsMenu(
                        pane: location.pane.ref, includesClose: location.tab.panes.count > 1, phoneFit: phoneFit)
                    ReaderMenuButton(entry: reader)
                    TerminalPaneInputMenuItems(commands: commands, isLive: input.isLive)
                }
                Section("Tab") {
                    TabActionsMenu(tab: location.tab)
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .disabled(location == nil)
        .accessibilityLabel("Pane and tab actions")
        .accessibilityIdentifier("terminal.actionsMenu")
    }

    /// The cells the current pane gets at 1:1 once the resize zooms it alone into the content area,
    /// for resize to phone (§10.6).
    private func phoneFit() -> TerminalSize? {
        commands.phoneFitSize
    }

    /// The phone-size chip while the pane on screen was resized to the phone (§10.6).
    private func phoneSizeChip(for pane: PaneRef) -> TerminalPhoneSizeChip? {
        guard let record = stores.phoneSizes.record(for: pane) else { return nil }
        return TerminalPhoneSizeChip(label: PhoneSizeChipLabel(record), onRestore: { actions.restorePaneSize(pane) })
    }

    /// What `AutoPhoneResize` decides on for the pane on screen (§10.6); only the pane and the
    /// background count while the setting is off. The pane gets the cells of the content area at 1:1,
    /// as a confirmed resize does before any pinch. On iPad it does not show alone while its window
    /// can show the tab as real splits (§7.7, `TerminalSplitLayout.fitsWindow`, as
    /// `TerminalSplitArea` decides).
    private var autoPhoneResizeConditions: AutoPhoneResize.Conditions {
        let pane = session.current
        var conditions = AutoPhoneResize.Conditions(pane: pane, restoreAllCount: stores.phoneSizes.restoreAllCount)
        guard actions.isAutoPhoneResizeOn else { return conditions }
        let tab = stores.model.location(of: pane)?.tab
        conditions.isOn = true
        conditions.isForeground = scenePhase == .active
        conditions.isCovered = router.isPaletteShown || isOverviewShown
        conditions.isSoftKeyboardUp = input.isSoftKeyboardUp
        conditions.isLive = actions.isEnabled(host: pane.host) && tab != nil
        conditions.hasRecord = stores.phoneSizes.record(for: pane) != nil
        conditions.showsAlone = !(tab.map {
            TerminalSplitLayout.fitsWindow(
                $0, device: deviceClass, layout: router.layout, width: router.windowWidth, scale: displayScale)
        } ?? false)
        conditions.fit = TerminalZoom.phoneFitSize(
            contentArea: contentAreaSize, mode: nil, current: TerminalZoom.oneToOneFontSize, scale: displayScale)
        return conditions
    }

    /// iPad (§7.7): the workspace's tabs; a tap shows that pane locally only. `+` is New tab.
    private func tabStrip(_ workspace: ShownWorkspace, current: PaneRef) -> some View {
        HStack(spacing: 0) {
            TabStrip(
                tabs: workspace.tabs, current: current, window: WorkspaceWindowRequest(workspace),
                onSelect: { session.go(to: $0) })
            Button {
                actions.newTab(from: current)
            } label: {
                Image(systemName: "plus")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!actions.isEnabled(host: current.host))
            .accessibilityLabel("New tab in \(workspace.name)")
            .padding(.trailing, 8)
        }
        .background(.bar)
    }

    // MARK: Bottom

    /// The key row, the bottom bar (collapsed while the keyboard is up, §7.3) and the docked
    /// accessory bar.
    private func bottomAccessories(_ location: (workspace: ShownWorkspace, tab: ShownTab, pane: ShownPane)?) -> some View {
        let current = session.current
        let sequence = session.sequence
        let keyRow = inputSettings.keyRow
        let keyRowPresent = keyRow.visibility == .everyPane || input.armedPane != nil
        let keyRowShown = input.isKeyRowShown(
            visibility: keyRow.visibility, foreground: scenePhase == .active, unlocked: isDeviceUnlocked)
        return VStack(spacing: 0) {
            if keyRowPresent, !keyRow.keys.isEmpty {
                // Kept in the layout while hidden, so the content does not jump on every page.
                KeyRowBar(configuration: keyRow, gate: input.keyRowGate, onKey: { input.keyRowTapped($0) })
                    .padding(.top, 4)
                    .opacity(keyRowShown ? 1 : 0)
                    .allowsHitTesting(keyRowShown)
                    .disabled(!input.isLive)
                    .accessibilityHidden(!keyRowShown)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Key row")
                    .accessibilityIdentifier("terminal.keyRow")
            }
            if !input.isSoftKeyboardUp {
                TerminalBottomBar(
                    title: location?.pane.title ?? "",
                    canGoPrevious: sequence?.step(from: current, .previous) != nil,
                    canGoNext: sequence?.step(from: current, .next) != nil,
                    onOpenPalette: onOpenPalette,
                    onPage: { session.page($0) },
                    onOverview: showOverview,
                    onSwipeActive: { input.scrollOrPageGesture(active: $0) })
            }
            if input.isAccessoryBarDocked {
                DockedAccessoryBar(keyboard: keyboard)
                    .frame(height: AccessoryBarView.height)
            }
        }
    }
}

/// Settings' "Resize to phone automatically" on the terminal screen (§10.6): resizes the pane on
/// screen once it has stayed there for `AutoPhoneResize.dwell` with `conditions` unchanged and
/// ready; any change of them, or the screen going away, cancels the dwell, and `AutoPhoneResize`
/// allows one resize per showing.
private struct AutoPhoneResizeTrigger: ViewModifier {
    let conditions: AutoPhoneResize.Conditions
    let resize: @MainActor (PaneRef, TerminalSize) -> Void
    @State private var auto = AutoPhoneResize()

    init(conditions: AutoPhoneResize.Conditions, resize: @escaping @MainActor (PaneRef, TerminalSize) -> Void) {
        self.conditions = conditions
        self.resize = resize
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: conditions, initial: true) { _, conditions in auto.observe(conditions) }
            .task(id: conditions) {
                guard conditions.isReady, (try? await Task.sleep(for: AutoPhoneResize.dwell)) != nil,
                      !Task.isCancelled, let fit = auto.decide(conditions)
                else { return }
                resize(conditions.pane, fit)
            }
    }
}

/// The paste confirmation (§6.6), the composer (§6.6) and the copy sheet (§7.3).
private struct TerminalInputPresentations: ViewModifier {
    let input: TerminalInputController
    let stores: IWezStores
    let drafts: ComposerDrafts
    @Binding var isCopySheetShown: Bool
    let session: TerminalSession
    let copySheet: CopySheetModel
    let title: @MainActor (PaneRef) -> String
    /// Gives a hardware keyboard the terminal back once a presentation closes.
    let afterDismiss: @MainActor () -> Void
    @Environment(\.isCoveredByAppLock) private var isCovered

    func body(content: Content) -> some View {
        content
            .alert(
                input.pendingPaste?.title ?? "",
                isPresented: Binding(
                    get: { input.pendingPaste != nil },
                    set: { if !$0 { input.cancelPaste() } }
                ).hidden(whileCovered: isCovered),
                presenting: input.pendingPaste
            ) { paste in
                Button("Paste") { input.confirmPaste(paste) }
                Button("Cancel", role: .cancel) { input.cancelPaste() }
            } message: { paste in
                Text(verbatim: paste.message)
            }
            .onChange(of: input.pendingPaste == nil) { _, answered in
                if answered { afterDismiss() }
            }
            .sheet(
                isPresented: Binding(
                    get: { input.composerPane != nil },
                    set: { if !$0 { input.composerPane = nil } }
                ).hidden(whileCovered: isCovered),
                onDismiss: afterDismiss
            ) {
                if let pane = input.composerPane {
                    ComposerSheet(
                        pane: pane, title: title(pane), stores: stores, drafts: drafts,
                        send: { [input] items in input.sendOnce(items, to: pane) })
                }
            }
            .sheet(isPresented: $isCopySheetShown.hidden(whileCovered: isCovered), onDismiss: afterDismiss) {
                CopySheet(model: copySheet, title: title(session.current))
            }
    }
}
#endif
