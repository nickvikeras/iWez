import Foundation
import Synchronization
import Testing
@testable import IWezModel

private func pane(
    _ id: UInt64, cwd: String? = nil, cols: UInt16, rows: UInt16, left: UInt16 = 0, top: UInt16 = 0, active: Bool = false
) -> MuxPane {
    MuxPane(paneID: id, title: "pane \(id)", cwd: cwd, cols: cols, rows: rows, left: left, top: top, isActive: active, isZoomed: false)
}

private func tab(_ id: UInt64, window: UInt64, title: String = "", _ panes: [MuxPane]) -> MuxTab {
    MuxTab(tabID: id, windowID: window, title: title, panes: panes)
}

private func ref(_ pane: UInt64) -> PaneRef { PaneRef(host: Fixture.host, pane: pane) }

private func result(_ id: UInt64, ok: Bool = true, message: String? = nil, paneID: UInt64? = nil) -> ActionResult {
    ActionResult(id: id, ok: ok, message: message, paneID: paneID, tabID: nil, windowID: nil)
}

@Suite struct ActionPlannerTests {
    /// Workspace `devhost:iWez`:
    /// - window 1: tab 10 = panes 1 | 2 side by side (200×40), tab 11 = pane 3 (120×30);
    /// - window 2: tab 12 = pane 4 (150×50), tab 13 = pane 5 over pane 6 (80×40).
    /// Workspace `default`: tab 20 = pane 7 (300×10), window 3.
    let workspaces = Names.shownWorkspaces(host: Fixture.host, workspaces: [
        MuxWorkspace(name: "devhost:iWez", tabs: [
            tab(10, window: 1, [
                pane(1, cwd: "file://devhost/home/alice/a%20b", cols: 100, rows: 40, active: true),
                pane(2, cwd: "file://devhost/home/alice/other", cols: 99, rows: 40, left: 101),
            ]),
            tab(11, window: 1, title: "logs", [pane(3, cwd: "file:///home/alice/other", cols: 120, rows: 30, active: true)]),
            tab(12, window: 2, [pane(4, cwd: "file://devhost/srv/x", cols: 150, rows: 50, active: true)]),
            tab(13, window: 2, [
                pane(5, cwd: "/srv/x", cols: 80, rows: 20),
                pane(6, cols: 80, rows: 19, top: 21, active: true),
            ]),
        ]),
        MuxWorkspace(name: "default", tabs: [tab(20, window: 3, [pane(7, cols: 300, rows: 10, active: true)])]),
    ], prefix: "devhost:")

    var iWez: ShownWorkspace { workspaces.first { $0.rawName == "devhost:iWez" }! }
    var defaultWorkspace: ShownWorkspace { workspaces.first { $0.rawName == "default" }! }

    @Test func aTabsSizeSpansItsSplitPanes() {
        #expect(ActionPlanner.size(of: iWez.tabs[0]) == TerminalSize(cols: 200, rows: 40))
        #expect(ActionPlanner.size(of: iWez.tabs[3]) == TerminalSize(cols: 80, rows: 40))
    }

