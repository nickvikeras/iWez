import Foundation
import Testing
@testable import IWezModel

private func muxPane(
    _ id: UInt64, cols: UInt16, rows: UInt16, left: UInt16 = 0, top: UInt16 = 0, active: Bool = false, zoomed: Bool = false
) -> MuxPane {
    MuxPane(paneID: id, title: "pane \(id)", cwd: nil, cols: cols, rows: rows, left: left, top: top, isActive: active, isZoomed: zoomed)
}

private func ref(_ pane: UInt64) -> PaneRef { PaneRef(host: Fixture.host, pane: pane) }

/// Tab 10 = pane 1 (100×40, active) | pane 2 (99×40), a 200×40 tab; `pane1` replaces pane 1.
private func workspaces(pane1: MuxPane = muxPane(1, cols: 100, rows: 40, active: true)) -> [MuxWorkspace] {
    [MuxWorkspace(name: "devhost:w", tabs: [
        MuxTab(tabID: 10, windowID: 1, title: "", panes: [pane1, muxPane(2, cols: 99, rows: 40, left: 101)]),
    ])]
}

private func shownTab(_ workspaces: [MuxWorkspace]) -> ShownTab {
    Names.shownWorkspaces(host: Fixture.host, workspaces: workspaces, prefix: "devhost:")[0].tabs[0]
}

@Suite struct PhoneSizePlannerTests {
    @Test func onlyTheActivePaneOfATabWithNoZoomIsOffered() {
        let tab = shownTab(workspaces())
        #expect(ActionPlanner.phoneSizeRefusal(pane: ref(1), in: tab) == nil)
        #expect(ActionPlanner.phoneSizeRefusal(pane: ref(2), in: tab) == .notActivePane)
        #expect(ActionPlanner.phoneSizeRefusal(pane: ref(7), in: tab) == .notActivePane)
        let zoomed = shownTab(workspaces(pane1: muxPane(1, cols: 200, rows: 40, active: true, zoomed: true)))
        #expect(ActionPlanner.phoneSizeRefusal(pane: ref(1), in: zoomed) == .tabIsZoomed)
        #expect(ActionPlanner.resizeToPhone(ref(1), in: zoomed, fitting: TerminalSize(cols: 60, rows: 30)) == nil)
        #expect(ActionPlanner.resizeToPhone(ref(2), in: tab, fitting: TerminalSize(cols: 60, rows: 30)) == nil)
    }

    @Test func thePhoneSizeIsClampedToTheMinimumAndToTheZoomedTabSize() {
        // The zoomed size of the split tab is its panes' bounding box, 200×40.
        let tab = shownTab(workspaces())
        #expect(ActionPlanner.phoneSize(fitting: TerminalSize(cols: 60, rows: 30), tab: tab) == TerminalSize(cols: 60, rows: 30))
        #expect(ActionPlanner.phoneSize(fitting: TerminalSize(cols: 12, rows: 2), tab: tab) == TerminalSize(cols: 20, rows: 5))
        #expect(ActionPlanner.phoneSize(fitting: TerminalSize(cols: 250, rows: 90), tab: tab) == TerminalSize(cols: 200, rows: 40))
        #expect(ActionPlanner.resizeToPhone(ref(1), in: tab, fitting: TerminalSize(cols: 250, rows: 30))
            == .resizeToPhone(tabID: 10, pane: 1, cols: 200, rows: 30))
    }
}

@MainActor
@Suite struct PhoneSizeStoreTests {
    let stores = IWezStores()
    let factory = FakeFactory()
    let actor: HostActor

    init() {
        stores.sync(records: [Fixture.record()])
        actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
    }

    var phoneSizes: PhoneSizeStore { stores.phoneSizes }
    var performed: [String] { factory.core.log.filter { $0.hasPrefix("perform ") } }

    private static let live = HostConnectionState.live(
        weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1)

    private func start() async {
        await actor.start()
        actor.sink.yield(.state(Self.live))
        actor.sink.yield(.model(generation: 1, workspaces: workspaces()))
        await actor.settle()
    }

    private func state(_ state: HostConnectionState) async {
        actor.sink.yield(.state(state))
        await actor.settle()
    }

    private func tab() -> ShownTab { stores.model.location(of: ref(1))!.tab }

    private func model(_ generation: UInt64, pane1: MuxPane) async {
        actor.sink.yield(.model(generation: generation, workspaces: workspaces(pane1: pane1)))
        await actor.settle()
    }

    private func reply(_ id: UInt64, ok: Bool = true, message: String? = nil) async {
        actor.sink.yield(.actionResult(ActionResult(id: id, ok: ok, message: message, paneID: nil, tabID: nil, windowID: nil)))
        await actor.settle()
    }

