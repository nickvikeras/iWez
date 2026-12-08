import CoreGraphics
import Foundation
import IWezModel
import IWezRender
import Synchronization
import Testing
@testable import IWezUI

/// Records every action sent to the core and every one-shot send; `perform` returns ids 1, 2, 3….
private final class ActionTestCore: HostCore {
    let sink: HostEventSink
    private let performed = Mutex<[PaneAction]>([])
    private let typed = Mutex<[(pane: UInt64, items: [InputItem])]>([])

    init(sink: HostEventSink) {
        self.sink = sink
    }

    var actions: [PaneAction] { performed.withLock { $0 } }
    var sentOnce: [(pane: UInt64, items: [InputItem])] { typed.withLock { $0 } }

    func connect() {}
    func resume() {}
    func networkChanged() {}
    func disconnect() { sink.yield(.state(.closed)) }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle { Subscription() }
    func markSeen(pane: UInt64) {}
    func requestImage(pane: UInt64, id: UInt64) {}
    func armInput(pane: UInt64, reason: String) {}
    func disarmInput(pane: UInt64, reason: String) {}
    func disarmAllInput(reason: String) {}
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome { .failed(message: "test") }
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle { NoLoopbackForward() }
    func listPlaces(program: String) async -> PlacesOutcome { .failed(message: "test") }
    func send(_ item: InputItem, pane: UInt64) -> Bool { false }
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool {
        typed.withLock { $0.append((pane, items)) }
        return true
    }
    func perform(_ action: PaneAction) -> UInt64 {
        performed.withLock {
            $0.append(action)
            return UInt64($0.count)
        }
    }

    final class Subscription: PaneSubscriptionHandle {
        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) {}
        func cancel() {}
    }
}

private final class ActionTestFactory: HostCoreFactory {
    private let made = Mutex<[String: ActionTestCore]>([:])
    private let latest = Mutex<ActionTestCore?>(nil)

    /// The core made last.
    var core: ActionTestCore? { latest.withLock { $0 } }

    /// The core made for `host`.
    func core(for host: UUID) -> ActionTestCore? {
        made.withLock { $0[host.uuidString] }
    }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = ActionTestCore(sink: events)
        made.withLock { $0[config.hostID] = core }
        latest.withLock { $0 = core }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        .failed(stage: "test", reason: "not connected")
    }
}

private func pane(_ id: UInt64, left: UInt16 = 0, cwd: String? = nil) -> MuxPane {
    MuxPane(paneID: id, title: "pane \(id)", cwd: cwd, cols: 80, rows: 24, left: left, top: 0, isActive: left == 0, isZoomed: false)
}

/// Workspace "devhost:w": tab 10 = [1], tab 11 = [2 | 3], all in window 1.
private func model(extraTab: MuxTab? = nil, tab11: [MuxPane]? = nil) -> [MuxWorkspace] {
    let tabs = [
        MuxTab(tabID: 10, windowID: 1, title: "one", panes: [pane(1, cwd: "file://devhost/home/alice/src")]),
        MuxTab(tabID: 11, windowID: 1, title: "two", panes: tab11 ?? [pane(2), pane(3, left: 81)]),
    ]
    return [MuxWorkspace(name: "devhost:w", tabs: tabs + (extraTab.map { [$0] } ?? []))]
}

/// Waits (up to 3 s) until `condition` holds.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// The panes the controller opened, in order.
@MainActor
private final class OpenedPanes {
    var panes: [PaneRef] = []
}

/// Settings' "Resize to phone automatically", as a test sets it.
@MainActor
private final class AutoResizeSwitch {
    var isOn = false
}

@MainActor
private final class ActionHarness {
    let stores = IWezStores()
    let factory = ActionTestFactory()
    let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    let actor: HostActor
    let controller: ActionController
    let autoResize = AutoResizeSwitch()
    private let openedPanes = OpenedPanes()

    init(
        live: Bool = true, spawnTimeout: Duration = ActionController.defaultSpawnTimeout,
        followUpTimeout: Duration = ActionController.defaultFollowUpTimeout
    ) async {
        let record = HostRecord(
            id: host, alias: "devhost", sshHost: "devhost.example", user: "alice", socketPath: "/tmp/sock",
            workspacePrefix: "devhost:")
        stores.sync(records: [record])
        let actor = HostActor(record: record, factory: factory, stores: stores)
        self.actor = actor
        controller = ActionController(
            stores: stores, hostActor: { [host] in $0 == host ? actor : nil }, prefix: { _ in "devhost:" },
            open: { [openedPanes] in openedPanes.panes.append($0) },
            isAutoPhoneResizeOn: { [autoResize] in autoResize.isOn }, spawnTimeout: spawnTimeout,
            followUpTimeout: followUpTimeout)
        await actor.start()
        if live { goLive() }
        sink.yield(.model(generation: 1, workspaces: model()))
        _ = await eventually { self.stores.model.workspaces(host: self.host).count == 1 && self.stores.hosts.isLive(self.host) == live }
    }

    var opened: [PaneRef] { openedPanes.panes }
    var sink: HostEventSink { factory.core!.sink }
    var sent: [PaneAction] { factory.core?.actions ?? [] }
    var workspace: ShownWorkspace { stores.model.workspaces(host: host)[0] }
    func ref(_ id: UInt64) -> PaneRef { PaneRef(host: host, pane: id) }
    func tab(_ id: UInt64) -> ShownTab { workspace.tabs.first { $0.tabID == id }! }

    func reply(id: UInt64, ok: Bool = true, message: String? = nil, pane: UInt64?, tab: UInt64? = nil) {
        sink.yield(.actionResult(ActionResult(id: id, ok: ok, message: message, paneID: pane, tabID: tab, windowID: nil)))
    }

    func goLive() {
        sink.yield(.state(.live(weztermVersion: "test", codec: 45, via: "ssh", transport: "streamlocal", connectMs: 1)))
    }

