import Foundation
import IWezModel
import Observation
import SwiftUI

/// Versions the Debug screen shows (§7.2): the app's, and the core's `core_info()` string.
public struct AppInfo: Sendable, Hashable {
    public var appVersion: String
    public var build: String
    /// `core_info()`, e.g. `iwez-core 0.1.0 codec 45 russh 0.63.3 uniffi 0.32.2`.
    public var coreInfo: String

    public init(appVersion: String, build: String, coreInfo: String) {
        self.appVersion = appVersion
        self.build = build
        self.coreInfo = coreInfo
    }
}

/// Screens pushed on the root navigation stack.
public enum Route: Hashable, Sendable {
    case terminal(PaneRef)
    /// Host setup for an existing record, or for a new one (nil).
    case hostSetup(UUID?)
    case settings
    case debug
}

/// The root's navigation state, shared by its screens.
///
/// `path` is the one source of truth for both layouts (§7.7): the compact layout's stack shows it
/// as is, and the split layout shows its last `.terminal` route in the detail column and the other
/// routes in the sidebar (``RootRoutes``). A layout switch therefore keeps the pane on display.
@MainActor
@Observable
final class AppRouter {
    var path: [Route] = []
    var isPaletteShown = false
    /// The root's layout, from the window's horizontal size class; nil until the root first
    /// appears.
    private(set) var layout: RootLayout?
    /// The split layout's sidebar: the system's choice for the window until the user hides or
    /// shows it (the sidebar button) or Cmd+Shift+B shows it; hidden whenever a terminal screen
    /// starts showing a tab as real splits (``setSplitsTab(_:screen:)``).
    var columnVisibility: NavigationSplitViewVisibility = .automatic
    /// The width of the scene's root content (the window, inside its safe area): the detail
    /// column's width with the sidebar hidden, which decides real splits (§7.7). 0 until known.
    var windowWidth: CGFloat = 0
    /// The tab (`ShownTab.id`) each terminal screen shows as real splits (§7.7).
    private var splitTabs: [ObjectIdentifier: String] = [:]
    /// The sidebar's visibility before real splits first hid it, restored when they end.
    private var visibilityBeforeSplits: NavigationSplitViewVisibility?
    /// The pane the terminal screen of the detail route shows. It pages, switches tabs and
    /// workspaces locally without changing `path`, so it reports its pane through
    /// ``showing(_:on:)``.
    private var shown: (route: PaneRef, pane: PaneRef)?
    /// Part of the terminal screen's identity with its route's pane. It changes when the detail
    /// route is asked for its own pane while its screen shows another (it paged away): the path
    /// stays the same, so only this makes the screen start over on the route's pane.
    private(set) var terminalGeneration = 0

    init() {}

    /// Starts on the `openScreen` launch option's screen (agent runs only, see `LaunchOptions`),
    /// above the Board. `firstHost` is the first host record's id, for `hostSetup`. The split
    /// layout shows these screens in the sidebar, so the sidebar starts shown: the system hides it
    /// by default in a portrait iPad window, which would leave only the empty detail column.
    init(launchScreen: LaunchScreen?, firstHost: UUID?) {
        switch launchScreen {
        case nil: break
        case .debug: path = [.settings, .debug]
        case .hostSetup: path = [.hostSetup(firstHost)]
        case .palette: isPaletteShown = true
        case .settings: path = [.settings]
        }
        if !path.isEmpty { columnVisibility = .all }
    }

    /// The pane on display: the one the terminal screen reported, else its route's pane.
    var displayedPane: PaneRef? {
        guard let route = RootRoutes.detailPane(of: path) else { return nil }
        guard let shown, shown.route == route else { return route }
        return shown.pane
    }

    /// The split layout's sidebar stack: every route but the terminal, which the detail column
    /// shows. Board rows show a pane with ``open(pane:)``, so this stack only pushes and pops its
    /// own screens (host setup, Settings, Debug).
    var sidebarPath: [Route] {
        get { RootRoutes.sidebar(of: path) }
        set { path = RootRoutes.path(afterSidebarChange: newValue, in: path) }
    }

    /// Shows the pane's terminal in place of whatever is pushed (palette, banner, Board).
    func open(pane: PaneRef) {
        isPaletteShown = false
        willShowDetail(pane)
        path = [.terminal(pane)]
    }

    func push(_ route: Route) {
        path.append(route)
    }

    /// The terminal screen of the detail route, as it is identified now: the route's pane and
    /// `terminalGeneration`. Nil without a terminal route.
    var detailScreen: TerminalScreenID? {
        RootRoutes.detailPane(of: path).map { TerminalScreenID(pane: $0, generation: terminalGeneration) }
    }

    /// The terminal screen `screen` shows `pane`. Only the detail route's current screen counts: a
    /// screen that is leaving (after a jump, a layout switch or a restart on its own pane) can
    /// still report as it goes, and would name a pane the new screen does not show.
    func showing(_ pane: PaneRef, on screen: TerminalScreenID) {
        guard screen == detailScreen else { return }
        shown = (route: screen.pane, pane: pane)
    }

    /// The split layout's terminal has nothing left to show: the detail column goes empty.
    func closeDetail() {
        path = RootRoutes.sidebar(of: path)
        shown = nil
    }