    /// Sends the resize of pane 1 to 60×30 and answers it.
    private func resized(ok: Bool = true, message: String? = nil) async throws {
        let action = try #require(ActionPlanner.resizeToPhone(ref(1), in: tab(), fitting: TerminalSize(cols: 60, rows: 30)))
        let id = try #require(phoneSizes.resize(ref(1), in: tab(), action: action, on: actor.commands, actions: stores.actions))
        #expect(phoneSizes.record(for: ref(1))?.state == .resizing)
        await reply(id, ok: ok, message: message)
    }

    @Test func aResizeRecordsTheSizeBeforeAndFollowsTheDesktop() async throws {
        await start()
        try await resized()
        #expect(performed == ["perform \(PaneAction.resizeToPhone(tabID: 10, pane: 1, cols: 60, rows: 30))"])
        let record = try #require(phoneSizes.record(for: ref(1)))
        #expect(record.state == .phoneSized)
        #expect(record.sizeBefore == TerminalSize(cols: 100, rows: 40))
        #expect(record.phoneSize == TerminalSize(cols: 60, rows: 30))
        #expect(record.offersRestore)

        // The desktop sets the tab's size again while the pane is zoomed.
        await model(2, pane1: muxPane(1, cols: 200, rows: 40, active: true, zoomed: true))
        #expect(phoneSizes.record(for: ref(1))?.state == .desktopResized(TerminalSize(cols: 200, rows: 40)))
        #expect(phoneSizes.record(for: ref(1))?.offersRestore == true)
        await model(3, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        #expect(phoneSizes.record(for: ref(1))?.state == .phoneSized)

        // The desktop unzooms the pane: the record goes, and nothing is reported.
        await model(4, pane1: muxPane(1, cols: 100, rows: 40, active: true))
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure == nil)
        await actor.shutdown()
    }

    @Test func aModelSentBeforeTheResizesReplyDoesNotDecideIt() async throws {
        await start()
        let action = try #require(ActionPlanner.resizeToPhone(ref(1), in: tab(), fitting: TerminalSize(cols: 60, rows: 30)))
        let id = try #require(phoneSizes.resize(ref(1), in: tab(), action: action, on: actor.commands, actions: stores.actions))
        // The zoom's resync (pane at the tab's size) comes in the same batch as the reply, before it.
        stores.apply(host: Fixture.host, changes: [
            .model(generation: 2, workspaces: workspaces(pane1: muxPane(1, cols: 200, rows: 40, active: true, zoomed: true))),
            .actionResult(ActionResult(id: id, ok: true, message: nil, paneID: nil, tabID: nil, windowID: nil), date: Date()),
        ])
        #expect(phoneSizes.record(for: ref(1))?.state == .phoneSized)
        await actor.shutdown()
    }

    @Test func aResizeThatFailedAfterTheZoomStillOffersTheRestore() async throws {
        await start()
        try await resized(ok: false, message: "pane too small (pane 1 stays zoomed; restoring its size unzooms it)")
        #expect(phoneSizes.record(for: ref(1))?.state == .zoomedOnly)
        #expect(phoneSizes.record(for: ref(1))?.offersRestore == true)
        #expect(stores.actions.latestFailure?.message == "pane too small (pane 1 stays zoomed; restoring its size unzooms it)")
        await actor.shutdown()
    }