    func dropConnection() {
        sink.yield(.state(.connecting(attempt: 1, via: "ssh")))
    }
}

@MainActor
@Suite struct ActionControllerTests {
    @Test func newTabFromTheBoardStartsFromTheWorkspacesMostRecentlyViewedPane() async {
        let h = await ActionHarness()
        let other = PaneRef(host: UUID(), pane: 2)
        #expect(ActionController.recentPane(in: h.workspace, recent: [other, h.ref(3), h.ref(1)]) == h.ref(3))
        #expect(ActionController.recentPane(in: h.workspace, recent: [other]) == nil)
    }

    @Test func closePaneSendsNothingUntilConfirmed() async throws {
        let h = await ActionHarness()
        h.controller.closePane(h.ref(2))
        let request = try #require(h.controller.pendingClose)
        #expect(request.target == .pane(h.ref(2)))
        #expect(h.sent.isEmpty)

        h.controller.confirm(request)
        #expect(h.sent == [.killPane(pane: 2)])
        #expect(h.controller.pendingClose == nil)
    }

    @Test func cancellingACloseSendsNothing() async throws {
        let h = await ActionHarness()
        h.controller.closeTab(h.tab(11))
        #expect(h.controller.pendingClose != nil)
        h.controller.cancelClose()
        #expect(h.controller.pendingClose == nil)
        #expect(h.sent.isEmpty)
    }

    @Test func confirmedCloseTabKillsEveryPaneTheTabHasWhenConfirmed() async throws {
        let h = await ActionHarness()
        h.controller.closeTab(h.tab(11))
        let request = try #require(h.controller.pendingClose)
        // A pane splits off in the tab while the question is shown.
        h.sink.yield(.model(generation: 2, workspaces: model(tab11: [pane(2), pane(3, left: 81), pane(4, left: 120)])))
        #expect(await eventually { h.tab(11).panes.count == 3 })

        h.controller.confirm(request)
        #expect(h.sent == [.killPane(pane: 2), .killPane(pane: 3), .killPane(pane: 4)])
    }

    @Test func confirmingATabThatIsGoneSendsNothing() async throws {
        let h = await ActionHarness()
        h.controller.closeTab(h.tab(11))
        let request = try #require(h.controller.pendingClose)
        h.sink.yield(.model(generation: 2, workspaces: [MuxWorkspace(name: "devhost:w", tabs: [
            MuxTab(tabID: 10, windowID: 1, title: "one", panes: [pane(1)]),
        ])]))
        #expect(await eventually { h.workspace.tabs.count == 1 })
        h.controller.confirm(request)
        #expect(h.sent.isEmpty)
    }

    @Test func aCloseConfirmedWhileTheHostIsDisconnectedSendsNothingAndSaysSo() async throws {
        let h = await ActionHarness()
        h.controller.closePane(h.ref(2))
        let request = try #require(h.controller.pendingClose)
        h.dropConnection()
        #expect(await eventually { !h.stores.hosts.isLive(h.host) })

        h.controller.confirm(request)
        #expect(h.sent.isEmpty)
        #expect(h.controller.pendingClose == nil)
        #expect(h.stores.actions.latestFailure?.action == .killPane(pane: 2))
        #expect(h.stores.actions.latestFailure?.message == "The host is not connected. Nothing was closed.")
    }

    /// WezTerm's ids restart when the mux restarts, so after a reconnect tab 11 and pane 2 may be
    /// other programs: the question the user answered was about the old ones.
    @Test func aCloseConfirmedAfterTheHostReconnectedSendsNothing() async throws {
        let h = await ActionHarness()
        let asked = try #require(h.stores.hosts.liveSession(of: h.host))
        h.controller.closeTab(h.tab(11))
        let request = try #require(h.controller.pendingClose)
        h.dropConnection()
        h.goLive()
        #expect(await eventually { h.stores.hosts.liveSession(of: h.host).map { $0 != asked } ?? false })
        #expect(h.tab(11).panes.count == 2)

        h.controller.confirm(request)
        #expect(h.sent.isEmpty)
        #expect(h.stores.actions.latestFailure?.action == .killPane(pane: 2))
        #expect(h.stores.actions.latestFailure?.message == "The host reconnected after you were asked. Nothing was closed.")

        // A close asked in the new session goes out.
        h.controller.closeTab(h.tab(11))
        h.controller.confirm(try #require(h.controller.pendingClose))
        #expect(h.sent == [.killPane(pane: 2), .killPane(pane: 3)])
    }

    @Test func aRenameSheetAnsweredAfterTheHostReconnectedSendsNothing() async throws {
        let h = await ActionHarness()
        h.controller.requestRename(h.tab(11))
        guard case let .renameTab(tab, session) = h.controller.sheet else {
            Issue.record("no rename sheet")
            return
        }
        h.controller.requestRename(h.workspace)
        guard case let .renameWorkspace(workspace, workspaceSession) = h.controller.sheet else {
            Issue.record("no rename sheet")
            return
        }
        h.dropConnection()
        h.goLive()
        #expect(await eventually { h.stores.hosts.liveSession(of: h.host).map { $0 != session } ?? false })

        h.controller.renameTab(tab, to: "build", askedIn: session)
        h.controller.renameWorkspace(workspace, to: "relay", askedIn: workspaceSession)
        #expect(h.sent.isEmpty)
        #expect(h.stores.actions.latestFailure?.message == "The host reconnected after you were asked. Nothing was renamed.")

        h.controller.renameTab(h.tab(11), to: "build", askedIn: h.stores.hosts.liveSession(of: h.host))
        #expect(h.sent == [.renameTab(tabID: 11, title: "build")])
    }

    @Test func actionsOnAHostThatIsNotLiveDoNothing() async {
        let h = await ActionHarness(live: false)
        #expect(!h.controller.isEnabled(host: h.host))
        h.controller.closePane(h.ref(1))
        h.controller.closeTab(h.tab(10))
        h.controller.requestNewWorkspace(host: h.host)
        h.controller.split(h.ref(1), .right)
        h.controller.newTab(from: h.ref(1))
        #expect(h.controller.pendingClose == nil)
        #expect(h.controller.sheet == nil)
        #expect(h.sent.isEmpty)
    }

    @Test func aSpawnedPaneOpensOnceItIsInTheModel() async throws {
        let h = await ActionHarness()
        h.controller.newTab(in: h.workspace, from: h.ref(1))
        #expect(h.sent == [.spawnTab(windowID: 1, workspace: "devhost:w", cwd: "/home/alice/src", cols: 161, rows: 24)])

        h.reply(id: 1, pane: 9)
        #expect(await eventually { h.stores.actions.spawnedPane(host: h.host, id: 1) == 9 })
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.opened.isEmpty)

        h.sink.yield(.model(generation: 2, workspaces: model(extraTab: MuxTab(tabID: 12, windowID: 1, title: "", panes: [pane(9)]))))
        #expect(await eventually { h.opened == [h.ref(9)] })
    }