    @Test func newTabGoesIntoTheCurrentPanesWindowSizedLikeItsLargestTab() {
        #expect(ActionPlanner.newTab(workspace: iWez, currentPane: ref(3)) == .spawnTab(
            windowID: 1, workspace: "devhost:iWez", cwd: "/home/alice/other", cols: 200, rows: 40
        ))
        // Pane 6 has no directory: the window's first tab's active pane (4) gives it.
        #expect(ActionPlanner.newTab(workspace: iWez, currentPane: ref(6)) == .spawnTab(
            windowID: 2, workspace: "devhost:iWez", cwd: "/srv/x", cols: 150, rows: 50
        ))
    }

    @Test func newTabWithoutACurrentPaneInTheWorkspaceUsesItsFirstTabsWindow() {
        let expected = PaneAction.spawnTab(windowID: 1, workspace: "devhost:iWez", cwd: "/home/alice/a b", cols: 200, rows: 40)
        #expect(ActionPlanner.newTab(workspace: iWez, currentPane: nil) == expected)
        #expect(ActionPlanner.newTab(workspace: iWez, currentPane: ref(7)) == expected)
        #expect(ActionPlanner.newTab(workspace: iWez, currentPane: PaneRef(host: UUID(), pane: 3)) == expected)
        let empty = ShownWorkspace(host: Fixture.host, rawName: "devhost:empty", name: "empty", tabs: [])
        #expect(ActionPlanner.newTab(workspace: empty, currentPane: nil) == nil)
    }

    /// A 149×61 window whose tab is pane 1 (74×61) | pane 2 (74×61 at column 75). `ListPanes`
    /// lists a zoomed pane at its split's place (`left`) but at the tab's size, or smaller when it
    /// was resized to the phone; the other panes keep their split sizes and places.
    @Test func aZoomedTabIsNeverSizedPastItsWindow() {
        func zoomedTab(zoomedPane: UInt64, cols: UInt16, rows: UInt16) -> ShownTab {
            let panes = [(UInt64(1), UInt16(0)), (UInt64(2), UInt16(75))].map { id, left in
                let zoomed = id == zoomedPane
                return MuxPane(
                    paneID: id, title: "pane \(id)", cwd: "/w", cols: zoomed ? cols : 74, rows: zoomed ? rows : 61,
                    left: left, top: 0, isActive: zoomed, isZoomed: zoomed)
            }
            return Names.shownWorkspaces(host: Fixture.host, workspaces: [
                MuxWorkspace(name: "w", tabs: [tab(30, window: 4, panes)]),
            ], prefix: nil)[0].tabs[0]
        }
        // The desktop zoomed the right-hand pane: it has the tab's size.
        #expect(ActionPlanner.size(of: zoomedTab(zoomedPane: 2, cols: 149, rows: 61)) == TerminalSize(cols: 149, rows: 61))
        // The right-hand pane resized to the phone: its split's own extent is not listed, so the
        // tab is taken at the larger of the zoomed pane and the other panes. That is at most the
        // window (the desktop resizes a smaller new tab to fill it, §7.10 "Size"), never 75 + 111.
        let phoneSized = zoomedTab(zoomedPane: 2, cols: 111, rows: 40)
        #expect(ActionPlanner.size(of: phoneSized) == TerminalSize(cols: 111, rows: 61))
        let workspace = ShownWorkspace(host: Fixture.host, rawName: "w", name: "w", tabs: [phoneSized])
        #expect(ActionPlanner.newTab(workspace: workspace, currentPane: ref(2))
            == .spawnTab(windowID: 4, workspace: "w", cwd: "/w", cols: 111, rows: 61))
        // The left-hand pane resized to the phone: the right-hand pane still spans the window.
        #expect(ActionPlanner.size(of: zoomedTab(zoomedPane: 1, cols: 60, rows: 30)) == TerminalSize(cols: 149, rows: 61))
        // A tab whose only pane is zoomed at the phone size: the pane's size, not an empty extent.
        let single = Names.shownWorkspaces(host: Fixture.host, workspaces: [MuxWorkspace(name: "w", tabs: [tab(31, window: 4, [
            MuxPane(paneID: 9, title: "pane 9", cwd: nil, cols: 60, rows: 30, left: 0, top: 0, isActive: true, isZoomed: true),
        ])])], prefix: nil)[0].tabs[0]
        #expect(ActionPlanner.size(of: single) == TerminalSize(cols: 60, rows: 30))
    }

    @Test func newWorkspaceAddsThePrefixOnceAndTakesTheHostsLargestTab() {
        let size = (cols: UInt16(200), rows: UInt16(40))
        #expect(ActionPlanner.newWorkspace(name: " api ", prefix: "devhost:", cwd: "/srv/x", hostWorkspaces: workspaces)
            == .spawnWorkspace(workspace: "devhost:api", cwd: "/srv/x", cols: size.cols, rows: size.rows))
        #expect(ActionPlanner.newWorkspace(name: "devhost:api", prefix: "devhost:", cwd: nil, hostWorkspaces: workspaces)
            == .spawnWorkspace(workspace: "devhost:api", cwd: nil, cols: size.cols, rows: size.rows))
        #expect(ActionPlanner.newWorkspace(name: "api", prefix: nil, cwd: " ", hostWorkspaces: workspaces)
            == .spawnWorkspace(workspace: "api", cwd: nil, cols: size.cols, rows: size.rows))
    }

    @Test func newWorkspaceNeedsANameAndFallsBackToWeztermsDefaultSize() {
        #expect(ActionPlanner.newWorkspace(name: "  ", prefix: "devhost:", cwd: nil, hostWorkspaces: workspaces) == nil)
        #expect(ActionPlanner.newWorkspace(name: "devhost:", prefix: "devhost:", cwd: nil, hostWorkspaces: workspaces) == nil)
        #expect(ActionPlanner.newWorkspace(name: "a", prefix: "devhost:", cwd: nil, hostWorkspaces: [])
            == .spawnWorkspace(workspace: "devhost:a", cwd: nil, cols: 80, rows: 24))
    }

    @Test func directoriesAreTheOpenPanesPathsUniqueAndSorted() {
        #expect(ActionPlanner.directories(hostWorkspaces: workspaces) == ["/home/alice/a b", "/home/alice/other", "/srv/x"])
    }

    @Test func workingDirectoryURLsBecomeAbsolutePaths() {
        #expect(ActionPlanner.path(ofWorkingDirectory: "file://devhost/home/alice/%C3%A9t%C3%A9%20x") == "/home/alice/été x")
        #expect(ActionPlanner.path(ofWorkingDirectory: "file:///") == "/")
        #expect(ActionPlanner.path(ofWorkingDirectory: "/already/a/path") == "/already/a/path")
        #expect(ActionPlanner.path(ofWorkingDirectory: "file://devhost") == nil)
        #expect(ActionPlanner.path(ofWorkingDirectory: "relative/dir") == nil)
    }

    @Test func closeTabKillsEachPane() {
        #expect(ActionPlanner.closeTab(iWez.tabs[0]) == [.killPane(pane: 1), .killPane(pane: 2)])
    }

    @Test func renameTabTrimsAndSkipsNoChange() {
        let logs = iWez.tabs[1]
        #expect(ActionPlanner.renameTab(logs, title: " build ") == .renameTab(tabID: 11, title: "build"))
        #expect(ActionPlanner.renameTab(logs, title: "logs") == nil)
        #expect(ActionPlanner.renameTab(logs, title: " ") == .renameTab(tabID: 11, title: ""))
        #expect(ActionPlanner.renameTab(iWez.tabs[0], title: "") == nil)
    }

    @Test func renameWorkspaceKeepsThePrefixOnlyWhereItWas() {
        #expect(ActionPlanner.renameWorkspace(iWez, to: " relay ", prefix: "devhost:") == .renameWorkspace(old: "devhost:iWez", new: "devhost:relay"))
        #expect(ActionPlanner.renameWorkspace(iWez, to: "iWez", prefix: "devhost:") == nil)
        #expect(ActionPlanner.renameWorkspace(iWez, to: "", prefix: "devhost:") == nil)
        #expect(ActionPlanner.renameWorkspace(defaultWorkspace, to: "main", prefix: "devhost:") == .renameWorkspace(old: "default", new: "main"))
    }
}