    /// The core's refusals sent before the zoom went out, and a held resize it dropped because the
    /// zoom was undone first: the pane is not zoomed.
    @Test(arguments: [
        "pane 1 is not the active pane of tab 10", "tab 10 already has a zoomed pane",
        "resize to phone needs a non-zero size, not 0x30", "pane 1 is not listed by the mux",
        "pane 1 is in tab 11, not tab 10", "not connected", "too many actions waiting for the mux",
        "restored before the resize went out; pane 1 was not resized",
        "pane 1 is no longer the zoomed pane of tab 10; it was not resized",
    ])
    func aResizeThatLeftThePaneUnzoomedLeavesNoRecord(message: String) async throws {
        await start()
        try await resized(ok: false, message: message)
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure?.message == message)
        await actor.shutdown()
    }

    /// Any other failure may have come after the zoom (the session ended, the mux failed the zoom
    /// or the resize): the restore stays offered until a model shows the pane unzoomed.
    @Test(arguments: [
        "session ended", "session ended (pane 1 stays zoomed; restoring its size unzooms it)",
        "unexpected reply ErrorResponse",
    ])
    func aResizeThatFailedAfterItWentOutKeepsARestorableRecord(message: String) async throws {
        await start()
        try await resized(ok: false, message: message)
        #expect(phoneSizes.record(for: ref(1))?.state == .zoomedOnly)
        #expect(phoneSizes.record(for: ref(1))?.offersRestore == true)
        // The reconnect's first model shows the pane zoomed: the record stays. One that shows it
        // unzoomed drops it.
        await model(2, pane1: muxPane(1, cols: 200, rows: 40, active: true, zoomed: true))
        #expect(phoneSizes.record(for: ref(1))?.state == .zoomedOnly)
        await model(3, pane1: muxPane(1, cols: 100, rows: 40, active: true))
        #expect(phoneSizes.record(for: ref(1)) == nil)
        await actor.shutdown()
    }

    @Test func aRestoreSettlesOnAnUnzoomedModelThatCameBeforeItsReply() async throws {
        await start()
        phoneSizes.restoreCheckTimeout = .seconds(30)
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        await model(2, pane1: muxPane(1, cols: 100, rows: 40, active: true))
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)
        await reply(2)
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure == nil)
        await actor.shutdown()
    }

    @Test func aModelThatStillShowsThePaneZoomedDoesNotSettleTheRestore() async throws {
        await start()
        phoneSizes.restoreCheckTimeout = .seconds(30)
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        await reply(2)
        await model(2, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)
        #expect(stores.actions.latestFailure == nil)
        await model(3, pane1: muxPane(1, cols: 100, rows: 40, active: true))
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure == nil)
        await actor.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func aRestoreAskedDuringAResizeWhoseReplyNeverCameIsSent() async throws {
        await start()
        phoneSizes.replyTimeout = .milliseconds(100)
        let action = try #require(ActionPlanner.resizeToPhone(ref(1), in: tab(), fitting: TerminalSize(cols: 60, rows: 30)))
        phoneSizes.resize(ref(1), in: tab(), action: action, on: actor.commands, actions: stores.actions)
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        try await Task.sleep(for: .milliseconds(400))
        #expect(performed.dropFirst() == ["perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))"])
        await actor.shutdown()
    }

    @Test func aPaneThatWentAwayLosesItsRecord() async throws {
        await start()
        try await resized()
        actor.sink.yield(.paneGone(pane: 1))
        await actor.settle()
        #expect(phoneSizes.record(for: ref(1)) == nil)
        phoneSizes.restoreAll(isLive: { _ in true }, commands: { [actor] _ in actor.commands }, actions: stores.actions)
        #expect(performed.count == 1)
        await actor.shutdown()
    }

    @Test func restoreSendsOneUnzoomAndAnExactRestoreEndsQuietly() async throws {
        await start()
        phoneSizes.restoreCheckTimeout = .seconds(30)
        try await resized()
        await model(2, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        #expect(phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions))
        #expect(!phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions))
        phoneSizes.restoreAll(isLive: { _ in true }, commands: { [actor] _ in actor.commands }, actions: stores.actions)
        #expect(performed.dropFirst() == ["perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))"])
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)

        await reply(2)
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)
        await model(3, pane1: muxPane(1, cols: 100, rows: 40, active: true))
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure == nil)
        await actor.shutdown()
    }

    @Test func aRestoreToAnotherSizeIsReported() async throws {
        await start()
        phoneSizes.restoreCheckTimeout = .seconds(30)
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        await reply(2)
        await model(3, pane1: muxPane(1, cols: 98, rows: 40, active: true))
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure?.action == .restorePaneSize(tabID: 10, pane: 1))
        #expect(stores.actions.latestFailure?.message == "The desktop size was not restored exactly: now 98×40, was 100×40.")
        await actor.shutdown()
    }

    @Test func aRestoreToAnotherSizeIsReportedWhenItsModelComesInTheReplysBatch() async throws {
        await start()
        phoneSizes.restoreCheckTimeout = .seconds(30)
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        // The core publishes the unzoom's fresh list before the result; both arrive in one batch.
        stores.apply(host: Fixture.host, changes: [
            .model(generation: 3, workspaces: workspaces(pane1: muxPane(1, cols: 98, rows: 40, active: true))),
            .actionResult(ActionResult(id: 2, ok: true, message: nil, paneID: nil, tabID: nil, windowID: nil), date: Date()),
        ])
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure?.action == .restorePaneSize(tabID: 10, pane: 1))
        #expect(stores.actions.latestFailure?.message == "The desktop size was not restored exactly: now 98×40, was 100×40.")
        await actor.shutdown()
    }

    @Test(.timeLimit(.minutes(1))) func aRestoreNoModelConfirmsIsReported() async throws {
        await start()
        phoneSizes.restoreCheckTimeout = .milliseconds(100)
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        await reply(2)
        try await Task.sleep(for: .milliseconds(400))
        #expect(phoneSizes.record(for: ref(1)) == nil)
        #expect(stores.actions.latestFailure?.message
            == "The desktop size could not be confirmed: no update came from the host. It was 100×40.")
        await actor.shutdown()
    }

    @Test func aFailedRestoreOffersTheRestoreAgain() async throws {
        await start()
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        await reply(2, ok: false, message: "pane 1 not found")
        #expect(phoneSizes.record(for: ref(1))?.state == .phoneSized)
        #expect(phoneSizes.record(for: ref(1))?.offersRestore == true)
        #expect(stores.actions.latestFailure?.message == "pane 1 not found")
        await actor.shutdown()
    }

    @Test(arguments: ["not connected", "session ended"])
    func aRestoreThatFailedForTheConnectionWaitsForTheHost(message: String) async throws {
        await start()
        try await resized()
        phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions)
        await reply(2, ok: false, message: message)
        let record = try #require(phoneSizes.record(for: ref(1)))
        #expect(record.state == .phoneSized)
        #expect(record.restoreWaitsForHost)
        #expect(!record.offersRestore)
        // The next model of the live host shows the pane still zoomed: the restore goes again.
        await model(2, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        #expect(Array(performed.dropFirst()) == Array(repeating: "perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))", count: 2))
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)
        await actor.shutdown()
    }

    @Test func aRestoreAskedWhileTheResizeIsInFlightIsSentAfterItsReply() async throws {
        await start()
        let action = try #require(ActionPlanner.resizeToPhone(ref(1), in: tab(), fitting: TerminalSize(cols: 60, rows: 30)))
        let id = try #require(phoneSizes.resize(ref(1), in: tab(), action: action, on: actor.commands, actions: stores.actions))
        #expect(phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions))
        #expect(performed.count == 1)
        await reply(id)
        #expect(performed.dropFirst() == ["perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))"])
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)
        await actor.shutdown()
    }

    @Test func aRestoreForAHostThatIsNotLiveWaitsForAModelOfTheLiveHost() async throws {
        await start()
        #expect(!phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions))
        try await resized()
        await state(.connecting(attempt: 1, via: "devhost"))
        phoneSizes.restoreAll(isLive: stores.hosts.isLive, commands: { [actor] _ in actor.commands }, actions: stores.actions)
        #expect(performed.count == 1)
        #expect(phoneSizes.record(for: ref(1))?.state == .phoneSized)
        #expect(phoneSizes.record(for: ref(1))?.restoreWaitsForHost == true)
        #expect(phoneSizes.record(for: ref(1))?.offersRestore == false)
        // Live again: the model from before the drop is no answer; the reconnect's first model is.
        await state(Self.live)
        #expect(performed.count == 1)
        await model(2, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        await model(3, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        #expect(performed.dropFirst() == ["perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))"])
        #expect(phoneSizes.record(for: ref(1))?.state == .restoring)
        await actor.shutdown()
    }

    @Test func aWaitingRestoreGoesOutWhenTheHostIsLiveAfterTheReconnectsFirstModel() async throws {
        await start()
        try await resized()
        await state(.connecting(attempt: 1, via: "devhost"))
        phoneSizes.restoreWhenLive(ref(1), commands: { [actor] _ in actor.commands })
        // The reconnect's first model comes in a batch before the live state.
        await model(2, pane1: muxPane(1, cols: 60, rows: 30, active: true, zoomed: true))
        #expect(performed.count == 1)
        await state(Self.live)
        #expect(performed.dropFirst() == ["perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))"])
        await actor.shutdown()
    }

    @Test func aRestoreAskedWhileTheResizeIsInFlightWaitsWhenItsReplyComesWhileNotLive() async throws {
        await start()
        let action = try #require(ActionPlanner.resizeToPhone(ref(1), in: tab(), fitting: TerminalSize(cols: 60, rows: 30)))
        let id = try #require(phoneSizes.resize(ref(1), in: tab(), action: action, on: actor.commands, actions: stores.actions))
        #expect(phoneSizes.restore(ref(1), on: actor.commands, actions: stores.actions))
        await state(.connecting(attempt: 1, via: "devhost"))
        await reply(id, ok: false, message: "session ended (pane 1 stays zoomed; restoring its size unzooms it)")
        #expect(performed.count == 1)
        #expect(phoneSizes.record(for: ref(1))?.state == .zoomedOnly)
        #expect(phoneSizes.record(for: ref(1))?.restoreWaitsForHost == true)
        await state(Self.live)
        await model(2, pane1: muxPane(1, cols: 200, rows: 40, active: true, zoomed: true))
        #expect(performed.dropFirst() == ["perform \(PaneAction.restorePaneSize(tabID: 10, pane: 1))"])
        await actor.shutdown()
    }
}