    @Test(.timeLimit(.minutes(1))) func aSpawnWhosePaneNeverAppearsOpensNothing() async throws {
        let h = await ActionHarness(spawnTimeout: .milliseconds(300))
        h.controller.split(h.ref(1), .down)
        h.reply(id: 1, pane: 9)
        // The follow-up gives up at the deadline; the pane appears only after that.
        await h.controller.waitForSpawnFollowUp()
        h.sink.yield(.model(generation: 2, workspaces: model(extraTab: MuxTab(tabID: 12, windowID: 1, title: "", panes: [pane(9)]))))
        #expect(await eventually { h.stores.model.location(of: h.ref(9)) != nil })
        #expect(h.opened.isEmpty)
    }

    @Test func aFailedSpawnOpensNothingAndIsReported() async throws {
        let h = await ActionHarness()
        _ = h.controller.newWorkspace(host: h.host, name: "api", directory: "/srv")
        #expect(h.sent == [.spawnWorkspace(workspace: "devhost:api", cwd: "/srv", cols: 161, rows: 24)])
        // A refusal that still names a pane, and that pane then appears in the model.
        h.reply(id: 1, ok: false, message: "no such directory", pane: 9)
        #expect(await eventually { h.stores.actions.latestFailure?.message == "no such directory" })
        h.sink.yield(.model(generation: 2, workspaces: model() + [MuxWorkspace(name: "devhost:api", tabs: [
            MuxTab(tabID: 12, windowID: 2, title: "", panes: [pane(9)]),
        ])]))
        #expect(await eventually { h.stores.model.location(of: h.ref(9)) != nil })
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.opened.isEmpty)
    }

    @Test func onlyTheNewestSpawnIsOpened() async throws {
        let h = await ActionHarness()
        h.controller.split(h.ref(1), .right)
        h.controller.split(h.ref(2), .down)
        h.reply(id: 1, pane: 8)
        h.reply(id: 2, pane: 9)
        h.sink.yield(.model(generation: 2, workspaces: model(extraTab: MuxTab(
            tabID: 12, windowID: 1, title: "", panes: [pane(8), pane(9, left: 81)]))))
        #expect(await eventually { h.opened == [h.ref(9)] })
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.opened == [h.ref(9)])
    }

    /// §7.12: a place with no tab opens as a new tab at its directory in its workspace's window,
    /// titled with the place's tab once the mux replied, and the app shows it.
    @Test func openingAPlaceSpawnsAtItsDirectoryAndTitlesTheNewTab() async throws {
        let h = await ActionHarness()
        h.controller.openPlace(Place(workspace: "w", tab: "relay", cwd: "/home/alice/w/worktrees/relay"), host: h.host)
        #expect(h.sent == [.spawnTab(windowID: 1, workspace: "devhost:w", cwd: "/home/alice/w/worktrees/relay", cols: 161, rows: 24)])

        h.reply(id: 1, pane: 9, tab: 12)
        #expect(await eventually { h.sent.count == 2 })
        #expect(h.sent.last == .renameTab(tabID: 12, title: "relay"))
        h.sink.yield(.model(generation: 2, workspaces: model(extraTab: MuxTab(tabID: 12, windowID: 1, title: "relay", panes: [pane(9)]))))
        #expect(await eventually { h.opened == [h.ref(9)] })
    }

    /// A place whose workspace has no window on the host opens a new window with the prefixed name.
    @Test func aPlaceInAWorkspaceWithNoWindowOpensANewWindow() async throws {
        let h = await ActionHarness()
        h.controller.openPlace(Place(workspace: "api", tab: "master", cwd: "/srv/api/master"), host: h.host)
        #expect(h.sent == [.spawnWorkspace(workspace: "devhost:api", cwd: "/srv/api/master", cols: 161, rows: 24)])
        h.reply(id: 1, pane: 9, tab: 12)
        #expect(await eventually { h.sent.last == .renameTab(tabID: 12, title: "master") })
    }

    @Test func aRefusedPlaceSpawnTitlesNothing() async throws {
        let h = await ActionHarness()
        h.controller.openPlace(Place(workspace: "w", tab: "relay", cwd: "/gone"), host: h.host)
        h.reply(id: 1, ok: false, message: "no such directory", pane: nil)
        #expect(await eventually { h.stores.actions.latestFailure?.message == "no such directory" })
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.sent.count == 1)
    }

    /// §7.12 create: an untitled tab at the command's directory, then the rendered text typed into
    /// its pane as a paste followed by Enter.
    @Test func aCreateCommandIsTypedIntoItsNewTab() async throws {
        let h = await ActionHarness()
        let creator = PlaceCreator(workspace: "w", label: "New worktree", cwd: "/home/alice/w/master", command: "git worktree add ../{name} && cd ../{name}")
        h.controller.create(creator, values: ["name": "relay"], host: h.host)
        #expect(h.sent == [.spawnTab(windowID: 1, workspace: "devhost:w", cwd: "/home/alice/w/master", cols: 161, rows: 24)])

        h.reply(id: 1, pane: 9, tab: 12)
        let core = try #require(h.factory.core)
        #expect(await eventually { core.sentOnce.count == 1 })
        #expect(core.sentOnce.first?.pane == 9)
        #expect(core.sentOnce.first?.items == [.paste("git worktree add ../relay && cd ../relay"), .key(.enter, [])])
        #expect(h.sent.count == 1)
    }

    /// A command with no placeholders still follows the §7.11 template rules: `{{x}}` is `{x}`.
    @Test func aCommandWithoutPlaceholdersIsRenderedToo() async throws {
        let h = await ActionHarness()
        let creator = PlaceCreator(workspace: "w", label: "Brace", cwd: "/w", command: "echo {{x}} ${HOME}")
        h.controller.create(creator, values: [:], host: h.host)
        h.reply(id: 1, pane: 9, tab: 12)
        let core = try #require(h.factory.core)
        #expect(await eventually { core.sentOnce.count == 1 })
        #expect(core.sentOnce.first?.items == [.paste("echo {x} ${HOME}"), .key(.enter, [])])
    }

    /// A spawn reply after the open's deadline still titles the place's tab; it only does not open.
    @Test func aLateReplyStillTitlesThePlacesTab() async throws {
        let h = await ActionHarness(spawnTimeout: .milliseconds(200))
        h.controller.openPlace(Place(workspace: "w", tab: "relay", cwd: "/w/relay"), host: h.host)
        await h.controller.waitForSpawnFollowUp()
        h.reply(id: 1, pane: 9, tab: 12)
        #expect(await eventually { h.sent.last == .renameTab(tabID: 12, title: "relay") })
        #expect(h.opened.isEmpty)
    }

    @Test func noReplyAtAllSaysTheTabWasNotTitled() async throws {
        let h = await ActionHarness(spawnTimeout: .milliseconds(100), followUpTimeout: .milliseconds(200))
        h.controller.openPlace(Place(workspace: "w", tab: "relay", cwd: "/w/relay"), host: h.host)
        #expect(await eventually { h.stores.actions.latestFailure?.message == ActionText.placeNoReply })
        #expect(h.sent.count == 1)
    }
}