@MainActor
@Suite struct ActionsStoreTests {
    let stores = IWezStores()
    let factory = FakeFactory()
    let actor: HostActor

    init() {
        stores.sync(records: [Fixture.record()])
        actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
    }

    var actions: ActionsStore { stores.actions }

    @Test func aReplyAfterPerformCompletesTheRecord() async {
        await actor.start()
        let id = actions.perform(.split(pane: 2, direction: .right), on: actor.commands)
        #expect(id == 1)
        #expect(actions.pending.map(\.action) == [.split(pane: 2, direction: .right)])
        #expect(actions.spawnedPane(host: Fixture.host, id: 1) == nil)

        actor.sink.yield(.actionResult(result(1, paneID: 9)))
        await actor.settle()
        #expect(actions.pending.isEmpty)
        #expect(actions.result(host: Fixture.host, id: 1) == result(1, paneID: 9))
        #expect(actions.spawnedPane(host: Fixture.host, id: 1) == 9)
        #expect(actions.latestFailure == nil)
        await actor.shutdown()
    }

    @Test func aRefusedActionSurfacesAsTheLatestFailure() async {
        await actor.start()
        let id = actions.perform(.renameTab(tabID: 11, title: "x"), on: actor.commands)
        actor.sink.yield(.actionResult(result(1, ok: false, message: nil)))
        await actor.settle()
        #expect(id == 1)
        #expect(actions.latestFailure?.message == "The mux refused the action.")
        #expect(actions.spawnedPane(host: Fixture.host, id: 1) == nil)
        await actor.shutdown()
    }

