#if canImport(UIKit)
import IWezInput
import IWezModel
import SwiftUI

/// The app's root (§6.3, §7.2, §7.7): Board → Terminal, the jump palette sheet, host setup,
/// Settings and Debug, the §7.10 action sheets, the in-app notification banner, and the Face ID
/// app lock around all of it.
///
/// The layout follows the window's horizontal size class (``RootLayout``), so a Stage Manager
/// resize switches it and keeps the pane on display:
/// - compact: a `NavigationStack`, Board → Terminal …;
/// - regular: a `NavigationSplitView` with the Board as the sidebar and the terminal in the
///   detail column. Host setup, Settings and Debug push in the sidebar, and the Board's pane rows
///   show their pane in the detail column. The sidebar stays where the user puts it (the system
///   sidebar button, or Cmd+Shift+B to show it), except that it hides each time a terminal screen
///   starts showing a tab whose real splits fit the window at 7 pt or larger, in portrait and
///   landscape alike (`TerminalSplitArea`, `AppRouter.setSplitsTab`); a single pane whose
///   fit-width beside the sidebar falls below 7 pt opens 1:1 instead (§7.4,
///   `TerminalZoom.padMinimumFitWidth`).
///
/// What the app passes:
/// - `directory`: the one `HostDirectory`, built from the app's `HostRecordStore`, `IWezStores`
///   (synced and restored from the snapshot cache), its `HostCoreFactory` bridge, the trace
///   directory and the launch options, with `start()` called. The app keeps driving its lifecycle
///   (`setForeground`, `resume`, `networkChanged`, and the background close through `closers`).
/// - `deviceKey`: the result of `DeviceKey.loadOrCreate(storage:)`; a failure is shown verbatim in
///   host setup.
/// - `appInfo`: the app's version and build, and `core_info()`.
/// - `launchOptions`: the app's `LaunchOptions`. `openPane` opens that pane (first host that has
///   it) once it appears; `skipAppLock` turns the app lock off and `openScreen` starts on that
///   screen, both set only when the app allows agent-run options (Debug and Profile builds).
/// - `snapshots`: the one `TerminalSnapshotRegistry` whose rows the app saves with the snapshot.
/// - `appLock`: the one `AppLock` (built with the directory's settings and the launch options),
///   shared by every scene: Face ID gates the app, not each window (§6.3, §7.7).
/// - `inputSettings`, `composerDrafts`: the key row and key mappings, and the composer drafts,
///   shared by every scene (§6.6, §7.5).
/// - `browserLogins`: the one `BrowserLoginController` (§4.9), shared by every scene: each scene
///   shows the waiting browser login while it is active and the app lock shows its content.
/// - `exercise`: what an agent-run exercise needs from the app; with the `exercise` launch option
///   set, the scene runs that exercise (`ExerciseRunner`) once the launch pane is live. Nil, or no
///   `exercise` option, runs nothing.
/// - `window`: the workspace this scene's window was opened for (the app's
///   `WindowGroup(for: WorkspaceWindowRequest.self)`, §7.7 multi-window), nil for the app's
///   default window. Such a window opens on the pane it was asked to show, else the pane it showed
///   when the system last saved the scene (`SceneStorage`), else the workspace's most recently
///   viewed pane, else its first. The `openPane` launch option applies to the default window only.
///
/// Every scene shares the `directory` (one connection per host, §6.2) and the app lock, and has
/// its own router, terminal screens and input controllers; two windows on the same pane share its
/// input lock (§7.7). Each root registers its scene with `WorkspaceWindows`, so "Open in New
/// Window" brings a workspace's window forward instead of opening a second.
///
/// The app's menu commands (`IWezCommands`) reach this scene through
/// `FocusedValues.rootCommands`, published while the app lock shows the content.
public struct IWezRootView: View {
    private let directory: HostDirectory
    private let deviceKey: Result<DeviceKey, any Error>
    private let appInfo: AppInfo
    private let launchOptions: LaunchOptions
    private let snapshots: TerminalSnapshotRegistry
    private let lock: AppLock
    private let inputSettings: InputSettings
    private let composerDrafts: ComposerDrafts
    private let browserLogins: BrowserLoginController
    private let window: WorkspaceWindowRequest?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.openWindow) private var openWindow
    @State private var router: AppRouter
    @State private var rootCommands: RootCommandTarget
    @State private var openedLaunchPane = false
    @State private var exercise: ExerciseRunner?
    /// This scene in `WorkspaceWindows.registry`.
    @State private var sceneID = UUID()
    @State private var sceneBox = WindowSceneBox()
    @State private var windowOpening = WorkspaceWindowOpening.waiting
    /// The pane a workspace window shows, kept by the system with the scene.
    @SceneStorage("iwez.window.pane") private var storedPane: String?

    public init(
        directory: HostDirectory,
        deviceKey: Result<DeviceKey, any Error>,
        appInfo: AppInfo,
        launchOptions: LaunchOptions,
        snapshots: TerminalSnapshotRegistry,
        appLock: AppLock,
        inputSettings: InputSettings,
        composerDrafts: ComposerDrafts,
        browserLogins: BrowserLoginController,
        exercise exerciseContext: ExerciseContext? = nil,
        window: WorkspaceWindowRequest? = nil
    ) {
        self.directory = directory
        self.deviceKey = deviceKey
        self.appInfo = appInfo
        self.launchOptions = launchOptions
        self.snapshots = snapshots
        lock = appLock
        self.inputSettings = inputSettings
        self.composerDrafts = composerDrafts
        self.browserLogins = browserLogins
        self.window = window
        let router = AppRouter(
            launchScreen: window == nil ? launchOptions.openScreen : nil, firstHost: directory.records.records.first?.id)
        _router = State(initialValue: router)
        _rootCommands = State(initialValue: RootCommandTarget(router: router, directory: directory))
        _exercise = State(initialValue: launchOptions.exercise.flatMap { name in
            exerciseContext.map {
                ExerciseRunner(
                    name: name, context: $0, directory: directory, inputSettings: inputSettings,
                    drafts: composerDrafts, router: router)
            }
        })
    }

    public var body: some View {
        AppLockCover(covers: !lock.showsContent(in: sceneID)) {
            content
                .focusedSceneValue(\.rootCommands, lock.showsContent(in: sceneID) ? rootCommands : nil)
                .environment(\.isLockedByAppLock, lock.isLocked)
        } cover: {
            AppLockScreen(lock: lock)
        }
        .environment(directory)
        .environment(router)
        .environment(inputSettings)
        .environment(composerDrafts)
        // A workspace window opened while an exercise runs reports its screens to that exercise.
        .environment(exercise?.screens ?? (window != nil ? ExerciseRunner.runningScreens : nil))
        .onChange(of: horizontalSizeClass, initial: true) { _, sizeClass in
            router.switchLayout(to: RootLayout(horizontalSizeClass: sizeClass))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            router.windowWidth = width
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .background:
                lock.sceneDidEnterBackground(sceneID)
            case .active:
                // The active scene's `openWindow` opens new workspace windows.
                WorkspaceWindows.registry.openNewWindow = { [openWindow] in openWindow(value: $0) }
                Task { await lock.sceneDidBecomeActive(sceneID) }
            default:
                break
            }
        }
        .onChange(of: lock.isLocked) { _, locked in
            // A text field under the lock's cover would keep the keyboard up and take its typing.
            // Every scene ends editing in its own windows: a nil-targeted resign reaches only the
            // key window's first responder.
            guard locked else { return }
            for window in sceneBox.scene?.windows ?? [] { window.endEditing(true) }
        }
        .onChange(of: launchPane, initial: true) { _, pane in
            guard let pane, !openedLaunchPane else { return }
            openedLaunchPane = true
            router.open(pane: pane)
        }
        .background { WindowSceneReader(box: sceneBox) }
        .modifier(BrowserLoginPresentation(
            controller: browserLogins, store: directory.stores.browserLogins,
            canShow: scenePhase == .active && lock.showsContent(in: sceneID),
            window: { [sceneBox] in sceneBox.scene?.keyWindow ?? sceneBox.scene?.windows.first }))
        .onAppear(perform: registerScene)
        .onDisappear {
            WorkspaceWindows.registry.remove(sceneID)
            lock.sceneDidDisconnect(sceneID)
        }
        .onChange(of: windowStartPane, initial: true) { _, pane in
            guard let pane else { return }
            windowOpening = .done
            router.open(pane: pane)
        }
        .onChange(of: router.path) { _, path in
            windowOpening.pathChanged(path)
        }
        .onChange(of: router.displayedPane) { _, pane in
            guard window != nil else { return }
            storedPane = pane.flatMap(Self.encode)
        }
        .task {
            await exercise?.runOnce()
        }
    }

    /// Registers this scene with `WorkspaceWindows` (§7.7), and for a workspace window settles
    /// which pane it opens on.
    private func registerScene() {
        let registry = WorkspaceWindows.registry
        if registry.openNewWindow == nil {
            registry.openNewWindow = { [openWindow] in openWindow(value: $0) }
        }
        registry.register(sceneID, WorkspaceWindowRegistry.Scene(
            request: window,
            activate: { [sceneBox] in sceneBox.activate() },
            show: { [router, directory, window] pane in
                Self.show(pane, of: window, router: router, stores: directory.stores)
            }))
        if let window, windowOpening == .waiting {
            windowOpening.sceneAppeared(start: registry.takePendingPane(for: window) ?? storedPane.flatMap(Self.decode))
        }
    }

    /// A workspace window's first pane once the model has it (`WorkspaceWindowOpening`): the pane
    /// asked for or restored when it still exists, else the workspace's entry pane
    /// (`WorkspaceWindowRequest.entryPane`).
    private var windowStartPane: PaneRef? {
        guard let window else { return nil }
        let stores = directory.stores
        return windowOpening.paneToOpen(
            isPaletteShown: router.isPaletteShown,
            isInModel: { stores.model.location(of: $0) != nil },
            entryPane: {
                stores.model.workspace(window.workspaceRef).flatMap {
                    WorkspaceWindowRequest.entryPane(in: $0, recent: stores.recentPanes.panes)
                }
            })
    }

    /// "Open in New Window" found this scene as the workspace's window: shows `pane`, or the
    /// workspace's entry pane unless the scene already shows that workspace.
    private static func show(_ pane: PaneRef?, of window: WorkspaceWindowRequest?, router: AppRouter, stores: IWezStores) {
        if let pane {
            router.open(pane: pane)
            return
        }
        guard let window, let workspace = stores.model.workspace(window.workspaceRef) else { return }
        if let shown = router.displayedPane, workspace.panes.contains(where: { $0.ref == shown }) { return }
        if let entry = WorkspaceWindowRequest.entryPane(in: workspace, recent: stores.recentPanes.panes) {
            router.open(pane: entry)
        }
    }

    private static func encode(_ pane: PaneRef) -> String? {
        (try? JSONEncoder().encode(pane)).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func decode(_ text: String) -> PaneRef? {
        try? JSONDecoder().decode(PaneRef.self, from: Data(text.utf8))
    }

    private var content: some View {
        @Bindable var router = router
        return navigation
            .exerciseActions(exercise)
            // Inside the action scope, so the palette's place and create rows (§7.12) reach the
            // scene's `ActionController`.
            .modifier(PaletteSheet(
                isPresented: $router.isPaletteShown.hidden(whileCovered: !lock.showsContent(in: sceneID)),
                directory: directory, router: router))
            // Once for the scene: the Board's and the terminal screen's own `.actionSheets()` use
            // this controller, so each sheet and alert (the failure alert included) shows once.
            .actionSheets()
            .overlay(alignment: .top) {
                NotificationBanner()
                    .animation(.default, value: directory.stores.alerts.current?.id)
            }
    }

    /// Each stack root, destination and the split's detail is hosted in its own UIKit controller,
    /// which the app lock cover's `.accessibilityHidden` does not reach, so each hides itself while
    /// the cover is up (§6.3).
    private var navigation: some View {
        @Bindable var router = router
        let covered = !lock.showsContent(in: sceneID)
        return Group {
            switch router.layout {
            case .stack:
                NavigationStack(path: $router.path) {
                    BoardView()
                        .accessibilityHidden(covered)
                        .navigationDestination(for: Route.self) { route in
                            destination(route)
                                .accessibilityHidden(covered)
                        }
                }
            case .split:
                NavigationSplitView(columnVisibility: $router.columnVisibility) {
                    NavigationStack(path: $router.sidebarPath) {
                        BoardView()
                            .accessibilityHidden(covered)
                            .navigationDestination(for: Route.self) { route in
                                destination(route)
                                    .accessibilityHidden(covered)
                            }
                    }
                } detail: {
                    NavigationStack {
                        Group {
                            if let pane = RootRoutes.detailPane(of: router.path) {
                                terminal(pane, onDismiss: { [router] in router.closeDetail() })
                            } else {
                                ContentUnavailableView {
                                    Label("No pane selected", systemImage: "terminal")
                                } description: {
                                    Text("Choose a pane on the Board.")
                                }
                            }
                        }
                        .accessibilityHidden(covered)
                    }
                }
                // The sidebar sits beside the detail and never overlays it: a Board row that
                // shows a pane is not a list selection, so an overlay would stay over the pane.
                .navigationSplitViewStyle(.balanced)
            case nil:
                // The size class is known once the root appears; see `AppRouter.switchLayout(to:)`.
                Color.clear
            }
        }
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case let .terminal(pane):
            terminal(pane, onDismiss: nil)
        case let .hostSetup(id):
            HostSetupView(hostID: id, record: id.flatMap { directory.records.record(id: $0) }, deviceKey: deviceKey)
        case .settings:
            SettingsView(appLock: lock)
        case .debug:
            DebugView(appInfo: appInfo)
        }
    }

    /// The pane's terminal screen. A jump to another pane (palette, banner, Board, a layout
    /// switch) is a new screen, not the old one's state; so is a jump back to the route's own pane
    /// after the screen paged away (`AppRouter.terminalGeneration`). The screen reports its pane
    /// with its identity, so the router ignores a screen that is leaving.
    private func terminal(_ pane: PaneRef, onDismiss: (@MainActor () -> Void)?) -> some View {
        let screen = TerminalScreenID(pane: pane, generation: router.terminalGeneration)
        return TerminalScreen(
            pane: pane,
            stores: directory.stores,
            hostActor: { [directory] host in directory.actor(for: host) },
            snapshots: snapshots,
            onOpenPalette: { [router] in router.isPaletteShown = true },
            onShowPane: { [router] in router.showing($0, on: screen) },
            onDismiss: onDismiss
        )
        .id(screen)
    }

    /// The `openPane` launch option's pane on the first host (Board order) that has it; the
    /// default window only.
    private var launchPane: PaneRef? {
        guard window == nil, let id = launchOptions.openPane, !openedLaunchPane else { return nil }
        let stores = directory.stores
        return stores.hosts.order
            .map { PaneRef(host: $0, pane: id) }
            .first { stores.model.location(of: $0) != nil }
    }
}

/// The jump palette's sheet, given the scene's `ActionController` from the environment where the
/// sheet is declared.
private struct PaletteSheet: ViewModifier {
    @Binding var isPresented: Bool
    let directory: HostDirectory
    let router: AppRouter
    @Environment(ActionController.self) private var actions: ActionController?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            JumpPaletteView()
                .environment(directory)
                .environment(router)
                .environment(actions)
        }
    }
}
#endif