/// Resize to phone (§10.6). Tab 11 is pane 2 (80×24, active) | pane 3, a 161×24 tab.
@MainActor
@Suite struct ResizeToPhoneTests {
    static let resize = PaneAction.resizeToPhone(tabID: 11, pane: 2, cols: 60, rows: 24)
    static let restore = PaneAction.restorePaneSize(tabID: 11, pane: 2)

    /// Asks for and confirms the resize of pane 2 at a 60×30 fit (rows clamped to the tab's 24),
    /// then answers it.
    private func resized(_ h: ActionHarness, ok: Bool = true, message: String? = nil) async throws {
        h.controller.requestResizeToPhone(h.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        h.controller.confirm(try #require(h.controller.pendingResize))
        h.reply(id: 1, ok: ok, message: message, pane: nil)
        #expect(await eventually { h.stores.phoneSizes.record(for: h.ref(2))?.state != .resizing })
    }

    @Test func onlyTheActivePaneOfAnUnzoomedTabOnALiveHostIsOffered() async throws {
        let h = await ActionHarness()
        #expect(h.controller.phoneSizeItem(for: h.ref(2)) == .resize(refusal: nil))
        #expect(h.controller.phoneSizeItem(for: h.ref(3)) == .resize(refusal: .notActivePane))
        #expect(h.controller.phoneSizeItem(for: h.ref(99)) == nil)
        h.controller.requestResizeToPhone(h.ref(3), fitting: TerminalSize(cols: 60, rows: 30))
        #expect(h.controller.pendingResize == nil)

        // The desktop zoomed pane 3: the tab is zoomed.
        h.sink.yield(.model(generation: 2, workspaces: model(tab11: [
            pane(2), MuxPane(paneID: 3, title: "pane 3", cwd: nil, cols: 161, rows: 24, left: 81, top: 0, isActive: true, isZoomed: true),
        ])))
        #expect(await eventually { h.controller.phoneSizeItem(for: h.ref(2)) == .resize(refusal: .tabIsZoomed) })
        h.controller.requestResizeToPhone(h.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        #expect(h.controller.pendingResize == nil)
        #expect(ActionText.resizeToPhoneRefusal(.notActivePane) == "Only the tab's active pane")
        #expect(ActionText.resizeToPhoneRefusal(.tabIsZoomed) == "The tab is zoomed on the desktop")

        let offline = await ActionHarness(live: false)
        #expect(!offline.controller.isEnabled(host: offline.host))
        offline.controller.requestResizeToPhone(offline.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        #expect(offline.controller.pendingResize == nil)
        #expect(offline.sent.isEmpty)
    }

    @Test func theQuestionGatesTheResizeAndCancelSendsNothing() async throws {
        let h = await ActionHarness()
        h.controller.requestResizeToPhone(h.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        let request = try #require(h.controller.pendingResize)
        #expect(request.title == "Resize to this device?")
        #expect(request.message.contains("becomes 60×24"))
        #expect(request.message.contains("the desktop has it at 80×24"))
        #expect(request.message.contains("Some programs duplicate their output in the scrollback on every resize"))
        // The restore controls, named as the user sees them (the header chip first), and leaving.
        #expect(request.message.contains("tap the phone-size chip, or Restore desktop size in the pane menu"))
        #expect(request.message.contains("when you leave this pane or the app"))
        #expect(h.sent.isEmpty)
        h.controller.cancelResize()
        #expect(h.controller.pendingResize == nil)
        #expect(h.sent.isEmpty)
        #expect(h.stores.phoneSizes.record(for: h.ref(2)) == nil)

        h.controller.requestResizeToPhone(h.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        h.controller.confirm(try #require(h.controller.pendingResize))
        #expect(h.sent == [Self.resize])
        #expect(h.controller.pendingResize == nil)
    }

    @Test func aResizeAnsweredAfterTheHostReconnectedSendsNothing() async throws {
        let h = await ActionHarness()
        let asked = try #require(h.stores.hosts.liveSession(of: h.host))
        h.controller.requestResizeToPhone(h.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        let request = try #require(h.controller.pendingResize)
        h.dropConnection()
        h.goLive()
        #expect(await eventually { h.stores.hosts.liveSession(of: h.host).map { $0 != asked } ?? false })

        h.controller.confirm(request)
        #expect(h.sent.isEmpty)
        #expect(h.stores.phoneSizes.record(for: h.ref(2)) == nil)
        #expect(h.stores.actions.latestFailure?.action == Self.resize)
        #expect(h.stores.actions.latestFailure?.message == "The host reconnected after you were asked. Nothing was resized.")
    }

    @Test func restoreFromTheChipOrMenuSendsOneUnzoom() async throws {
        let h = await ActionHarness()
        h.controller.restorePaneSize(h.ref(2))
        #expect(h.sent.isEmpty)

        try await resized(h)
        #expect(h.controller.phoneSizeItem(for: h.ref(2)) == .restore(enabled: true))
        let record = try #require(h.stores.phoneSizes.record(for: h.ref(2)))
        #expect(PhoneSizeChipLabel(record).text == "Phone size 60×24")
        #expect(PhoneSizeChipLabel(record).offersRestore)
        // A narrow header (an iPhone in portrait) shows the size alone beside the phone icon;
        // VoiceOver hears the whole state and the restore it offers.
        #expect(PhoneSizeChipLabel(record).compactText == "60×24")
        #expect(PhoneSizeChipLabel(record).accessibilityText == "Phone size 60 by 24, restore desktop size")

        h.controller.restorePaneSize(h.ref(2))
        h.controller.restorePaneSize(h.ref(2))
        #expect(h.sent == [Self.resize, Self.restore])
        #expect(h.controller.phoneSizeItem(for: h.ref(2)) == .restore(enabled: false))
        let restoring = try #require(h.stores.phoneSizes.record(for: h.ref(2)))
        #expect(PhoneSizeChipLabel(restoring).accessibilityText == "Restoring the desktop size…")
    }

    @Test func leavingAPhoneSizedPaneRestoresItOnce() async throws {
        let h = await ActionHarness()
        // No record: leaving sends nothing.
        h.controller.leftPane(h.ref(1), now: h.ref(2))
        #expect(h.sent.isEmpty)

        try await resized(h)
        // Still on the pane (the same pane shown again): nothing is sent.
        h.controller.leftPane(h.ref(2), now: h.ref(2))
        #expect(h.sent == [Self.resize])
        // Paging to pane 3 restores pane 2; going back to the Board afterwards sends nothing more.
        h.controller.leftPane(h.ref(2), now: h.ref(3))
        h.controller.leftPane(h.ref(2), now: nil)
        #expect(h.sent == [Self.resize, Self.restore])
    }

    @Test func goingBackToTheBoardRestoresThePaneOnScreen() async throws {
        let h = await ActionHarness()
        try await resized(h)
        h.controller.leftPane(h.ref(2), now: nil)
        #expect(h.sent == [Self.resize, Self.restore])
    }

    /// Tab 11 with pane 2 zoomed at the phone size.
    private static let phoneSizedTab11 = [
        MuxPane(paneID: 2, title: "pane 2", cwd: nil, cols: 60, rows: 24, left: 0, top: 0, isActive: true, isZoomed: true),
        pane(3, left: 81),
    ]

    @Test func leavingAPhoneSizedPaneWhileTheHostIsNotLiveRestoresItOnceWhenLive() async throws {
        let h = await ActionHarness()
        try await resized(h)
        h.dropConnection()
        #expect(await eventually { !h.stores.hosts.isLive(h.host) })
        h.controller.leftPane(h.ref(2), now: h.ref(3))
        #expect(h.sent == [Self.resize])
        // The chip says the restore waits for the host; neither it nor the menu offers another.
        let waiting = try #require(h.stores.phoneSizes.record(for: h.ref(2)))
        #expect(PhoneSizeChipLabel(waiting).text == "Restores the desktop size once connected")
        #expect(!PhoneSizeChipLabel(waiting).offersRestore)
        #expect(h.controller.phoneSizeItem(for: h.ref(2)) == .restore(enabled: false))
        h.controller.restorePaneSize(h.ref(2))
        #expect(h.sent == [Self.resize])

        // Live again, and the reconnect's first model still shows pane 2 zoomed: one unzoom.
        h.goLive()
        h.sink.yield(.model(generation: 2, workspaces: model(tab11: Self.phoneSizedTab11)))
        #expect(await eventually { h.stores.phoneSizes.record(for: h.ref(2))?.state == .restoring })
        h.sink.yield(.model(generation: 3, workspaces: model(tab11: [Self.phoneSizedTab11[0], pane(3, left: 90)])))
        #expect(await eventually { h.tab(11).panes[1].left == 90 })
        #expect(h.sent == [Self.resize, Self.restore])
    }

    @Test func aRestoreWaitingForTheHostSendsNothingWhenThePaneCameBackUnzoomed() async throws {
        let h = await ActionHarness()
        try await resized(h)
        h.dropConnection()
        #expect(await eventually { !h.stores.hosts.isLive(h.host) })
        h.controller.leftPane(h.ref(2), now: nil)
        h.goLive()
        h.sink.yield(.model(generation: 2, workspaces: model()))
        #expect(await eventually { h.stores.phoneSizes.record(for: h.ref(2)) == nil })
        #expect(h.sent == [Self.resize])
        #expect(h.stores.actions.latestFailure == nil)
    }

    @Test func aResizeThatFailedAfterTheZoomStillOffersRestore() async throws {
        let h = await ActionHarness()
        try await resized(h, ok: false, message: "resize failed (pane 2 stays zoomed; restoring its size unzooms it)")
        #expect(h.stores.actions.latestFailure?.action == Self.resize)
        #expect(h.controller.phoneSizeItem(for: h.ref(2)) == .restore(enabled: true))
        h.controller.restorePaneSize(h.ref(2))
        #expect(h.sent == [Self.resize, Self.restore])
    }

    @Test func aRestoreToAnotherSizeIsReportedAndTheDesktopsUnzoomClearsTheRecord() async throws {
        let h = await ActionHarness()
        try await resized(h)
        // The desktop set the tab's size again while the pane is zoomed.
        h.sink.yield(.model(generation: 2, workspaces: model(tab11: [
            MuxPane(paneID: 2, title: "pane 2", cwd: nil, cols: 161, rows: 24, left: 0, top: 0, isActive: true, isZoomed: true),
            pane(3, left: 81),
        ])))
        #expect(await eventually {
            h.stores.phoneSizes.record(for: h.ref(2))?.state == .desktopResized(TerminalSize(cols: 161, rows: 24))
        })
        let record = try #require(h.stores.phoneSizes.record(for: h.ref(2)))
        #expect(PhoneSizeChipLabel(record).text == "The desktop changed the size to 161×24")
        h.controller.restorePaneSize(h.ref(2))
        h.reply(id: 2, pane: nil)
        h.sink.yield(.model(generation: 3, workspaces: model(tab11: [
            MuxPane(paneID: 2, title: "pane 2", cwd: nil, cols: 79, rows: 24, left: 0, top: 0, isActive: true, isZoomed: false),
            pane(3, left: 81),
        ])))
        #expect(await eventually { h.stores.actions.latestFailure?.action == Self.restore })
        #expect(h.stores.actions.latestFailure?.message == "The desktop size was not restored exactly: now 79×24, was 80×24.")
        #expect(h.stores.phoneSizes.record(for: h.ref(2)) == nil)

        // Resized again, then the desktop unzooms it: the record goes quietly.
        h.stores.actions.dismissFailure()
        h.sink.yield(.model(generation: 4, workspaces: model()))
        #expect(await eventually { h.tab(11).panes[0].cols == 80 })
        h.controller.requestResizeToPhone(h.ref(2), fitting: TerminalSize(cols: 60, rows: 30))
        h.controller.confirm(try #require(h.controller.pendingResize))
        h.reply(id: 3, pane: nil)
        #expect(await eventually { h.stores.phoneSizes.record(for: h.ref(2))?.state == .phoneSized })
        h.sink.yield(.model(generation: 5, workspaces: model()))
        #expect(await eventually { h.stores.phoneSizes.record(for: h.ref(2)) == nil })
        #expect(h.controller.phoneSizeItem(for: h.ref(2)) == .resize(refusal: nil))
        #expect(h.stores.actions.latestFailure == nil)
        #expect(h.sent == [Self.resize, Self.restore, Self.resize])
    }

    /// Two hosts, each with pane 2 resized to the phone; the second is not live when the app goes
    /// to the background, so its restore waits until it is live again.
    @Test func goingToTheBackgroundRestoresEveryPhoneSizedPaneOnce() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "iwez-ui-tests-\(UUID().uuidString)")
        let records = try HostRecordStore(fileURL: base.appending(path: "hosts.json"))
        let hosts = [
            UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!,
        ]
        for (index, host) in hosts.enumerated() {
            try records.upsert(HostRecord(
                id: host, alias: "host\(index)", sshHost: "h\(index).example", user: "alice", socketPath: "/tmp/sock"))
        }
        let factory = ActionTestFactory()
        let directory = HostDirectory(
            records: records, stores: IWezStores(), factory: factory, traceDirectory: base.appending(path: "traces"),
            launchOptions: LaunchOptions(arguments: [], agentRunOptionsAllowed: true),
            settings: AppSettings(defaults: UserDefaults(suiteName: "iwez-ui-tests-\(UUID().uuidString)")!),
            now: Date(timeIntervalSince1970: 1_790_000_000))
        await directory.start()
        let stores = directory.stores
        let live = HostConnectionState.live(weztermVersion: "test", codec: 45, via: "ssh", transport: "streamlocal", connectMs: 1)
        let cores = try hosts.map { try #require(factory.core(for: $0)) }
        for (host, core) in zip(hosts, cores) {
            core.sink.yield(.state(live))
            core.sink.yield(.model(generation: 1, workspaces: model()))
            #expect(await eventually { stores.hosts.isLive(host) && stores.model.location(of: PaneRef(host: host, pane: 2)) != nil })
        }

        // Nothing is phone-sized: nothing is sent, and the trip still counts: the automatic resize
        // starts a new showing after each one (`AutoPhoneResize`).
        #expect(stores.phoneSizes.restoreAllCount == 0)
        directory.restorePhoneSizedPanes()
        #expect(cores.flatMap(\.actions).isEmpty)
        #expect(stores.phoneSizes.restoreAllCount == 1)

        for (host, core) in zip(hosts, cores) {
            let pane = PaneRef(host: host, pane: 2)
            let tab = try #require(stores.model.location(of: pane)?.tab)
            let actor = try #require(directory.actor(for: host))
            stores.phoneSizes.resize(pane, in: tab, action: Self.resize, on: actor.commands, actions: stores.actions)
            core.sink.yield(.actionResult(ActionResult(id: 1, ok: true, message: nil, paneID: nil, tabID: nil, windowID: nil)))
            #expect(await eventually { stores.phoneSizes.record(for: pane)?.state == .phoneSized })
        }
        cores[1].sink.yield(.state(.connecting(attempt: 1, via: "ssh")))
        #expect(await eventually { !stores.hosts.isLive(hosts[1]) })

        directory.restorePhoneSizedPanes()
        directory.restorePhoneSizedPanes()
        #expect(cores[0].actions == [Self.resize, Self.restore])
        #expect(cores[1].actions == [Self.resize])
        #expect(stores.phoneSizes.record(for: PaneRef(host: hosts[1], pane: 2))?.state == .phoneSized)

        // The second host is live again and still shows the pane zoomed: its restore goes out once.
        cores[1].sink.yield(.state(live))
        cores[1].sink.yield(.model(generation: 2, workspaces: model(tab11: Self.phoneSizedTab11)))
        #expect(await eventually { stores.phoneSizes.record(for: PaneRef(host: hosts[1], pane: 2))?.state == .restoring })
        directory.restorePhoneSizedPanes()
        #expect(cores[1].actions == [Self.resize, Self.restore])
        #expect(cores[0].actions == [Self.resize, Self.restore])
        #expect(stores.phoneSizes.restoreAllCount == 4)
    }

    @Test func theFittingSizeCountsWholeCells() {
        let metrics = CellMetrics(fontSize: 12, scale: 2)
        let exact = CGSize(width: metrics.cellWidth * 40, height: metrics.cellHeight * 20)
        #expect(TerminalZoom.fittingSize(viewSize: exact, fontSize: 12, scale: 2) == TerminalSize(cols: 40, rows: 20))
        let short = CGSize(width: exact.width - 0.5, height: exact.height - 0.5)
        #expect(TerminalZoom.fittingSize(viewSize: short, fontSize: 12, scale: 2) == TerminalSize(cols: 39, rows: 19))
        #expect(TerminalZoom.fittingSize(viewSize: .zero, fontSize: 12, scale: 2) == nil)
        // Fit-width is read at 1:1; a pinched size is kept.
        #expect(TerminalZoom.phoneFontSize(mode: .fitWidth, current: 7) == TerminalZoom.oneToOneFontSize)
        #expect(TerminalZoom.phoneFontSize(mode: .pinched, current: 9) == 9)
    }

    @Test func theAutomaticResizeNeedsTheSettingAndAPaneWiderThanTheFit() async throws {
        let h = await ActionHarness()
        let fit = TerminalSize(cols: 60, rows: 30)
        #expect(!h.controller.isAutoPhoneResizeOn)
        #expect(!h.controller.resizeToPhoneAutomatically(h.ref(2), fitting: fit))
        h.autoResize.isOn = true
        #expect(h.controller.isAutoPhoneResizeOn)
        // The tab's other pane is not offered the resize, and an 80-column pane already fits a fit of
        // 80 columns: nothing is sent, and nothing is reported.
        #expect(!h.controller.resizeToPhoneAutomatically(h.ref(3), fitting: fit))
        #expect(!h.controller.resizeToPhoneAutomatically(h.ref(2), fitting: TerminalSize(cols: 80, rows: 30)))
        #expect(h.sent.isEmpty)
        #expect(h.stores.actions.latestFailure == nil)

        // The active pane, wider than the fit: the resize a confirmed one sends, with no question.
        #expect(h.controller.resizeToPhoneAutomatically(h.ref(2), fitting: fit))
        #expect(h.sent == [Self.resize])
        #expect(h.controller.pendingResize == nil)
        h.reply(id: 1, pane: nil)
        #expect(await eventually { h.stores.phoneSizes.record(for: h.ref(2))?.state == .phoneSized })
        // With its record, nothing more is sent; leaving the pane restores it.
        #expect(!h.controller.resizeToPhoneAutomatically(h.ref(2), fitting: fit))
        h.controller.leftPane(h.ref(2), now: h.ref(3))
        #expect(h.sent == [Self.resize, Self.restore])

        let offline = await ActionHarness(live: false)
        offline.autoResize.isOn = true
        #expect(!offline.controller.resizeToPhoneAutomatically(offline.ref(2), fitting: fit))
        #expect(offline.sent.isEmpty)
    }

    /// An agent-run exercise asks for every resize itself, so the setting does not apply in one.
    @Test func theSettingTurnsTheAutomaticResizeOnOutsideExercisesOnly() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "iwez-ui-tests-\(UUID().uuidString)")
        let records = try HostRecordStore(fileURL: base.appending(path: "hosts.json"))
        let settings = AppSettings(defaults: UserDefaults(suiteName: "iwez-ui-tests-\(UUID().uuidString)")!)
        func controller(_ arguments: [String]) -> ActionController {
            let directory = HostDirectory(
                records: records, stores: IWezStores(), factory: ActionTestFactory(),
                traceDirectory: base.appending(path: "traces"),
                launchOptions: LaunchOptions(arguments: arguments, agentRunOptionsAllowed: true), settings: settings)
            return ActionController(directory: directory, router: AppRouter())
        }
        let plain = controller([])
        let exercise = controller(["-iwez.exercise", "m3"])
        #expect(!plain.isAutoPhoneResizeOn)
        settings.autoResizeToPhone = true
        #expect(plain.isAutoPhoneResizeOn)
        #expect(!exercise.isAutoPhoneResizeOn)
    }
}

/// `AutoPhoneResize` (§10.6): one decision per showing of a pane.
@Suite struct AutoPhoneResizeTests {
    static let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    static let fit = TerminalSize(cols: 60, rows: 30)

    /// Everything the decision needs is known for `pane`.
    static func ready(_ pane: UInt64, restoreAllCount: UInt64 = 0) -> AutoPhoneResize.Conditions {
        AutoPhoneResize.Conditions(
            pane: PaneRef(host: host, pane: pane), restoreAllCount: restoreAllCount, isOn: true, isForeground: true,
            isLive: true, hasRecord: false, showsAlone: true, fit: fit)
    }

    /// The screen's order: the conditions change, then, when they held for the dwell, the decision.
    static func held(_ conditions: AutoPhoneResize.Conditions, _ auto: inout AutoPhoneResize) -> TerminalSize? {
        auto.observe(conditions)
        return auto.decide(conditions)
    }

    @Test func aShowingDecidesOnceWhenEverythingIsKnown() {
        var auto = AutoPhoneResize()
        let unknown: [WritableKeyPath<AutoPhoneResize.Conditions, Bool>] = [\.isOn, \.isForeground, \.isLive, \.showsAlone]
        for condition in unknown {
            var waiting = Self.ready(2)
            waiting[keyPath: condition] = false
            #expect(!waiting.isReady)
            #expect(Self.held(waiting, &auto) == nil)
        }
        // The palette or overview over the screen, or the soft keyboard up.
        let blockers: [WritableKeyPath<AutoPhoneResize.Conditions, Bool>] = [\.isCovered, \.isSoftKeyboardUp]
        for blocker in blockers {
            var waiting = Self.ready(2)
            waiting[keyPath: blocker] = true
            #expect(!waiting.isReady)
            #expect(Self.held(waiting, &auto) == nil)
        }
        var beforeLayout = Self.ready(2)
        beforeLayout.fit = nil
        #expect(Self.held(beforeLayout, &auto) == nil)
        // A restore of an earlier resize still settling.
        var settling = Self.ready(2)
        settling.hasRecord = true
        #expect(Self.held(settling, &auto) == nil)

        #expect(Self.held(Self.ready(2), &auto) == Self.fit)
        // Phone-sized, then unzoomed on the desktop or restored by the user: no second resize.
        #expect(Self.held(settling, &auto) == nil)
        #expect(Self.held(Self.ready(2), &auto) == nil)
    }

    @Test func anotherPaneOrABackgroundTripStartsANewShowing() {
        var auto = AutoPhoneResize()
        #expect(Self.held(Self.ready(2), &auto) == Self.fit)
        // Paged past pane 3 (its dwell cut short) and back: pane 2, restored on leaving, is decided
        // again; a decision for pane 3's conditions after that belongs to no showing.
        auto.observe(Self.ready(3))
        auto.observe(Self.ready(2))
        #expect(auto.decide(Self.ready(3)) == nil)
        #expect(auto.decide(Self.ready(2)) == Self.fit)

        // The app went to the background, which restores every phone-sized pane: decided again once
        // the app is in front and the restore settled.
        var inBackground = Self.ready(2, restoreAllCount: 1)
        inBackground.isForeground = false
        inBackground.hasRecord = true
        #expect(Self.held(inBackground, &auto) == nil)
        var restoring = Self.ready(2, restoreAllCount: 1)
        restoring.hasRecord = true
        #expect(Self.held(restoring, &auto) == nil)
        #expect(Self.held(Self.ready(2, restoreAllCount: 1), &auto) == Self.fit)
        #expect(Self.held(Self.ready(2, restoreAllCount: 1), &auto) == nil)
    }
}

@Suite struct ActionFormTests {
    @Test func newWorkspaceNamesGetTheHostPrefixOnce() {
        var form = NewWorkspaceForm(prefix: "devhost:")
        #expect(form.shownPrefix == "devhost:")
        #expect(form.rawName == nil)
        #expect(!form.canCreate)
        form.name = "  api "
        #expect(form.rawName == "devhost:api")
        form.name = "devhost:api"
        #expect(form.rawName == "devhost:api")
        #expect(form.canCreate)

        let bare = NewWorkspaceForm(name: "api", prefix: "")
        #expect(bare.shownPrefix == nil)
        #expect(bare.rawName == "api")
    }

    @Test func newWorkspaceDirectoryIsEmptyOrAbsolute() {
        var form = NewWorkspaceForm(name: "api", prefix: nil)
        #expect(form.canCreate)
        form.directory = "src/api"
        #expect(form.directoryIsInvalid)
        #expect(!form.canCreate)
        form.directory = " /home/alice/src "
        #expect(!form.directoryIsInvalid)
        #expect(form.trimmedDirectory == "/home/alice/src")
        #expect(form.canCreate)
    }

    private static let host = UUID()

    private static func tab(title: String, cwd: String?) -> ShownTab {
        Names.shownWorkspaces(host: host, workspaces: [MuxWorkspace(name: "w", tabs: [
            MuxTab(tabID: 1, windowID: 1, title: title, panes: [
                MuxPane(paneID: 1, title: "zsh", cwd: cwd, cols: 80, rows: 24, left: 0, top: 0, isActive: true, isZoomed: false),
            ]),
        ])], prefix: nil)[0].tabs[0]
    }

    @Test func renamingAnUntitledTabToItsShownNameSendsNothing() {
        let untitled = RenameTarget.tab(Self.tab(title: "", cwd: "/home/alice/worktrees/relay"))
        #expect(untitled.shownName == "relay")
        #expect(!untitled.canSave("relay"))
        #expect(!untitled.canSave(""))
        #expect(untitled.canSave("api"))

        let titled = RenameTarget.tab(Self.tab(title: "master", cwd: nil))
        #expect(!titled.canSave(" master "))
        #expect(titled.canSave(""))
    }

    @Test func renamingAWorkspaceNeedsANewNonEmptyName() throws {
        let workspace = try #require(Names.shownWorkspaces(
            host: Self.host, workspaces: [MuxWorkspace(name: "devhost:iWez", tabs: [])], prefix: "devhost:"
        ).first)
        let target = RenameTarget.workspace(workspace, prefix: "devhost:")
        #expect(target.shownName == "iWez")
        #expect(!target.canSave("iWez"))
        #expect(!target.canSave("  "))
        #expect(target.canSave("relay"))
    }
}
