import Foundation
import IWezModel
import SwiftUI
import Testing
@testable import IWezUI

private let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
private let otherHost = UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!

private func ref(_ pane: UInt64, on host: UUID = host) -> PaneRef {
    PaneRef(host: host, pane: pane)
}

@Suite struct RootRoutesTests {
    /// Split: Settings open in the sidebar beside a pane. The compact stack then has the terminal
    /// under Settings, so Back returns to the pane before the Board.
    @Test func aSidebarPopKeepsTheDetail() {
        let path: [Route] = [.terminal(ref(1)), .settings, .debug]
        #expect(RootRoutes.path(afterSidebarChange: [.settings], in: path) == [.terminal(ref(1)), .settings])
        #expect(RootRoutes.path(afterSidebarChange: [], in: path) == [.terminal(ref(1))])
        #expect(RootRoutes.path(afterSidebarChange: [.hostSetup(nil)], in: []) == [.hostSetup(nil)])
    }

    @Test func replacingTheDetailTouchesOnlyTheTerminalRoute() {
        #expect(RootRoutes.replacingDetail(in: [.terminal(ref(1)), .settings], with: ref(3)) == [.terminal(ref(3)), .settings])
        #expect(RootRoutes.replacingDetail(in: [.settings], with: ref(3)) == [.settings])
    }
}

/// The detail route's screen reports `pane`.
@MainActor
private func show(_ pane: PaneRef, in router: AppRouter) {
    if let screen = router.detailScreen { router.showing(pane, on: screen) }
}

@MainActor
@Suite struct AppRouterTests {
    @Test func aLayoutSwitchKeepsThePaneTheScreenPagedTo() {
        let router = AppRouter()
        router.switchLayout(to: .stack)
        router.open(pane: ref(1))
        show(ref(2), in: router)
        router.switchLayout(to: .split)
        #expect(router.path == [.terminal(ref(2))])
        #expect(router.displayedPane == ref(2))
    }

    @Test func reopeningTheRoutePaneAfterPagingAwayRestartsTheScreen() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.open(pane: ref(1))
        show(ref(1), in: router)
        let start = router.terminalGeneration

        // A Board row for the pane already shown changes nothing.
        router.open(pane: ref(1))
        #expect(router.terminalGeneration == start)

        // After paging away, the same row must bring the pane back although the path is equal.
        show(ref(2), in: router)
        router.open(pane: ref(1))
        #expect(router.path == [.terminal(ref(1))])
        #expect(router.terminalGeneration == start + 1)
        #expect(router.displayedPane == ref(1))
    }

    @Test func aReportFromNoTerminalRouteIsIgnored() {
        let router = AppRouter()
        router.switchLayout(to: .stack)
        router.showing(ref(2), on: TerminalScreenID(pane: ref(2), generation: router.terminalGeneration))
        #expect(router.displayedPane == nil)
        router.open(pane: ref(1))
        #expect(router.displayedPane == ref(1))
    }

    /// A jump builds a new screen while the old one is still leaving, and the old one can still
    /// report the pane it pages to: only the screen on the detail route counts, also when the new
    /// screen restarted on the same route's pane.
    @Test func aLateReportFromALeavingScreenLeavesTheNewScreensPane() throws {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.open(pane: ref(1))
        let leaving = try #require(router.detailScreen)
        router.showing(ref(1), on: leaving)

        router.open(pane: ref(5))
        router.showing(ref(5), on: try #require(router.detailScreen))
        router.showing(ref(2), on: leaving)
        #expect(router.displayedPane == ref(5))

        // The new screen pages away, then its route's pane is opened again: a restarted screen.
        let paged = try #require(router.detailScreen)
        router.showing(ref(6), on: paged)
        router.open(pane: ref(5))
        #expect(router.detailScreen != paged)
        router.showing(ref(6), on: paged)
        #expect(router.displayedPane == ref(5))
    }

    @Test func backToTheBoardEmptiesTheStackButKeepsTheSplitDetail() {
        let split = AppRouter()
        split.switchLayout(to: .split)
        split.open(pane: ref(1))
        show(ref(2), in: split)
        split.push(.settings)
        split.columnVisibility = .detailOnly
        split.isPaletteShown = true
        split.showBoard()
        #expect(split.path == [.terminal(ref(1))])
        #expect(split.displayedPane == ref(2))
        #expect(split.columnVisibility == .all)
        #expect(!split.isPaletteShown)

        let stack = AppRouter()
        stack.switchLayout(to: .stack)
        stack.open(pane: ref(1))
        stack.showBoard()
        #expect(stack.path.isEmpty)
    }

    @Test func closingTheDetailKeepsTheSidebar() {
        let router = AppRouter()
        router.switchLayout(to: .split)
        router.open(pane: ref(1))
        router.push(.settings)
        router.closeDetail()
        #expect(router.path == [.settings])
        #expect(router.displayedPane == nil)
    }
}

@Suite struct DefaultWorkspaceTests {
    static func pane(_ id: UInt64) -> MuxPane {
        MuxPane(paneID: id, title: "p\(id)", cwd: nil, cols: 80, rows: 24, left: 0, top: 0, isActive: true, isZoomed: false)
    }