    @Test func awaitResultGetsALaterReplyOrTimesOut() async {
        await actor.start()
        let id = actions.perform(.spawnWorkspace(workspace: "devhost:a", cwd: nil, cols: 80, rows: 24), on: actor.commands)!
        let waiting = Task { await actions.awaitResult(host: Fixture.host, id: id, timeout: .seconds(30)) }
        await Task.yield()
        actor.sink.yield(.actionResult(result(id, paneID: 12)))
        await actor.settle()
        #expect(await waiting.value == result(id, paneID: 12))
        #expect(await actions.awaitResult(host: Fixture.host, id: id, timeout: .zero) == result(id, paneID: 12))

        let start = ContinuousClock.now
        #expect(await actions.awaitResult(host: Fixture.host, id: 99, timeout: .milliseconds(50)) == nil)
        #expect(ContinuousClock.now - start >= .milliseconds(50))
        await actor.shutdown()
    }

    @Test func removingTheHostEndsItsWaitersAndRecords() async {
        let id = actions.perform(.showOnDesktop(pane: 1), on: actor.commands)!
        let waiting = Task { await actions.awaitResult(host: Fixture.host, id: id, timeout: .seconds(30)) }
        await Task.yield()
        stores.sync(records: [])
        #expect(await waiting.value == nil)
        #expect(actions.records.isEmpty)
    }

    @Test func performAfterShutdownFailsWithoutSending() async {
        await actor.shutdown()
        factory.core.clearLog()
        #expect(actions.perform(.killPane(pane: 1), on: actor.commands) == nil)
        #expect(actions.latestFailure?.message == "The host is not connected.")
        #expect(actions.records.isEmpty)
        #expect(factory.core.log.isEmpty)
    }

    /// `HostDirectory` replaces a host's actor (Reconnect now, record edits); the new core numbers
    /// its actions from 1 again, so its actions must not meet the old core's records.
    @Test func aReplacedActorsActionsAreNotConfusedWithTheOldCoresActions() async {
        await actor.start()
        #expect(actions.perform(.split(pane: 2, direction: .right), on: actor.commands) == 1)
        actor.sink.yield(.actionResult(result(1, paneID: 9)))
        await actor.settle()
        #expect(actions.spawnedPane(host: Fixture.host, id: 1) == 9)
        await actor.shutdown()

        let replacement = HostActor(record: Fixture.record(), factory: factory, stores: stores)
        await replacement.start()
        #expect(actions.perform(.killPane(pane: 4), on: replacement.commands) == 1)
        #expect(actions.pending.map(\.action) == [.killPane(pane: 4)])
        #expect(await actions.awaitResult(host: Fixture.host, id: 1, timeout: .milliseconds(20)) == nil)

        replacement.sink.yield(.actionResult(result(1, ok: false, message: "pane 4 not found")))
        await replacement.settle()
        #expect(actions.latestFailure?.action == .killPane(pane: 4))
        #expect(actions.latestFailure?.message == "pane 4 not found")
        await replacement.shutdown()
    }
}

@MainActor
@Suite struct HostCommandsTests {
    let stores = IWezStores()
    let factory = FakeFactory()
    let actor: HostActor

    init() {
        stores.sync(records: [Fixture.record()])
        actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
    }