    /// Back to the Board (Cmd+Shift+B, §7.6). The compact layout pops to the Board; the split
    /// layout pops the sidebar to the Board and shows it, keeping the detail column as it is.
    func showBoard() {
        isPaletteShown = false
        path = RootRoutes.boardPath(from: path, keepingDetail: layout == .split)
        if layout == .split {
            columnVisibility = .all
        } else {
            shown = nil
        }
    }

    /// Switches to `layout` (a size-class change, e.g. a Stage Manager resize). The detail route
    /// takes the pane on display first, so the new layout's terminal screen opens on it.
    func switchLayout(to layout: RootLayout) {
        guard layout != self.layout else { return }
        if let displayed = displayedPane {
            path = RootRoutes.replacingDetail(in: path, with: displayed)
            shown = nil
        }
        self.layout = layout
    }

    /// A terminal screen can show `tab` (a `ShownTab.id`) as real splits (§7.7), or nothing
    /// (nil: its tab no longer fits, or the screen went away). A screen keeps reporting its tab
    /// while the pane on screen has a phone-size record (`TerminalSplitLayout.splitsTab`).
    ///
    /// §7.7 auto-hides the sidebar for real splits, in portrait and landscape alike: every time a
    /// screen starts showing a tab as splits (a screen that appears on such a tab, or one that
    /// pages to another such tab) the sidebar hides (`.detailOnly`). The user may show it again
    /// over those splits (the sidebar button, Cmd+Shift+B), which shows the focused pane alone
    /// until the next split tab; the same tab reported again keeps the user's choice. When no
    /// screen shows splits any longer, the sidebar comes back as it was before the first hide,
    /// unless the user changed it meanwhile.
    func setSplitsTab(_ tab: String?, screen: ObjectIdentifier) {
        let previous = splitTabs[screen]
        splitTabs[screen] = tab
        if let tab, tab != previous {
            if visibilityBeforeSplits == nil { visibilityBeforeSplits = columnVisibility }
            columnVisibility = .detailOnly
        } else if splitTabs.isEmpty, let before = visibilityBeforeSplits {
            if columnVisibility == .detailOnly { columnVisibility = before }
            visibilityBeforeSplits = nil
        }
    }

    /// The tab `screen` last reported with ``setSplitsTab(_:screen:)``, nil when none.
    func splitsTab(of screen: ObjectIdentifier) -> String? {
        splitTabs[screen]
    }

    /// The detail route is about to show `pane`.
    private func willShowDetail(_ pane: PaneRef) {
        if RootRoutes.detailPane(of: path) == pane, displayedPane != pane { terminalGeneration += 1 }
        shown = nil
    }
}

/// A terminal screen's identity (`IWezRootView.terminal(_:onDismiss:)`, `AppRouter.detailScreen`):
/// its route's pane and the router's `terminalGeneration` when it was made.
struct TerminalScreenID: Hashable {
    let pane: PaneRef
    let generation: Int
}

/// The root's two layouts (§7.7). They follow the window's horizontal size class, not the device
/// idiom, because iOS 27 windows resize continuously: a compact-width iPad window uses the phone
/// layout.
enum RootLayout: Sendable, Hashable {
    /// A `NavigationStack`: Board → Terminal ….
    case stack
    /// A `NavigationSplitView`: the Board as the sidebar, the pane full-bleed in the detail column.
    case split

    init(horizontalSizeClass: UserInterfaceSizeClass?) {
        self = horizontalSizeClass == .regular ? .split : .stack
    }
}

/// How the one root path maps onto the split layout's two columns (§7.7).
enum RootRoutes {
    /// The detail column's pane: the last `.terminal` route.
    static func detailPane(of path: [Route]) -> PaneRef? {
        for route in path.reversed() {
            if case let .terminal(pane) = route { return pane }
        }
        return nil
    }

    /// The sidebar's stack: every route but the terminals.
    static func sidebar(of path: [Route]) -> [Route] {
        path.filter { !$0.isTerminal }
    }

    /// The root path after the sidebar stack changed to `sidebar` (a pop, or a push of one of its
    /// screens): the detail pane stays.
    static func path(afterSidebarChange sidebar: [Route], in path: [Route]) -> [Route] {
        routes(detail: detailPane(of: path), sidebar: self.sidebar(of: sidebar))
    }

    /// The path with its detail route showing `pane`.
    static func replacingDetail(in path: [Route], with pane: PaneRef) -> [Route] {
        guard let index = path.lastIndex(where: \.isTerminal) else { return path }
        var path = path
        path[index] = .terminal(pane)
        return path
    }

    /// Back to the Board: nothing pushed, or only the detail route.
    static func boardPath(from path: [Route], keepingDetail: Bool) -> [Route] {
        guard keepingDetail, let pane = detailPane(of: path) else { return [] }
        return [.terminal(pane)]
    }

    /// The detail terminal first, then the sidebar's routes, so the compact stack shows the
    /// sidebar's screen on top and Back returns to the terminal before the Board.
    private static func routes(detail: PaneRef?, sidebar: [Route]) -> [Route] {
        (detail.map { [Route.terminal($0)] } ?? []) + sidebar
    }
}

extension Route {
    var isTerminal: Bool {
        if case .terminal = self { return true }
        return false
    }
}