    static func workspaces(_ raw: [(String, [UInt64])]) -> [ShownWorkspace] {
        Names.shownWorkspaces(host: host, workspaces: raw.map { name, panes in
            MuxWorkspace(name: name, tabs: panes.map { id in
                MuxTab(tabID: id, windowID: 1, title: "t\(id)", panes: [pane(id)])
            })
        }, prefix: "devhost:")
    }

    @Test func theCurrentHostIsTheDisplayedPanesThenTheRecentOnesThenTheFirst() {
        let order = [host, otherHost]
        #expect(DefaultWorkspace.host(displayed: ref(1, on: otherHost), recent: [ref(2)], order: order) == otherHost)
        #expect(DefaultWorkspace.host(displayed: nil, recent: [ref(2, on: otherHost)], order: order) == otherHost)
        // A pane of a removed host does not count.
        #expect(DefaultWorkspace.host(displayed: ref(1, on: UUID()), recent: [], order: order) == host)
        #expect(DefaultWorkspace.host(displayed: nil, recent: [], order: []) == nil)
    }

    @Test func theTargetIsTheFirstWorkspaceWithPanesInBoardOrder() {
        let withDefault = Self.workspaces([("devhost:alpha", [1]), ("default", [2, 3])])
        #expect(DefaultWorkspace.pane(in: withDefault, recent: [], displayed: nil) == ref(2))
        let emptyDefault = Self.workspaces([("default", []), ("devhost:beta", [5]), ("devhost:gamma", [6])])
        #expect(DefaultWorkspace.pane(in: emptyDefault, recent: [], displayed: nil) == ref(5))
        #expect(DefaultWorkspace.pane(in: Self.workspaces([("default", [])]), recent: [], displayed: nil) == nil)
    }

    @Test func itOpensTheWorkspacesMostRecentPaneAndNothingWhenAlreadyThere() {
        let workspaces = Self.workspaces([("default", [2, 3]), ("devhost:alpha", [1])])
        #expect(DefaultWorkspace.pane(in: workspaces, recent: [ref(1), ref(3)], displayed: ref(1)) == ref(3))
        #expect(DefaultWorkspace.pane(in: workspaces, recent: [ref(3)], displayed: ref(2)) == nil)
    }
}

@Suite struct IWezCommandTests {
    struct Shortcut: Hashable {
        let key: Character
        let modifiers: Int
    }

    static func shortcut(_ command: IWezCommand) -> Shortcut {
        Shortcut(key: command.key.character, modifiers: command.modifiers.rawValue)
    }

    @Test func everyShortcutIsUniqueAndLeavesTheSystemEditKeysAlone() {
        let shortcuts = IWezCommand.allCases.map(Self.shortcut)
        #expect(Set(shortcuts).count == shortcuts.count)
        let command = EventModifiers.command.rawValue
        let systemEdit = ["c", "v", "x", "a", "z"].map { Shortcut(key: Character($0), modifiers: command) }
        #expect(Set(shortcuts).isDisjoint(with: systemEdit))
        // Cmd+W is also the system Close (iOS 26), which closes the window scene. The app's Close
        // pane takes it over (the menu's own key command wins, CommandTests); no other command may.
        let systemClose = Shortcut(key: "w", modifiers: command)
        #expect(IWezCommand.allCases.filter { Self.shortcut($0) == systemClose } == [.closePane])
        #expect(Set(IWezCommand.allCases.map(\.title)).count == IWezCommand.allCases.count)
    }

    @Test func tabShortcutsAreCommandOneToNine() {
        let tabs = IWezCommand.allCases.compactMap { command -> Shortcut? in
            guard case .tab = command else { return nil }
            return Self.shortcut(command)
        }
        #expect(tabs == (1...9).map { Shortcut(key: Character(String($0)), modifiers: EventModifiers.command.rawValue) })
    }

    @Test func terminalCommandsNeedATerminalAndEveryCommandNeedsTheRoot() {
        for command in IWezCommand.allCases {
            #expect(!command.isEnabled(hasRoot: false, hasTerminal: true))
            #expect(command.isEnabled(hasRoot: true, hasTerminal: true))
            #expect(command.isEnabled(hasRoot: true, hasTerminal: false) == (command.scope == .root))
        }
        #expect(IWezCommand.allCases.filter { $0.scope == .root } == [.palette, .workspaces, .defaultWorkspace, .board, .lastViewedTab])
    }

    /// §7.12: Cmd+Shift+T goes to the most recently viewed live pane outside the displayed tab.
    @Test func lastViewedTabSkipsTheDisplayedTabAndPanesThatAreGone() {
        let host = UUID()
        let pane = { (id: UInt64) in PaneRef(host: host, pane: id) }
        let tabs: [UInt64: String] = [1: "a", 2: "a", 3: "b", 4: "c"]
        let tabOf = { (ref: PaneRef) in tabs[ref.pane] }
        #expect(LastViewedTab.pane(recent: [pane(1), pane(2), pane(9), pane(3), pane(4)], displayedTab: "a", tabOf: tabOf) == pane(3))
        #expect(LastViewedTab.pane(recent: [pane(1), pane(2)], displayedTab: "a", tabOf: tabOf) == nil)
        #expect(LastViewedTab.pane(recent: [pane(1), pane(3)], displayedTab: nil, tabOf: tabOf) == pane(1))
    }
}