    @Test func callsReachTheCoreInTheOrderTheyWereMade() {
        let commands = actor.commands
        let holder = InputHolder()
        let a = InputItem.key(.character("a"), [])
        let enter = InputItem.key(.enter, [.control])
        commands.armInput(pane: 2, holder: holder, reason: "test") { _ in }
        #expect(commands.send(a, pane: 2, holder: holder))
        #expect(commands.sendOnce([.paste("ls"), enter], pane: 3, holder: holder))
        #expect(commands.perform(.split(pane: 2, direction: .down)) == 1)
        #expect(commands.send(enter, pane: 2, holder: holder))
        #expect(factory.core.log == [
            "arm 2", "send 2 \(a)", "sendOnce 3 \([InputItem.paste("ls"), enter])",
            "perform \(PaneAction.split(pane: 2, direction: .down))", "send 2 \(enter)",
        ])
    }

    @Test func aRefusedSendReportsFalse() {
        let holder = InputHolder()
        actor.commands.armInput(pane: 1, holder: holder, reason: "test") { _ in }
        factory.core.refusesInput = true
        #expect(!actor.commands.send(.paste("x"), pane: 1, holder: holder))
        #expect(!actor.commands.sendOnce([.paste("x")], pane: 1, holder: holder))
    }

    /// §7.7: one input lock per pane, shared by every window; the last claimant wins.
    @Test func thePaneLockHasOneHolderAndTheLastClaimantWins() {
        let commands = actor.commands
        let first = InputHolder()
        let second = InputHolder()
        let revoked = Mutex<[String]>([])
        let a = InputItem.key(.character("a"), [])
        #expect(!commands.send(a, pane: 1, holder: first), "nothing is armed yet")

        commands.armInput(pane: 1, holder: first, reason: "test") { pane in revoked.withLock { $0.append("first \(pane)") } }
        #expect(commands.send(a, pane: 1, holder: first))
        #expect(!commands.send(a, pane: 1, holder: second))

        commands.armInput(pane: 1, holder: second, reason: "test") { pane in revoked.withLock { $0.append("second \(pane)") } }
        #expect(revoked.withLock { $0 } == ["first 1"])
        #expect(commands.holder(of: 1) == second)
        #expect(!commands.send(a, pane: 1, holder: first))
        #expect(commands.send(a, pane: 1, holder: second))

        commands.disarmInput(pane: 1, holder: first, reason: "test")
        #expect(commands.holder(of: 1) == second, "a former holder's disarm leaves the pane armed")
        #expect(commands.send(a, pane: 1, holder: second))

        commands.armInput(pane: 2, holder: first, reason: "test") { _ in }
        #expect(commands.armedPanes == [1: second, 2: first])
        #expect(commands.send(a, pane: 2, holder: first))
        #expect(commands.send(a, pane: 1, holder: second))
        #expect(revoked.withLock { $0 } == ["first 1"], "arming another pane revokes nothing")

        commands.disarmInput(pane: 1, holder: second, reason: "test")
        #expect(commands.armedPanes == [2: first])
        #expect(!commands.send(a, pane: 1, holder: second))
        #expect(factory.core.log == [
            "arm 1", "send 1 \(a)",
            "disarm 1 \(HostCommands.claimedReason)", "arm 1", "send 1 \(a)",
            "send 1 \(a)",
            "arm 2", "send 2 \(a)", "send 1 \(a)",
            "disarm 1 test",
        ])
    }

    /// §7.7: a one-shot send never interleaves with another holder's typing; with the pane
    /// unlocked it goes out whether or not anything is armed.
    @Test func aOneShotSendNeedsThePaneFreeOrHeldBySender() {
        let commands = actor.commands
        let first = InputHolder()
        let second = InputHolder()
        let items: [InputItem] = [.paste("ls"), .key(.enter, [])]
        #expect(commands.sendOnce(items, pane: 1, holder: second), "no lock is held")

        commands.armInput(pane: 1, holder: first, reason: "test") { _ in }
        #expect(!commands.sendOnce(items, pane: 1, holder: second))
        #expect(commands.sendOnce(items, pane: 1, holder: first))
        #expect(commands.sendOnce(items, pane: 2, holder: second), "another pane's lock does not matter")

        commands.armInput(pane: 1, holder: second, reason: "test") { _ in }
        #expect(!commands.sendOnce(items, pane: 1, holder: first))
        #expect(commands.sendOnce(items, pane: 1, holder: second))
        #expect(factory.core.log.filter { $0.hasPrefix("sendOnce") } == [
            "sendOnce 1 \(items)", "sendOnce 1 \(items)", "sendOnce 2 \(items)", "sendOnce 1 \(items)",
        ])
    }

    /// `onRevoked` runs after the lock is released, so it can call back into the commands.
    @Test func theRevokedHolderIsToldOutsideTheLock() {
        let commands = actor.commands
        let first = InputHolder()
        let seenHolder = Mutex<InputHolder?>(nil)
        commands.armInput(pane: 3, holder: first, reason: "test") { pane in
            seenHolder.withLock { $0 = commands.holder(of: pane) }
        }
        let second = InputHolder()
        commands.armInput(pane: 3, holder: second, reason: "test") { _ in }
        #expect(seenHolder.withLock { $0 } == second)
    }

    /// §7.7: each time the claimant releases a pane, the holders it was taken from are told
    /// (oldest first) so they can claim it again. A holder keeps waiting until it claims the pane
    /// or disarms it, so with several windows the ones that did not win it back are told again.
    @Test func releasingAPaneTellsTheHoldersStillWaitingForIt() {
        let commands = actor.commands
        let first = InputHolder()
        let second = InputHolder()
        let third = InputHolder()
        let fourth = InputHolder()
        let released = Mutex<[String]>([])
        func arm(_ holder: InputHolder, _ name: String) {
            commands.armInput(pane: 1, holder: holder, reason: "test", onRevoked: { _ in }) { pane in
                released.withLock { $0.append("\(name) \(pane)") }
            }
        }
        func told() -> [String] { released.withLock { list in defer { list = [] }; return list } }
        arm(first, "first")
        arm(second, "second")
        arm(third, "third")
        arm(fourth, "fourth")
        commands.disarmInput(pane: 1, holder: second, reason: "test")
        #expect(commands.holder(of: 1) == fourth, "a waiting holder's disarm leaves the pane armed")
        #expect(told().isEmpty, "nothing is told while the pane is held")

        commands.disarmInput(pane: 1, holder: fourth, reason: "test")
        #expect(told() == ["first 1", "third 1"], "not the holder that let go of the pane")
        #expect(commands.holder(of: 1) == nil)

        // First wins the pane back; third, still waiting, is told when first lets go.
        arm(first, "first")
        commands.disarmInput(pane: 1, holder: first, reason: "test")
        #expect(told() == ["third 1"])

        arm(third, "third")
        commands.disarmInput(pane: 1, holder: third, reason: "test")
        #expect(told().isEmpty, "a holder that claimed the pane again waits no more")
    }

    /// test-m2: a pane that closed keeps no input lock, and the core drops its grant.
    @Test func aClosedPaneHoldsNoLock() async {
        await actor.start()
        let first = InputHolder()
        let second = InputHolder()
        let released = Mutex(0)
        actor.commands.armInput(pane: 2, holder: first, reason: "test", onRevoked: { _ in }) { _ in
            released.withLock { $0 += 1 }
        }
        actor.commands.armInput(pane: 2, holder: second, reason: "test") { _ in }
        actor.commands.armInput(pane: 3, holder: second, reason: "test") { _ in }
        factory.core.clearLog()
        actor.sink.yield(.paneGone(pane: 2))
        await actor.settle()
        #expect(actor.commands.armedPanes == [3: second])
        #expect(actor.commands.holder(of: 2) == nil)
        #expect(factory.core.log.filter { $0.hasPrefix("disarm") } == ["disarm 2 \(HostCommands.paneGoneReason)"])
        #expect(released.withLock { $0 } == 0, "nobody is told about a closed pane")
    }

    @Test func goingToTheBackgroundDisarmsEveryPane() async {
        await actor.setForeground(false)
        #expect(!factory.core.log.contains { $0.hasPrefix("disarm") })
        await actor.setForeground(true)

        let first = InputHolder()
        let second = InputHolder()
        actor.commands.armInput(pane: 2, holder: first, reason: "test") { _ in }
        actor.commands.armInput(pane: 3, holder: second, reason: "test") { _ in }
        await actor.setForeground(false)
        #expect(actor.commands.armedPanes.isEmpty)
        #expect(!actor.commands.send(.paste("x"), pane: 2, holder: first))
        #expect(!actor.commands.send(.paste("x"), pane: 3, holder: second))
        #expect(factory.core.log.filter { $0.hasPrefix("arm") || $0.hasPrefix("disarm") } == ["arm 2", "arm 3", "disarmAll background"])
    }

    @Test func shutdownDisarmsAndDetachesTheCore() async {
        let holder = InputHolder()
        actor.commands.armInput(pane: 2, holder: holder, reason: "test") { _ in }
        await actor.shutdown()
        #expect(actor.commands.armedPanes.isEmpty)
        #expect(factory.core.log.contains("disarmAll shutdown"))
        factory.core.clearLog()

        actor.commands.armInput(pane: 3, holder: holder, reason: "test") { _ in }
        #expect(actor.commands.holder(of: 3) == nil)
        #expect(!actor.commands.send(.paste("x"), pane: 2, holder: holder))
        #expect(!actor.commands.send(.paste("x"), pane: 3, holder: holder))
        #expect(!actor.commands.sendOnce([.paste("x")], pane: 3, holder: holder))
        #expect(actor.commands.perform(.killPane(pane: 3)) == 0)
        #expect(await actor.commands.upload(Data([1]), fileName: "a.png", directory: "~/p") == .failed(message: HostCommands.notConnectedMessage))
        actor.commands.disarmInput(pane: 3, holder: holder, reason: "test")
        #expect(factory.core.log.isEmpty)
    }

    @Test func uploadReachesTheCore() async {
        #expect(await actor.commands.upload(Data([1, 2, 3]), fileName: "paste.png", directory: "~/p") == .uploaded(path: "~/p/paste.png"))
        #expect(factory.core.log == ["upload 3 paste.png ~/p"])
    }
}
