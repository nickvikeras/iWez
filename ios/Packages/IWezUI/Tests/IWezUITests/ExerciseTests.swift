import Foundation
import IWezInput
import IWezModel
import IWezRender
import Synchronization
import Testing
@testable import IWezUI

/// A mux as the exercise sees it: input only under an arm or a one-shot, and every action applied
/// to its model and answered. Records each input and action call as the PDUs it would send, and
/// each action.
private final class ExerciseMuxCore: HostCore {
    struct State {
        var armedPanes: Set<UInt64> = []
        var calls: [String] = []
        var pdus: [ExercisePDU] = []
        /// Every action performed, in order.
        var actions: [PaneAction] = []
        /// When each of `actions` was performed.
        var actionTimes: [ContinuousClock.Instant] = []
        /// The panes of each zoomed tab as they were before the zoom, which the unzoom gives back.
        var panesBeforeZoom: [UInt64: [MuxPane]] = [:]
        /// Zooms on resize to phone but never shows the resize: the zoomed pane keeps the tab's size.
        var ignoresResize = false
        /// How many of the next restores get their reply only `restoreReplyDelay` after their
        /// model (the unzoom shows at once).
        var lateRestoreReplies = 0
        var restoreReplyDelay: Duration = .zero
        /// The input items behind `pdus`' input messages, in order.
        var items: [InputItem] = []
        /// A paste the core refuses, as a core does when the message cannot go out.
        var refusedPaste: String?
        var workspaces: [MuxWorkspace]
        var generation: UInt64 = 1
        var nextActionID: UInt64 = 0
        var nextPane: UInt64 = 100
        var nextTab: UInt64 = 50
        var nextWindow: UInt64 = 20
    }

    let sink: HostEventSink
    let state: Mutex<State>

    init(sink: HostEventSink, workspaces: [MuxWorkspace]) {
        self.sink = sink
        state = Mutex(State(workspaces: workspaces))
    }

    /// Every arm, disarm, send, one-shot and action call, in order.
    var calls: [String] { state.withLock { $0.calls } }
    var pdus: [ExercisePDU] { state.withLock { $0.pdus } }
    var actions: [PaneAction] { state.withLock { $0.actions } }
    var items: [InputItem] { state.withLock { $0.items } }

    func connect() {}
    func resume() {}
    func networkChanged() {}
    func disconnect() { sink.yield(.state(.closed)) }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle { Subscription() }
    func markSeen(pane: UInt64) {}
    func requestImage(pane: UInt64, id: UInt64) {}

    func armInput(pane: UInt64, reason: String) {
        state.withLock {
            $0.calls.append("arm \(pane)")
            $0.armedPanes.insert(pane)
        }
    }

    func disarmInput(pane: UInt64, reason: String) {
        state.withLock {
            $0.calls.append("disarm \(pane)")
            $0.armedPanes.remove(pane)
        }
    }

    func disarmAllInput(reason: String) {
        state.withLock {
            $0.calls.append("disarm all")
            $0.armedPanes.removeAll()
        }
    }

    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome { .failed(message: "test") }
    func listPlaces(program: String) async -> PlacesOutcome { .failed(message: "test") }

    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle { NoLoopbackForward() }

    func send(_ item: InputItem, pane: UInt64) -> Bool {
        state.withLock {
            $0.calls.append("send \(pane)")
            guard $0.armedPanes.contains(pane), !Self.refuses([item], in: $0) else { return false }
            $0.pdus.append(ExercisePDU(item))
            $0.items.append(item)
            return true
        }
    }

    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool {
        state.withLock {
            $0.calls.append("sendOnce \(pane)")
            guard !Self.refuses(items, in: $0) else { return false }
            $0.pdus += items.map(ExercisePDU.init)
            $0.items += items
            return true
        }
    }

    private static func refuses(_ items: [InputItem], in state: State) -> Bool {
        guard let refused = state.refusedPaste else { return false }
        return items.contains(.paste(refused))
    }

    func perform(_ action: PaneAction) -> UInt64 {
        let (result, generation, workspaces, replyDelay) = state.withLock { state in
            state.calls.append("perform")
            state.pdus += ExercisePDU.pdus(for: action)
            state.actions.append(action)
            state.actionTimes.append(.now)
            state.nextActionID += 1
            let result = Self.apply(action, id: state.nextActionID, to: &state)
            state.generation += 1
            var replyDelay: Duration?
            if case .restorePaneSize = action, state.lateRestoreReplies > 0 {
                state.lateRestoreReplies -= 1
                replyDelay = state.restoreReplyDelay
            }
            return (result, state.generation, state.workspaces, replyDelay)
        }
        sink.yield(.model(generation: generation, workspaces: workspaces))
        if let replyDelay {
            let sink = sink
            Task {
                try? await Task.sleep(for: replyDelay)
                sink.yield(.actionResult(result))
            }
        } else {
            sink.yield(.actionResult(result))
        }
        return result.id
    }

    /// The desktop gives the exercise tab (10) these panes, a divider drag say, as the mux's next
    /// pane list shows.
    func setExerciseTabPanes(_ panes: [MuxPane]) {
        let (generation, workspaces) = state.withLock { state in
            for w in state.workspaces.indices {
                for t in state.workspaces[w].tabs.indices where state.workspaces[w].tabs[t].tabID == 10 {
                    state.workspaces[w].tabs[t].panes = panes
                }
            }
            state.generation += 1
            return (state.generation, state.workspaces)
        }
        sink.yield(.model(generation: generation, workspaces: workspaces))
    }

    private static func apply(_ action: PaneAction, id: UInt64, to state: inout State) -> ActionResult {
        var result = ActionResult(id: id, ok: true, message: nil, paneID: nil, tabID: nil, windowID: nil)
        switch action {
        case let .spawnTab(windowID, workspace, _, _, _):
            let pane = next(&state.nextPane)
            let tab = next(&state.nextTab)
            guard let index = state.workspaces.firstIndex(where: { $0.name == workspace }) else {
                result.ok = false
                return result
            }
            state.workspaces[index].tabs.append(MuxTab(tabID: tab, windowID: windowID, title: "", panes: [muxPane(pane)]))
            (result.paneID, result.tabID, result.windowID) = (pane, tab, windowID)
        case let .spawnWorkspace(workspace, _, _, _):
            let (pane, tab, window) = (next(&state.nextPane), next(&state.nextTab), next(&state.nextWindow))
            state.workspaces.append(MuxWorkspace(
                name: workspace, tabs: [MuxTab(tabID: tab, windowID: window, title: "", panes: [muxPane(pane)])]))
            (result.paneID, result.tabID, result.windowID) = (pane, tab, window)
        case let .split(target, direction):
            let pane = next(&state.nextPane)
            for w in state.workspaces.indices {
                for t in state.workspaces[w].tabs.indices where state.workspaces[w].tabs[t].panes.contains(where: { $0.paneID == target }) {
                    let offset = UInt16(state.workspaces[w].tabs[t].panes.count * 10)
                    let added = direction == .right ? muxPane(pane, left: offset) : muxPane(pane, top: offset)
                    state.workspaces[w].tabs[t].panes.append(added)
                    let tab = state.workspaces[w].tabs[t]
                    (result.paneID, result.tabID, result.windowID) = (pane, tab.tabID, tab.windowID)
                }
            }
        case let .killPane(pane):
            for w in state.workspaces.indices {
                for t in state.workspaces[w].tabs.indices {
                    state.workspaces[w].tabs[t].panes.removeAll { $0.paneID == pane }
                }
                state.workspaces[w].tabs.removeAll { $0.panes.isEmpty }
            }
            state.workspaces.removeAll { $0.tabs.isEmpty }
        case let .renameTab(tabID, title):
            for w in state.workspaces.indices {
                for t in state.workspaces[w].tabs.indices where state.workspaces[w].tabs[t].tabID == tabID {
                    state.workspaces[w].tabs[t].title = title
                }
            }
        case let .renameWorkspace(old, new):
            for w in state.workspaces.indices where state.workspaces[w].name == old {
                state.workspaces[w].name = new
            }
        case let .resizeToPhone(tabID, pane, cols, rows):
            // The zoom (the pane takes the tab's size), then the zoomed pane's resize (§10.6).
            for w in state.workspaces.indices {
                for t in state.workspaces[w].tabs.indices where state.workspaces[w].tabs[t].tabID == tabID {
                    guard let p = state.workspaces[w].tabs[t].panes.firstIndex(where: { $0.paneID == pane }) else { continue }
                    let panes = state.workspaces[w].tabs[t].panes
                    state.panesBeforeZoom[tabID] = panes
                    state.workspaces[w].tabs[t].panes[p].isZoomed = true
                    state.workspaces[w].tabs[t].panes[p].cols = panes.map { $0.left + $0.cols }.max() ?? cols
                    state.workspaces[w].tabs[t].panes[p].rows = panes.map { $0.top + $0.rows }.max() ?? rows
                    guard !state.ignoresResize else { continue }
                    state.workspaces[w].tabs[t].panes[p].cols = cols
                    state.workspaces[w].tabs[t].panes[p].rows = rows
                }
            }
        case let .restorePaneSize(tabID, pane):
            // The mux unzooms only the tab's zoomed pane, which gives every pane its size back.
            for w in state.workspaces.indices {
                for t in state.workspaces[w].tabs.indices where state.workspaces[w].tabs[t].tabID == tabID {
                    guard state.workspaces[w].tabs[t].panes.contains(where: { $0.paneID == pane && $0.isZoomed }),
                          let before = state.panesBeforeZoom.removeValue(forKey: tabID)
                    else { continue }
                    state.workspaces[w].tabs[t].panes = before
                }
            }
        case .showOnDesktop:
            break
        }
        return result
    }

    private static func next(_ counter: inout UInt64) -> UInt64 {
        counter += 1
        return counter
    }

    final class Subscription: PaneSubscriptionHandle {
        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) {}
        func cancel() {}
    }
}

private func muxPane(_ id: UInt64, left: UInt16 = 0, top: UInt16 = 0) -> MuxPane {
    MuxPane(
        paneID: id, title: "pane \(id)", cwd: "file://host/home/alice/src", cols: 80, rows: 24, left: left, top: top,
        isActive: left == 0 && top == 0, isZoomed: false)
}

private final class ExerciseMuxFactory: HostCoreFactory {
    private let made = Mutex<ExerciseMuxCore?>(nil)
    /// The panes of the host's tab 10, the launch pane's tab.
    private let tabPanes: [MuxPane]

    init(tabPanes: [MuxPane]) {
        self.tabPanes = tabPanes
    }

    var core: ExerciseMuxCore? { made.withLock { $0 } }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = ExerciseMuxCore(sink: events, workspaces: [
            MuxWorkspace(name: "w", tabs: [MuxTab(tabID: 10, windowID: 1, title: "", panes: tabPanes)]),
        ])
        made.withLock { $0 = core }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        .failed(stage: "test", reason: "not connected")
    }
}

/// A pane's rows as the copy sheet reads them: the live viewport (the last `viewportRows` of
/// `lineCount` one-line rows), and older rows once asked for, as `GetLines` answers arrive.
@MainActor
private final class FakeCopyPane {
    private let lines: [String]
    private let viewportRows: Int
    private(set) var store = PaneRowStore()
    private(set) var fetches = 0

    init(lineCount: Int, viewportRows: Int) {
        lines = (0..<lineCount).map { "k\($0)" }
        self.viewportRows = viewportRows
        store.apply(frame(flags: PaneFrame.frameFull, rows: top..<Int64(lineCount)))
    }

    private var top: Int64 { Int64(lines.count - viewportRows) }

    func fetch(beforeRow: Int64, count: UInt16) {
        fetches += 1
        store.apply(frame(flags: PaneFrame.frameScrollback, rows: max(0, beforeRow - Int64(count))..<beforeRow))
    }

    private func frame(flags: UInt8, rows: Range<Int64>) -> PaneFrame {
        PaneFrame(
            pane: 1, seq: 1, flags: flags, cols: 10, rows: UInt16(viewportRows), top: top, cursorX: 0,
            cursorRow: top, cursorVisible: true, cursorShape: 0, modeBits: 0, layoutEpoch: 1,
            scrollbackTop: 0, inputSerial: 0, invalidations: [],
            rowsData: rows.map { PaneFrame.Row(row: $0, bits: 0, text: lines[Int($0)], runs: []) })
    }
}

/// The terminal screen's calls, made on the input controller the way its views make them.
@MainActor
private final class FakeExerciseScreen: ExerciseScreen {
    let input: TerminalInputController
    private(set) var pane: PaneRef
    private let mappings: [KeyMapping]
    /// Runs when the copy sheet puts text on the pasteboard.
    var onCopy: @MainActor () -> Void = {}
    /// What the copy sheet put on the pasteboard, in order.
    private(set) var pasteboard: [String] = []
    private(set) var focusRequests = 0
    let copyPane = FakeCopyPane(lineCount: 250, viewportRows: 40)
    private(set) lazy var copySheet = CopySheetModel(
        store: { [copyPane] in copyPane.store }, rowsOnScreen: { nil },
        fetchScrollback: { [copyPane] in copyPane.fetch(beforeRow: $0, count: $1) },
        writePasteboard: { [weak self] text in
            self?.pasteboard.append(text)
            self?.onCopy()
        })
    /// The cells the pane view shows at 1:1: taller than the exercise tab, so the phone size is
    /// clamped to the tab's rows (`ActionPlanner.phoneSize`). Nil: not laid out yet.
    var fit: TerminalSize? = TerminalSize(cols: 50, rows: 40)
    /// Runs on each read of `phoneFitSize`, before `fit` is read.
    var onPhoneFitRead: @MainActor () -> Void = {}
    var phoneFitSize: TerminalSize? {
        onPhoneFitRead()
        return fit
    }
    /// What the screen's `onChange(of: session.current)` calls with the pane it left and the one it
    /// shows (`ActionController.leftPane`).
    var onLeave: @MainActor (PaneRef, PaneRef) -> Void = { _, _ in }

    init(pane: PaneRef, input: TerminalInputController, mappings: [KeyMapping]) {
        self.pane = pane
        self.input = input
        self.mappings = mappings
        input.keyMappings = mappings
        input.setSceneForeground(true)
        input.show(pane: pane)
    }

    var id: ObjectIdentifier { ObjectIdentifier(self) }
    var hasFrame: Bool { true }

    func go(to pane: PaneRef) {
        guard pane != self.pane else { return }
        let previous = self.pane
        self.pane = pane
        input.show(pane: pane)
        onLeave(previous, pane)
    }

    func focusTerminal() {
        focusRequests += 1
        input.setTerminalFocused(true)
        input.setKeyboardFrameHeight(346)
    }

    func unfocusTerminal() {
        input.setTerminalFocused(false)
        input.setKeyboardFrameHeight(0)
    }

    func insertText(_ text: String) {
        input.input(KeyMapping.resolve(SoftKeyboardMapper.items(forInsertText: text, modifiers: []), with: mappings))
    }

    func deleteBackward() {
        input.input(KeyMapping.resolve(SoftKeyboardMapper.itemsForDeleteBackward(modifiers: []), with: mappings))
    }

    /// As on a device, a press also makes the screen report a hardware keyboard from then on
    /// (`HardwareKeyboardMonitor.keyPressed()`).
    func press(_ key: HardwareKeyPress) -> Bool {
        guard case let .send(items) = HardwareKeyMapper.map(key, mappings: mappings) else { return false }
        input.setHardwareKeyboardAttached(true)
        input.hardwareKeyPressed()
        input.input(items)
        return true
    }

    func hardwareKeyWillSend() {
        input.hardwareKeyPressed()
    }

    func paste(_ text: String) {
        input.paste(text)
    }

    func setCopySheetShown(_ shown: Bool) {
        if !shown { copySheet.sheetClosed() }
    }
}

@MainActor
private final class ExerciseLog {
    var lines: [String] = []
    /// Runs for each line as it is logged (a session script watching the log).
    var onLine: ((String) -> Void)?
}

@MainActor
private final class RecordBox {
    var record: HostRecord

    init(_ record: HostRecord) {
        self.record = record
    }
}

@MainActor
private final class ExerciseHarness {
    let stores = IWezStores()
    let factory: ExerciseMuxFactory
    let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!
    let records: RecordBox
    let log = ExerciseLog()
    let actor: HostActor
    let router = AppRouter()
    let controller: ActionController
    let runner: ExerciseRunner
    let screen: FakeExerciseScreen
    let documents = FileManager.default.temporaryDirectory.appending(path: "iwez-exercise-\(UUID().uuidString)")

    /// - Parameter tabPanes: the panes of the launch pane's tab (the launch pane is pane 1).
    init(
        socketPath: String, agentRunOptionsAllowed: Bool = true, keyMappings: [KeyMapping] = [],
        pauseTimeout: Duration? = nil, name: String = "m1", exercisePanes: [String: UInt64] = [:],
        tabPanes: [MuxPane] = [muxPane(1)], timing: ExerciseRunner.Timing = ExerciseHarness.timing
    ) async {
        factory = ExerciseMuxFactory(tabPanes: tabPanes)
        let record = HostRecord(id: host, alias: "throwaway", sshHost: "localhost", user: "alice", socketPath: socketPath)
        records = RecordBox(record)
        stores.sync(records: [record])
        let actor = HostActor(record: record, factory: factory, stores: stores)
        self.actor = actor
        let host = host
        let hostActor: @MainActor (UUID) -> HostActor? = { $0 == host ? actor : nil }
        let defaults = UserDefaults(suiteName: "iwez.exercise-tests.\(UUID().uuidString)")!
        let settings = InputSettings(defaults: defaults)
        settings.keyMappings = keyMappings
        let router = router
        controller = ActionController(
            stores: stores, hostActor: hostActor, prefix: { _ in nil }, open: { router.open(pane: $0) },
            spawnTimeout: .seconds(1))
        let log = log
        let records = records
        runner = ExerciseRunner(
            name: name, launchPane: 1, exercisePanes: exercisePanes,
            context: ExerciseContext(
                agentRunOptionsAllowed: agentRunOptionsAllowed, documentsDirectory: documents, pauseTimeout: pauseTimeout,
                log: { line in
                    log.lines.append(line)
                    log.onLine?(line)
                }),
            stores: stores, record: { _ in records.record }, hostActor: hostActor, inputSettings: settings,
            drafts: ComposerDrafts(defaults: defaults), router: router,
            timing: timing)
        await actor.start()
        factory.core!.sink.yield(.state(.live(weztermVersion: "test", codec: 45, via: "ssh", transport: "streamlocal", connectMs: 1)))
        factory.core!.sink.yield(.model(generation: 1, workspaces: factory.core!.state.withLock { $0.workspaces }))
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline, !(stores.hosts.isLive(host) && !stores.model.workspaces(host: host).isEmpty) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        screen = FakeExerciseScreen(
            pane: PaneRef(host: host, pane: 1), input: TerminalInputController(stores: stores, hostActor: hostActor),
            mappings: keyMappings)
        runner.screens.appeared(screen)
        runner.actions = controller
        let controller = controller
        screen.onLeave = { controller.leftPane($0, now: $1) }
    }

    var core: ExerciseMuxCore { factory.core! }

    nonisolated static let timing = ExerciseRunner.Timing(
        pause: .zero, settle: .milliseconds(10), stateTimeout: .seconds(3), actionTimeout: .seconds(3),
        launchTimeout: .seconds(3))

    func lines(prefix: String) -> [String] {
        log.lines.filter { $0.hasPrefix(prefix) }
    }
}

@MainActor
@Suite struct ExerciseRunnerTests {
    static let throwawaySocket = " /tmp/iwez-m1test/sock\n"

    @Test(arguments: [false, true])
    func aCompleteRunSendsExactlyTheExpectedPDUsInOrder(customUpKey: Bool) async throws {
        let mappings = customUpKey
            ? [KeyMapping(chord: KeyChord(key: .up), bytes: Data([0x1B, 0x4F, 0x41]), label: "up")] : []
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket, keyMappings: mappings)
        await h.runner.run()

        let expected = M1ExercisePlan.expectedPDUs(keyMappings: mappings)
        #expect(expected.pdus.first == .setClientID)
        #expect(expected.pdus.filter { $0 == .setClientID }.count == 1)
        #expect(expected.pdus.contains(.writeToPane) == customUpKey)
        // The core sends SetClientId itself with the first grant.
        #expect(h.core.pdus == expected.pdus.filter { $0 != .setClientID })
        #expect(h.lines(prefix: "exercise step=").count == M1ExerciseStep.allCases.count)
        #expect(h.lines(prefix: "exercise step=").allSatisfy { $0.contains(" ok=yes") })
        #expect(h.lines(prefix: "exercise pause state=").map { $0.split(separator: " ")[2] } == [
            "state=keyboard-up", "state=paste-confirm", "state=accessory-docked", "state=key-row", "state=composer",
            "state=copy-sheet", "state=actions-menu",
        ])
        #expect(h.log.lines.last == "exercise done ok=yes steps=19 failed=0")

        let expectedLine = try #require(h.lines(prefix: "exercise expected path=").first)
        let relative = try #require(expectedLine.split(separator: " ").dropFirst(2).first?.split(separator: "=").last)
        let file = try String(contentsOf: h.documents.appending(path: String(relative)), encoding: .utf8)
        #expect(file.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init) == expected.pdus.map(\.expectLine))
        #expect(file.contains("pdu=SetFocusedPane class=action session=side"))
    }

    /// A confirmed long paste that does not go out fails its step: the step reports the paste's
    /// delivery, not only that the question closed.
    @Test func aConfirmedPasteThatIsDroppedFailsItsStep() async throws {
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket)
        h.core.state.withLock { $0.refusedPaste = M1ExercisePlan.longPaste }
        await h.runner.run()
        let line = try #require(h.lines(prefix: "exercise step=paste-long-confirm ").first)
        #expect(line.contains(" ok=no "))
        #expect(line.hasSuffix(" asked=yes confirmed=no"))
        #expect(!h.core.items.contains(.paste(M1ExercisePlan.longPaste)))
    }

    /// The type-text step covers every §6.6 soft-keyboard row, in order: one-scalar characters as
    /// keys, a multi-scalar insert as one paste, `deleteBackward` as Backspace, `"\n"` as Enter.
    @Test func theTypeTextStepSendsEverySoftKeyboardRow() async throws {
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket)
        await h.runner.run()

        let typed = "echo m1-typed".unicodeScalars.map { InputItem.key(.character(String($0)), []) }
        let want = typed + [.paste(" m1-dictated "), .key(.backspace, []), .key(.enter, [])]
        #expect(Array(h.core.items.prefix(want.count)) == want)
        let line = try #require(h.lines(prefix: "exercise step=type-text ").first)
        #expect(line == "exercise step=type-text ok=yes pane=1 keys=14 pastes=1 deletes=1")
    }

    /// The copy step presses the sheet's own buttons: "Copy visible" copies the viewport, and
    /// "Copy last 200 lines" fetches the scrollback it lacks before it copies.
    @Test func theCopyStepCopiesThroughTheSheetAndFetchesScrollback() async throws {
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket)
        await h.runner.run()

        let line = try #require(h.lines(prefix: "exercise step=copy-sheet ").first)
        #expect(line == "exercise step=copy-sheet ok=yes pane=1 visible=40 last=200 wanted=200 requests=1 complete=yes")
        #expect(h.screen.copyPane.fetches == 1)
        #expect(h.screen.pasteboard == [
            (210..<250).map { "k\($0)" }.joined(separator: "\n"), (50..<250).map { "k\($0)" }.joined(separator: "\n"),
        ])
    }

    /// The docked-bar step fails while the app takes a hardware keyboard as attached: the bar is
    /// hidden then (§7.5), so its screenshot cannot show it.
    @Test func theDockedBarStepFailsWhileAHardwareKeyboardHidesTheBar() async throws {
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket)
        h.screen.input.setHardwareKeyboardAttached(true)
        await h.runner.run()

        let failed = h.lines(prefix: "exercise step=").filter { $0.contains(" ok=no ") }
        #expect(failed.count == 1)
        let line = try #require(failed.first)
        #expect(line.hasPrefix("exercise step=key-row-once "))
        #expect(line.contains(" docked=no hardware-keyboard=yes"))
    }

    @Test func aHostThatIsNotAThrowawayMuxGetsNoInputAndNoAction() async {
        let h = await ExerciseHarness(socketPath: "/run/user/1000/wezterm/sock")
        await h.runner.run()
        #expect(h.core.calls.isEmpty)
        #expect(h.screen.focusRequests == 0)
        #expect(h.log.lines == ["exercise refused reason=not-throwaway", "exercise done ok=no steps=0 failed=0"])
    }

    @Test func withAgentRunOptionsOffNothingIsSent() async {
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket, agentRunOptionsAllowed: false)
        await h.runner.run()
        #expect(h.core.calls.isEmpty)
        #expect(h.log.lines == ["exercise refused reason=agent-run-options-off", "exercise done ok=no steps=0 failed=0"])
    }

    @Test func aSocketThatStopsBeingAThrowawayMidRunGetsNoFurtherStep() async {
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket)
        let records = h.records
        h.screen.onCopy = { records.record.socketPath = "/run/user/1000/wezterm/sock" }
        await h.runner.run()
        #expect(!h.core.calls.contains("perform"))
        #expect(h.lines(prefix: "exercise step=").last?.hasPrefix("exercise step=copy-sheet ") == true)
        #expect(Array(h.log.lines.suffix(2)) == ["exercise refused reason=not-throwaway", "exercise done ok=no steps=9 failed=0"])
    }

    /// The session scripts' handshake: each pause waits for its `Documents/exercise-ack-<state>`
    /// (the context's timeout bounds the wait), an acknowledgement left from before the pause does
    /// not count, and every acknowledgement is consumed.
    @Test func aPauseEndsAtItsAcknowledgementOrAtTheTimeout() async throws {
        let timeoutMs = 2_000
        let h = await ExerciseHarness(socketPath: Self.throwawaySocket, pauseTimeout: .milliseconds(timeoutMs))
        let documents = h.documents
        let files = FileManager.default
        try files.createDirectory(at: documents, withIntermediateDirectories: true)
        // Left over from an earlier run; the script below never acknowledges keyboard-up.
        try Data().write(to: documents.appending(path: "exercise-ack-keyboard-up"))
        h.log.onLine = { line in
            guard line.hasPrefix("exercise pause state="), !line.contains("state=keyboard-up ") else { return }
            let state = line.split(separator: " ")[2].dropFirst("state=".count)
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                try? Data().write(to: documents.appending(path: "exercise-ack-\(state)"))
            }
        }
        await h.runner.run()

        #expect(h.log.lines.last == "exercise done ok=yes steps=19 failed=0")
        #expect(h.lines(prefix: "exercise pause state=").allSatisfy { $0.hasSuffix(" ms=\(timeoutMs)") })
        let acks = h.lines(prefix: "exercise pause-ack ")
        #expect(acks.map { $0.split(separator: " ")[2] } == [
            "state=keyboard-up", "state=paste-confirm", "state=accessory-docked", "state=key-row", "state=composer",
            "state=copy-sheet", "state=actions-menu",
        ])
        for line in acks {
            let fields = Dictionary(uniqueKeysWithValues: line.split(separator: " ").dropFirst(2).map {
                let pair = $0.split(separator: "=", maxSplits: 1)
                return (String(pair[0]), String(pair[1]))
            })
            let waited = try #require(fields["waited_ms"].flatMap { Int($0) })
            if fields["state"] == "keyboard-up" {
                #expect(fields["acked"] == "no")
                #expect(waited >= timeoutMs)
            } else {
                #expect(fields["acked"] == "yes")
                #expect(waited < timeoutMs)
            }
        }
        // Each pause-ack line directly follows its pause line.
        for (index, line) in h.log.lines.enumerated() where line.hasPrefix("exercise pause state=") {
            let state = line.split(separator: " ")[2]
            #expect(h.log.lines[index + 1].hasPrefix("exercise pause-ack \(state) "))
        }
        let left = try files.contentsOfDirectory(atPath: documents.path(percentEncoded: false))
        #expect(!left.contains { $0.hasPrefix("exercise-ack-") })
    }
}

@Suite struct ExerciseGateTests {
    @Test func onlySocketsInsideAThrowawayMuxDirectoryPass() {
        #expect(LaunchOptions.throwawayDirectory("/tmp/iwez-m0test/sock") != nil)
        #expect(LaunchOptions.throwawayDirectory("  /private/tmp/iwez-abc/sock\n") != nil)
        #expect(LaunchOptions.throwawayDirectory("/run/user/1000/wezterm/sock") == nil)
        #expect(LaunchOptions.throwawayDirectory("/tmp/iwez-") == nil)
        #expect(LaunchOptions.throwawayDirectory("/tmp/iwezz/sock") == nil)
        #expect(LaunchOptions.throwawayDirectory("/tmp/iwez-x/../../run/user/1000/wezterm/sock") == nil)
        #expect(LaunchOptions.throwawayDirectory("tmp/iwez-x/sock") == nil)
        #expect(LaunchOptions.throwawayDirectory("") == nil)
    }

    /// An m2 launch that names no text pane is refused before anything is sent.
    @MainActor @Test func anM2RunWithoutATextPaneIsRefused() async {
        let h = await ExerciseHarness(socketPath: ExerciseRunnerTests.throwawaySocket, name: "m2", exercisePanes: ["mouse": 9])
        await h.runner.run()
        #expect(h.core.calls.isEmpty)
        #expect(h.log.lines == ["exercise refused reason=no-text-pane", "exercise done ok=no steps=0 failed=0"])
    }
}

/// The M3 exercise (DESIGN §10.6) against a mux that zooms, resizes and unzooms the way a real one
/// does: the pane menu's offer, a cancelled and a confirmed resize, the restore on leaving the pane,
/// and a second resize restored through the header chip.
@MainActor
@Suite struct M3ExerciseTests {
    /// Pane 1, the launch pane, is its tab's active pane; pane 2, right of it, is the tab's other pane.
    private static let splitTab = [muxPane(1), muxPane(2, left: 81)]
    /// The contract's `--expect` lines, in order.
    static let expectedLines = [
        "pdu=SetClientId class=input",
        "pdu=SetPaneZoomed class=action zoomed=true",
        "pdu=Resize class=action",
        "pdu=SetPaneZoomed class=action zoomed=false",
        "pdu=SetPaneZoomed class=action zoomed=true",
        "pdu=Resize class=action",
        "pdu=SetPaneZoomed class=action zoomed=false",
    ]

    @Test func aCompleteRunResizesAndRestoresTwiceWithExactlyTheExpectedActions() async throws {
        let h = await ExerciseHarness(
            socketPath: ExerciseRunnerTests.throwawaySocket, name: "m3", exercisePanes: ["other": 2], tabPanes: Self.splitTab)
        await h.runner.run()

        // The phone size is the screen's fit (50×40) clamped to the tab's 161×24.
        let resize = PaneAction.resizeToPhone(tabID: 10, pane: 1, cols: 50, rows: 24)
        let restore = PaneAction.restorePaneSize(tabID: 10, pane: 1)
        #expect(h.core.actions == [resize, restore, resize, restore])
        // The core sends SetClientId itself with the first action.
        #expect(h.core.pdus == M3ExercisePlan.expectedPDUs().pdus.filter { $0 != .setClientID })
        #expect(h.log.lines.filter { !$0.hasPrefix("exercise pause-ack ") && !$0.hasPrefix("exercise expected ") } == [
            "exercise start name=m3 host=throwaway pane=1 other=2",
            "exercise step=offer ok=yes active=enabled other=disabled other_reason=not-active-pane",
            "exercise pause state=resize-ask ms=0",
            "exercise step=resize-cancel ok=yes asked=yes cancelled=yes sent=0",
            "exercise step=resize-confirm ok=yes tab=10 before=80x24 phone=50x24 result=ok zoomed=yes size=50x24 chip=yes",
            "exercise pause state=phone-sized ms=0",
            "exercise step=restore-leave ok=yes left=page restore=ok exact=yes size=80x24 zoomed=no record=no",
            "exercise step=restore-chip ok=yes resized=yes phone=50x24 restore=ok exact=yes size=80x24 zoomed=no record=no",
            "exercise pause state=restored ms=0",
            "exercise done ok=yes steps=5 failed=0",
        ])
        #expect(h.screen.pane == PaneRef(host: h.host, pane: 1))
        #expect(h.stores.phoneSizes.record(for: PaneRef(host: h.host, pane: 1)) == nil)
        // Each resize holds the phone size on the mux for the session scripts' samples.
        let times = h.core.state.withLock { $0.actionTimes }
        #expect(times.count == 4)
        if times.count == 4 {
            #expect(times[1] - times[0] >= M3ExercisePlan.phoneSizeHold)
            #expect(times[3] - times[2] >= M3ExercisePlan.phoneSizeHold)
        }

        // The expected list is written before the first step.
        let expectedLine = try #require(h.log.lines.dropFirst().first)
        #expect(expectedLine.hasSuffix(" pdus=7"))
        let relative = try #require(expectedLine.split(separator: " ").dropFirst(2).first?.split(separator: "=").last)
        let file = try String(contentsOf: h.documents.appending(path: String(relative)), encoding: .utf8)
        #expect(file.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init) == Self.expectedLines)
    }

    /// A resize the mux never shows fails its step, and the step restores the pane before the
    /// next one starts: no step leaves the pane zoomed at the phone size.
    @Test func aResizeTheModelNeverShowsFailsAndIsRestoredBeforeTheNextStep() async throws {
        let h = await ExerciseHarness(
            socketPath: ExerciseRunnerTests.throwawaySocket, name: "m3", exercisePanes: ["other": 2], tabPanes: Self.splitTab)
        h.core.state.withLock { $0.ignoresResize = true }
        let core = h.core
        var actionsWhenLogged: [String: [PaneAction]] = [:]
        h.log.onLine = { line in
            guard line.hasPrefix("exercise step=") else { return }
            actionsWhenLogged[String(line.split(separator: " ")[1])] = core.actions
        }
        await h.runner.run()

        let resize = PaneAction.resizeToPhone(tabID: 10, pane: 1, cols: 50, rows: 24)
        let restore = PaneAction.restorePaneSize(tabID: 10, pane: 1)
        #expect(actionsWhenLogged["step=resize-confirm"] == [resize, restore])
        let confirm = try #require(h.lines(prefix: "exercise step=resize-confirm ").first)
        // The zoomed model came before the reply, so the store still takes the pane as phone-sized.
        #expect(confirm == "exercise step=resize-confirm ok=no tab=10 before=80x24 phone=50x24 result=ok zoomed=yes"
            + " size=161x24 chip=yes cleanup_restore=ok")
        #expect(actionsWhenLogged["step=restore-chip"] == [resize, restore, resize, restore])
        #expect(h.lines(prefix: "exercise step=restore-chip ").first?.hasSuffix(" cleanup_restore=ok") == true)
        #expect(h.core.state.withLock { $0.workspaces.flatMap(\.tabs).flatMap(\.panes).allSatisfy { !$0.isZoomed } })
        #expect(h.stores.phoneSizes.record(for: PaneRef(host: h.host, pane: 1)) == nil)
        #expect(h.log.lines.last == "exercise done ok=no steps=5 failed=3")
    }

    /// The Cancel answers the question asked: one gone before it (the alert dismissed while held
    /// for the screenshot, as its binding does through `cancelResize`) fails the step.
    @Test func aQuestionGoneBeforeItsCancelFailsTheCancelStep() async {
        let h = await ExerciseHarness(
            socketPath: ExerciseRunnerTests.throwawaySocket, name: "m3", exercisePanes: ["other": 2], tabPanes: Self.splitTab)
        let controller = h.controller
        h.log.onLine = { line in
            if line.hasPrefix("exercise pause state=resize-ask ") { controller.cancelResize() }
        }
        await h.runner.run()

        #expect(h.lines(prefix: "exercise step=resize-cancel ")
            == ["exercise step=resize-cancel ok=no asked=yes cancelled=no sent=0 reason=question-gone"])
        #expect(h.log.lines.last == "exercise done ok=no steps=5 failed=1")
    }

    /// The chip's restore is checked against the size the store took at the confirm: the desktop
    /// narrowed the pane after the step read its size, before the question was answered.
    @Test func theChipRestoreIsCheckedAgainstTheSizeAtTheConfirm() async {
        let h = await ExerciseHarness(
            socketPath: ExerciseRunnerTests.throwawaySocket, name: "m3", exercisePanes: ["other": 2], tabPanes: Self.splitTab)
        let launch = PaneRef(host: h.host, pane: 1)
        var narrowed = muxPane(1)
        narrowed.cols = 70
        var widened = muxPane(2, left: 71)
        widened.cols = 90
        var dragged = false
        h.log.onLine = { line in
            guard line.hasPrefix("exercise step=restore-leave ") else { return }
            // The next step reads the pane's size, then waits for the fit: the drag comes in between.
            h.screen.fit = nil
            h.screen.onPhoneFitRead = {
                guard !dragged else { return }
                dragged = true
                h.core.setExerciseTabPanes([narrowed, widened])
                Task { @MainActor in
                    while h.stores.model.location(of: launch)?.pane.cols != 70 { try? await Task.sleep(for: .milliseconds(10)) }
                    h.screen.fit = TerminalSize(cols: 50, rows: 40)
                }
            }
        }
        await h.runner.run()

        #expect(dragged)
        #expect(h.lines(prefix: "exercise step=restore-chip ") == [
            "exercise step=restore-chip ok=yes resized=yes phone=50x24 restore=ok exact=yes size=70x24 zoomed=no record=no",
        ])
        #expect(h.log.lines.last == "exercise done ok=yes steps=5 failed=0")
    }

    /// A restore whose reply comes after its step stopped waiting is not sent again: the step's
    /// cleanup waits for the store to settle it and reports that outcome.
    @Test func aRestoreWhoseReplyIsLateIsAwaitedNotSentAgain() async {
        var timing = ExerciseHarness.timing
        timing.actionTimeout = .milliseconds(300)
        let h = await ExerciseHarness(
            socketPath: ExerciseRunnerTests.throwawaySocket, name: "m3", exercisePanes: ["other": 2], tabPanes: Self.splitTab,
            timing: timing)
        h.core.state.withLock {
            $0.lateRestoreReplies = 1
            $0.restoreReplyDelay = .seconds(1)
        }
        await h.runner.run()

        let resize = PaneAction.resizeToPhone(tabID: 10, pane: 1, cols: 50, rows: 24)
        let restore = PaneAction.restorePaneSize(tabID: 10, pane: 1)
        #expect(h.core.actions == [resize, restore, resize, restore])
        #expect(h.lines(prefix: "exercise step=restore-leave ") == [
            "exercise step=restore-leave ok=no left=page restore=no-reply exact=no size=80x24 zoomed=no record=yes"
                + " cleanup_restore=ok",
        ])
        #expect(h.lines(prefix: "exercise step=restore-chip ").first?.contains(" ok=yes ") == true)
        #expect(h.log.lines.last == "exercise done ok=no steps=5 failed=1")
    }

    /// An m3 launch that names no other pane is refused before anything is sent.
    @Test func anM3RunWithoutTheOtherPaneIsRefused() async {
        let h = await ExerciseHarness(
            socketPath: ExerciseRunnerTests.throwawaySocket, name: "m3", exercisePanes: ["text": 2], tabPanes: Self.splitTab)
        await h.runner.run()
        #expect(h.core.calls.isEmpty)
        #expect(h.log.lines == ["exercise refused reason=no-other-pane", "exercise done ok=no steps=0 failed=0"])
    }
}

@Suite struct M2ExercisePlanTests {
    private static func lines(_ pdus: [ExercisePDU]) -> [String] { pdus.map(\.expectLine) }

    /// With the default bar and no custom mappings: the saved command's paste and Enter, the
    /// swipe-up's `_`, the D-pad's swipe arrow plus the drag's counted arrows, the committed
    /// dictation phrase, the wheel step's notches, the uploaded image's path, and one paste per
    /// text the multi-window step's windows pasted; SetClientId first. Nothing else sends.
    @Test(arguments: [(2, 0), (3, 1), (5, 2)])
    func theExpectedListFollowsTheStepsThatSend(dragArrows: Int, windowPasteCount: Int) {
        let pastes = Array([M2ExercisePlan.windowHeldText, M2ExercisePlan.windowClaimText].prefix(windowPasteCount))
        let expected = M2ExercisePlan.expectedPDUs(
            keyMappings: [], accessoryBar: .default, dPadDragArrows: dragArrows, windowPastes: pastes)
        #expect(Self.lines(expected.pdus) == [
            "pdu=SetClientId class=input",
            "pdu=SendPaste class=input", "pdu=SendKeyDown class=input",
            "pdu=SendKeyDown class=input",
        ] + Array(repeating: "pdu=SendKeyDown class=input", count: 1 + dragArrows) + [
            "pdu=SendPaste class=input",
        ] + Array(repeating: "pdu=SendMouseEvent class=input", count: M2ExercisePlan.wheelNotches) + [
            "pdu=SendPaste class=input",
        ] + Array(repeating: "pdu=SendPaste class=input", count: windowPasteCount))
        #expect(M2ExercisePlan.savedCommandText == "m2-saved iwez end")
        #expect(M2ExercisePlan.swipeItems(bar: .default, keyMappings: []) == [.key(.character("_"), [])])
        #expect(M2ExercisePlan.dPadItems(keyMappings: [], dragArrows: dragArrows)
            == [.key(.right, [])] + Array(repeating: InputItem.key(.left, []), count: dragArrows))
        #expect(M2ExercisePlan.dictationItems(keyMappings: []) == [.paste(M2ExercisePlan.dictationPhrase)])
    }

    /// Wheel reports are counted from the mouse-echo lines: complete SGR `ESC [ < 64|65 ; x ; y M`
    /// sequences only; a truncated report, a button press report and other lines are not.
    @Test func wheelReportsAreCountedFromTheMouseEchoLines() {
        func lines(_ text: String) -> [String] { text.utf8.map { String(format: "k%02x x", $0) } }
        let two = ["m2 mouse 1", "mouse ready"] + lines("\u{1B}[<64;75;30M\u{1B}[<65;1;1M")
        #expect(M2ExercisePlan.wheelEvents(in: two) == 2)
        #expect(M2ExercisePlan.wheelEvents(in: lines("\u{1B}[<0;75;30M\u{1B}[<64;75;30")) == 0)
        #expect(M2ExercisePlan.wheelEvents(in: ["mouse ready"]) == 0)
        #expect(M2ExercisePlan.echoedBytes(in: ["keys ready", "k1b ^[", "k41 A", "kzz x"]) == [0x1B, 0x41])
    }

    /// The drag's arrows are counted from the key-echo pane: ESC, `[` or `O`, then A…D. The
    /// bracketed paste markers' ESC lines and other bytes are not arrows.
    @Test func arrowsAreCountedFromTheKeyEchoLines() {
        let paste = ["k1b ^[", "k5b [", "k32 2", "k30 0", "k30 0", "k7e ~", "k6d m", "k1b ^[", "k5b [", "k32 2", "k30 0",
                     "k31 1", "k7e ~", "k0d ^M"]
        let lines = ["keys ready"] + paste + ["k5f _", "k1b ^[", "k5b [", "k43 C", "k1b ^[", "k4f O", "k44 D", "k78 x"]
        #expect(M2ExercisePlan.keyEchoArrows(in: lines) == 2)
        #expect(M2ExercisePlan.keyEchoArrows(in: ["keys ready"] + paste) == 0)
        #expect(M2ExercisePlan.keyEchoArrows(in: ["k1b ^[", "k5b ["]) == 0)
        #expect(M2ExercisePlan.keyEchoArrows(in: []) == 0)
    }

    /// A custom mapping of Left turns the drag's arrows into WriteToPane; a bar whose `-` has no
    /// alternate sends nothing for the swipe.
    @Test func theListFollowsTheKeyMappingsAndTheBar() {
        let left = KeyMapping(chord: KeyChord(key: .left), bytes: Data([0x1B, 0x4F, 0x44]), label: "left")
        var bar = AccessoryBarConfiguration.default
        bar.setAlternate(nil, for: M2ExercisePlan.swipeKey)
        let expected = M2ExercisePlan.expectedPDUs(
            keyMappings: [left], accessoryBar: bar, dPadDragArrows: 2, windowPastes: [])
        #expect(Self.lines(expected.pdus) == [
            "pdu=SetClientId class=input",
            "pdu=SendPaste class=input", "pdu=SendKeyDown class=input",
            "pdu=SendKeyDown class=input", "pdu=WriteToPane class=input", "pdu=WriteToPane class=input",
            "pdu=SendPaste class=input",
        ] + Array(repeating: "pdu=SendMouseEvent class=input", count: M2ExercisePlan.wheelNotches) + [
            "pdu=SendPaste class=input",
        ])
    }

    /// The swipe-up step's bar is the user's bar customized as Settings would (§7.5): `^C` among the
    /// fixed keys, `-` swiping up to `~`, so the step's swipe sends `~`; a bar without those keys
    /// gets them, and the user's other choices stay.
    @Test func theCustomizedBarMovesAKeyAndChangesAnAlternate() {
        let customized = M2ExercisePlan.customizedAccessoryBar(.default)
        #expect(customized.group(of: .controlC) == .fixed)
        #expect(AccessoryBarConfiguration.default.group(of: .controlC) == .scrollable)
        #expect(M2ExercisePlan.swipeItems(bar: customized, keyMappings: []) == [.key(.character("~"), [])])
        var sparse = AccessoryBarConfiguration(fixed: [AccessoryBarItem(.escape)], scrollable: [])
        sparse.add(.pageUp, to: .scrollable)
        let filled = M2ExercisePlan.customizedAccessoryBar(sparse)
        #expect(filled.group(of: .controlC) == .fixed)
        #expect(filled.group(of: .pageUp) == .scrollable)
        #expect(filled.fixed.first == AccessoryBarItem(.escape))
        #expect(M2ExercisePlan.swipeItems(bar: filled, keyMappings: []) == [.key(.character("~"), [])])
    }

    /// The overview step's scroll positions reach the bottom of the grid, so the last card of a
    /// one-column iPhone overview is made and drawn: half a viewport apart from the top (under the
    /// top inset), the last exactly at the bottom; content that fits needs only the top.
    @Test func theOverviewScrollPositionsReachTheLastCard() {
        #expect(M2ExercisePlan.scrollOffsets(contentHeight: 1_500, viewportHeight: 600, insetTop: 100, insetBottom: 34)
            == [-100, 200, 500, 800, 934])
        #expect(M2ExercisePlan.scrollOffsets(contentHeight: 1_000, viewportHeight: 400, insetTop: 0, insetBottom: 0)
            == [0, 200, 400, 600])
        #expect(M2ExercisePlan.scrollOffsets(contentHeight: 300, viewportHeight: 600, insetTop: 50, insetBottom: 0) == [-50])
        #expect(M2ExercisePlan.scrollOffsets(contentHeight: 300, viewportHeight: 0, insetTop: 0, insetBottom: 0) == [0])
    }

    #if os(macOS)
    /// The text pane the session scripts spawn prints exactly what the exercise looks for.
    @Test func theFixtureTextIsWhatThePlanLooksFor() throws {
        let result = try ScriptRun.run("scripts/m2-fixtures.sh", ["text"])
        #expect(result.status == 0)
        #expect(result.output.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
            == M2ExercisePlan.textLines)
        #expect(M2ExercisePlan.longLine.count > 300)
        #expect(!M2ExercisePlan.longLine.contains(" "))
    }
    #endif
}

// The scripts run through `Process`, which exists only on macOS (`swift test`); the package's
// iOS test build compiles these suites out.
#if os(macOS)
/// `scripts/m2-exercise-check.sh` on a synthetic run: the app's step order and a complete good
/// run pass, on iPad (`--device pad`) and on an iPhone (`--device phone`, which may skip the splits
/// and the second window and whose tab swipe pages); on iPad those skips fail, as does a tab swipe
/// that pages, and on an iPhone one that stays; the second window passes in either mode with that
/// mode's own fields; a sidebar the splits step had to hide itself, a failed or missing step, a
/// wrong pane order, an unacknowledged pause, extra keys, a wheel event while input was not armed,
/// a wrong wheel count and any action PDU fail.
@Suite struct M2ExerciseCheckScriptTests {
    static let keysPane = 6
    static let textPane = 11
    /// Window 3 (keys, a split tab of three, a mouse tab) and window 4 (the text pane) of workspace
    /// m2, in the mux's list order; tab-major order 6, 7, 8, 10, 9, 11.
    static let muxList = """
        [{"pane_id":1,"window_id":1,"tab_id":1,"workspace":"default","top_row":0,"left_col":0,"size":{"cols":149}},\
        {"pane_id":6,"window_id":3,"tab_id":5,"workspace":"m2","top_row":0,"left_col":0,"size":{"cols":149}},\
        {"pane_id":7,"window_id":3,"tab_id":6,"workspace":"m2","top_row":0,"left_col":0,"size":{"cols":74}},\
        {"pane_id":8,"window_id":3,"tab_id":6,"workspace":"m2","top_row":0,"left_col":75,"size":{"cols":74}},\
        {"pane_id":10,"window_id":3,"tab_id":6,"workspace":"m2","top_row":31,"left_col":75,"size":{"cols":74}},\
        {"pane_id":9,"window_id":3,"tab_id":7,"workspace":"m2","top_row":0,"left_col":0,"size":{"cols":149}},\
        {"pane_id":11,"window_id":4,"tab_id":8,"workspace":"m2","top_row":0,"left_col":0,"size":{"cols":80}}]
        """
    static let pauses = ["render", "selection-menu", "copy-sheet", "reader", "saved-commands", "accessory-docked",
                         "split-tab", "overview"]
    /// The pauses of the steps an iPhone skips.
    static let iPadPauses = ["splits", "second-window"]
    static let uploadedPath = "/private/tmp/iwez-m2dev/upload/iwez-paste-20260928-010203-ab12.png"
    static let details: [M2ExerciseStep: String] = [
        .renderMetal: "renderer=MetalAtlasRenderer layer=CAMetalLayer font_pt=12.000 cols=149 rows=61 redraws=2 frames=2"
            + " drawn=yes restored=yes",
        .selectWord: "selected=yes copied=yes pasteboard=yes input_unchanged=yes armed=11 first_responder=yes"
            + " soft_keyboard=yes docked=no disarmed=yes",
        .selectVisible: "word=yes long_line=yes copied=yes pasteboard=yes",
        .copySheetFromMenu: "sheet=yes visible=8 word=yes",
        .readerOpen: "opened=yes lines=5 long_line=1 wide_line=1 fragments=0",
        .savedCommand: "rows=1 prompted=name sheet=yes rendered=yes sent=yes",
        .accessorySwipeUp: "customized=yes moved=controlC moved_shown=yes key=hyphen alternate=tilde docked=yes armed=yes",
        .accessoryDPad: "swipe=right swipe_arrows=1 drag=left hold_ms=400 drag_arrows=2 tap_arrows=0 docked=yes disarmed=yes",
        .dictationMarkedText: "marked=yes caret_at_cursor=yes caret_dx=0.0 caret_dy=0.0 caret_one_cell=yes"
            + " caret_in_pane=yes committed=yes disarmed=yes",
        .paneCycle: "panes=6 visited=6,7,8,10,9,11 back=11,9,10,8,7,6 wrap=no end_next=stay end_previous=stay"
            + " split_tab=yes shortcut=cmd+opt+arrows",
        .wheel: "grabbed=yes notches=3 unarmed=yes unarmed_items=0 unarmed_scrolled=6 unarmed_events=0 armed=yes"
            + " armed_items=3 fixture_events=3 plain=6 plain_armed=yes plain_grabbed=no plain_items=0 disarmed=yes",
        .imagePaste: "directory=/tmp/iwez-m2dev/upload image_only=yes upload=ok path=\(uploadedPath) bytes=75"
            + " sha256=\(String(repeating: "0f", count: 32)) in_directory=yes reached=yes",
        .overview: "opened=yes panes=6 thumbnails=6 matched=6 blocks=yes subscribed_all=yes thumbnail_rate=yes"
            + " opened_pane=7 card_opened=yes",
        .splits: "splits=3 views=3 font_pt=8.695 sidebar_before=shown sidebar_ui_before=shown sidebar=auto sidebar_ui=hidden"
            + " docked=yes focus=7,8,10,7 rearmed=yes splits_kept=yes disarmed=yes",
        .multiWindowLock: concurrentWindows,
        .tabSwipe: "device=pad pannable=no off=stay on=stay on_expected=stay landed=- next_tab=9 next_pane=8 switch=off"
            + " back=yes",
        .pinchOverview: "start_pt=9.000 fit_pt=9.000 scale=0.300 below_fit=yes off_pt=3.000 off_zoomed=yes"
            + " off_overview=no restored=yes on_overview=yes on_zoom_kept=yes closed=yes switch=off",
        .focusGuards: "composer_field=yes composer_kept=yes palette_field=yes palette_kept=yes closed=yes"
            + " cover_unfocused=yes cover_refused=yes cover_copied=no lifted=yes disarmed=yes",
    ]
    /// The steps an iPhone (compact, single scene) skips.
    static let skippedDetails: [M2ExerciseStep: String] = [
        .splits: "skipped=yes reason=compact",
        .multiWindowLock: "skipped=yes reason=single-scene",
    ]
    /// An iPhone's tab swipe: with the switch on it pages to the next tab (§7.3), then back.
    static let phoneTabSwipe = "device=phone-portrait pannable=no off=stay on=page on_expected=page landed=9 next_tab=9"
        + " next_pane=8 switch=off back=yes"
    /// Both windows in front at once (Stage Manager, windowed apps): the lock moves by revocation.
    static let concurrentWindows = "mode=concurrent windows=2 second_shown=yes both_active=yes first_armed=yes"
        + " first_reached=yes second_active=- first_left=- first_released=- second_armed=yes revoked=yes"
        + " chip=another-window last_holds=yes last_reached=yes other_refused=yes returned=yes disarmed=yes closed=yes"
    /// The second window replaced the first on screen (iPadOS full-screen apps): the first gave
    /// the lock up when it left the foreground.
    static let sequentialWindows = "mode=sequential windows=2 second_shown=yes both_active=no first_armed=yes"
        + " first_reached=yes second_active=yes first_left=yes first_released=yes second_armed=yes revoked=- chip=-"
        + " last_holds=yes last_reached=yes other_refused=yes returned=yes disarmed=yes closed=yes"
    static let goodBytes = bytes(dragArrows: 2)
    /// The clients sample: the app's client, with no focused pane.
    static let iwezClient = #"[{"hostname":"iWez (iPad)","pid":1,"focused_pane_id":null}]"#
    /// Three wheel-up reports at the drag's cell.
    static let goodMouse = String(repeating: "\u{1B}[<64;75;30M", count: 3)

    /// What the keys pane receives in a good run whose D-pad drag sent `dragArrows` arrows; the
    /// two windows' pastes only where the multi-window step ran.
    static func bytes(dragArrows: Int, window: Bool = true) -> String {
        "\u{1B}[200~m2-saved iwez end\u{1B}[201~\r~\u{1B}[C" + String(repeating: "\u{1B}[D", count: dragArrows)
            + "\u{1B}[200~m2 dictated phrase\u{1B}[201~\u{1B}[200~\(uploadedPath)\u{1B}[201~"
            + (window ? "\u{1B}[200~m2-window-held\u{1B}[201~\u{1B}[200~m2-window-last\u{1B}[201~" : "")
    }

    /// A trace of the run: reads, then the expected non-read PDUs with `mouseEvents` wheel events,
    /// and `extra` lines at the end.
    static func trace(mouseEvents: Int = 3, extra: [String] = []) -> String {
        let names = ["SetClientId", "SendPaste", "SendKeyDown", "SendKeyDown", "SendKeyDown", "SendKeyDown", "SendKeyDown",
                     "SendPaste"] + Array(repeating: "SendMouseEvent", count: mouseEvents) + ["SendPaste", "SendPaste", "SendPaste"]
        let reads = ["GetCodecVersion class=read", "ListPanes class=read"].map { "pdu=\($0)" }
        let lines = reads + names.map { "pdu=\($0) class=input" } + extra
        return "# session start\n" + lines.enumerated().map { "\(1_000 + $0.offset) serial=\(100 + $0.offset) \($0.element)" }
            .joined(separator: "\n") + "\n"
    }

    /// The app log of a run with every step in `M2ExerciseStep` order; `skips` logs the splits and
    /// the second window skipped (no pauses for them), `phone` an iPhone's tab swipe, `replacing`
    /// swaps text in one step's details.
    static func log(
        steps: [M2ExerciseStep] = M2ExerciseStep.allCases, failing: M2ExerciseStep? = nil, unacked: String? = nil,
        visited: String? = nil, dragArrows: Int? = nil, skips: Bool = false, phone: Bool = false,
        replacing: (step: M2ExerciseStep, of: String, with: String)? = nil
    ) -> String {
        var lines = ["exercise start name=m2 host=m2dev pane=\(keysPane) text=\(textPane) mouse=9 split=7"]
        for pause in pauses + (skips ? [] : iPadPauses) {
            lines.append("exercise pause state=\(pause) ms=90000")
            lines.append("exercise pause-ack state=\(pause) waited_ms=800 acked=\(pause == unacked ? "no" : "yes")")
        }
        for step in steps {
            var detail = (skips ? skippedDetails[step] : nil) ?? (phone && step == .tabSwipe ? phoneTabSwipe : details[step]!)
            if step == .paneCycle, let visited {
                detail = detail.replacingOccurrences(of: "visited=6,7,8,10,9,11", with: "visited=\(visited)")
            }
            if step == .accessoryDPad, let dragArrows {
                detail = detail.replacingOccurrences(of: "drag_arrows=2", with: "drag_arrows=\(dragArrows)")
            }
            if let replacing, replacing.step == step {
                detail = detail.replacingOccurrences(of: replacing.of, with: replacing.with)
            }
            lines.append("exercise step=\(step.rawValue) ok=\(step == failing ? "no" : "yes") pane=\(keysPane) \(detail)")
        }
        lines.append("exercise done ok=\(failing == nil ? "yes" : "no") steps=\(steps.count) failed=\(failing == nil ? 0 : 1)")
        return lines.enumerated().map { "t_ms=\($0.offset) IWEZ \($0.element)" }.joined(separator: "\n") + "\n"
    }

    /// A byte-echo pane's text: its ready line, then one `k<hex>` line per byte.
    static func echoText(_ bytes: String, ready: String) -> String {
        ([ready] + bytes.utf8.map { String(format: "k%02x x", $0) }).joined(separator: "\n") + "\n"
    }

    /// Runs the check on files holding `log`, the mux list, the clients samples (`earlierClients`,
    /// then `clients` last), the keys and mouse panes' bytes and the trace, with `--window-mode
    /// windowMode` when given; the verdict lines by name.
    static func check(
        log: String, device: String = "pad", windowMode: String? = nil, bytes: String = goodBytes,
        clients: String = iwezClient, earlierClients: [String] = [], mouse: String = goodMouse, trace: String = trace()
    ) throws -> (status: Int32, verdicts: [String: String]) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "iwez-m2-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let samples = earlierClients.map { "sample 0 clients \($0)\n" }.joined()
        let files = [
            "app.log": log, "mux.txt": samples + "final 1 list \(muxList)\nfinal 1 clients \(clients)\n",
            "keys.txt": echoText(bytes, ready: "keys ready"),
            "mouse.txt": "m2 mouse 120\n" + echoText(mouse, ready: "mouse ready"), "trace.log": trace,
        ]
        for (name, text) in files { try Data(text.utf8).write(to: dir.appending(path: name)) }
        let path = { (name: String) in dir.appending(path: name).path(percentEncoded: false) }
        let result = try ScriptRun.run("scripts/m2-exercise-check.sh", [
            "--device", device, "--log", path("app.log"), "--mux", path("mux.txt"), "--keys-text", path("keys.txt"),
            "--mouse-text", path("mouse.txt"), "--trace", path("trace.log"),
            "--keys-pane", String(keysPane), "--text-pane", String(textPane),
        ] + (windowMode.map { ["--window-mode", $0] } ?? []))
        var verdicts: [String: String] = [:]
        for line in result.output.split(separator: "\n") {
            let words = line.split(separator: " ", maxSplits: 2)
            if words.count >= 2, words[0] == "PASS" || words[0] == "FAIL" { verdicts[String(words[1])] = String(words[0]) }
        }
        return (result.status, verdicts)
    }

    @Test func aCompleteRunInTheAppsStepOrderPasses() throws {
        let (status, verdicts) = try Self.check(log: Self.log())
        #expect(status == 0)
        #expect(verdicts["exercise/order"] == "PASS")
        #expect(verdicts["mux/pane-order"] == "PASS")
        #expect(verdicts["keys/bytes"] == "PASS")
        #expect(verdicts["mouse/bytes"] == "PASS")
        #expect(verdicts["trace/mouse-events"] == "PASS")
        #expect(verdicts["trace/no-actions"] == "PASS")
        #expect(verdicts.count == 4 + M2ExerciseStep.allCases.count + 8)
        #expect(!verdicts.values.contains("FAIL"))
    }

    /// A byte after the expected ones fails, a trailing line feed too (Perl's `$` would let one
    /// through).
    @Test func aTrailingLineFeedInTheKeysOrMousePaneFails() throws {
        let keys = try Self.check(log: Self.log(), bytes: Self.goodBytes + "\n")
        #expect(keys.status == 1)
        #expect(keys.verdicts["keys/bytes"] == "FAIL")
        let mouse = try Self.check(log: Self.log(), mouse: Self.goodMouse + "\n")
        #expect(mouse.status == 1)
        #expect(mouse.verdicts["mouse/bytes"] == "FAIL")
    }

    /// An iPhone skips the splits and the second window (no pauses and no window paste for them)
    /// and its tab swipe pages. A skip with another reason fails.
    @Test func aPhoneRunSkipsSplitsAndTheSecondWindowAndPages() throws {
        let phoneBytes = Self.bytes(dragArrows: 2, window: false)
        let phone = try Self.check(log: Self.log(skips: true, phone: true), device: "phone", bytes: phoneBytes)
        #expect(phone.status == 0)
        #expect(phone.verdicts["step/splits"] == "PASS")
        #expect(phone.verdicts["step/multi-window-lock"] == "PASS")
        #expect(phone.verdicts["step/tab-swipe"] == "PASS")
        let wrongReason = try Self.check(
            log: Self.log(skips: true, phone: true, replacing: (.splits, "reason=compact", "reason=no-split-pane")),
            device: "phone", bytes: phoneBytes)
        #expect(wrongReason.verdicts["step/splits"] == "FAIL")
    }

    /// On a regular-width, multi-scene iPad the splits and the second window must run: a skip
    /// fails, and still owes their pauses and the second window's paste.
    @Test func aPadRunThatSkipsSplitsOrTheSecondWindowFails() throws {
        let skipped = try Self.check(log: Self.log(skips: true), bytes: Self.bytes(dragArrows: 2, window: false))
        #expect(skipped.status == 1)
        #expect(skipped.verdicts["step/splits"] == "FAIL")
        #expect(skipped.verdicts["step/multi-window-lock"] == "FAIL")
        #expect(skipped.verdicts["exercise/pauses"] == "FAIL")
        #expect(skipped.verdicts["keys/bytes"] == "FAIL")
    }

    /// The tab swipe with its switch on pages on an iPhone and stays on iPad (§7.3), whatever the
    /// step itself expected: a phone run that stayed, a pad run that paged, and a phone run whose
    /// view read as a pad all fail.
    @Test func theTabSwipePagesOnlyOnAPhone() throws {
        let phoneBytes = Self.bytes(dragArrows: 2, window: false)
        let stayed = try Self.check(
            log: Self.log(skips: true, phone: true,
                          replacing: (.tabSwipe, "on=page on_expected=page landed=9", "on=stay on_expected=stay landed=-")),
            device: "phone", bytes: phoneBytes)
        #expect(stayed.status == 1)
        #expect(stayed.verdicts["step/tab-swipe"] == "FAIL")
        let paged = try Self.check(log: Self.log(replacing: (.tabSwipe, "on=stay on_expected=stay", "on=page on_expected=page")))
        #expect(paged.status == 1)
        #expect(paged.verdicts["step/tab-swipe"] == "FAIL")
        let readAsPad = try Self.check(log: Self.log(skips: true), device: "phone", bytes: phoneBytes)
        #expect(readAsPad.verdicts["step/tab-swipe"] == "FAIL")
    }

    /// A phone's tab swipe that paged but did not get the launch pane back on screen fails: the
    /// next step would start on another tab.
    @Test func aTabSwipeThatDoesNotComeBackFails() throws {
        let notBack = try Self.check(
            log: Self.log(skips: true, phone: true, replacing: (.tabSwipe, "back=yes", "back=no")),
            device: "phone", bytes: Self.bytes(dragArrows: 2, window: false))
        #expect(notBack.status == 1)
        #expect(notBack.verdicts["step/tab-swipe"] == "FAIL")
    }

    /// A phone's tab swipe proves a tab page only where the same tab has a next pane that is not
    /// the next tab's first (the split fixture's first pane): a swipe whose next pane is the next
    /// tab's first pane, or that logged none, cannot tell a tab page from a pane page and fails.
    @Test func aTabSwipeThatCannotTellATabPageFromAPanePageFails() throws {
        let phoneBytes = Self.bytes(dragArrows: 2, window: false)
        for next in ["next_pane=9", "next_pane=-"] {
            let ambiguous = try Self.check(
                log: Self.log(skips: true, phone: true, replacing: (.tabSwipe, "next_pane=8", next)),
                device: "phone", bytes: phoneBytes)
            #expect(ambiguous.status == 1, "\(next)")
            #expect(ambiguous.verdicts["step/tab-swipe"] == "FAIL", "\(next)")
        }
        let panePage = try Self.check(
            log: Self.log(skips: true, phone: true, replacing: (.tabSwipe, "landed=9", "landed=8")),
            device: "phone", bytes: phoneBytes)
        #expect(panePage.verdicts["step/tab-swipe"] == "FAIL")
    }

    /// Where the second window replaces the first (iPadOS full-screen apps) the lock is proven in
    /// sequence: that run passes on iPad with its own fields, and fails without any of them (the
    /// first window kept the pane, or did not leave the foreground).
    @Test func aSequentialSecondWindowPassesWithItsOwnFields() throws {
        let sequential = (M2ExerciseStep.multiWindowLock, Self.concurrentWindows, Self.sequentialWindows)
        let passed = try Self.check(log: Self.log(replacing: sequential))
        #expect(passed.status == 0)
        #expect(passed.verdicts["step/multi-window-lock"] == "PASS")
        for (field, broken) in [
            ("first_released=yes", "first_released=no"), ("first_left=yes", "first_left=no"),
            ("second_active=yes", "second_active=no"), ("both_active=no", "both_active=yes"),
        ] {
            let details = Self.sequentialWindows.replacingOccurrences(of: field, with: broken)
            let failed = try Self.check(log: Self.log(replacing: (.multiWindowLock, Self.concurrentWindows, details)))
            #expect(failed.verdicts["step/multi-window-lock"] == "FAIL", "\(broken)")
        }
    }

    /// A logged `mode=concurrent` owes the revocation fields: a concurrent run with the sequential
    /// run's fields, one whose first window's claim was not revoked, and a line with no mode or
    /// `mode=none` (no second window) fail.
    @Test func aConcurrentSecondWindowNeedsTheRevocationAndAModeIsRequired() throws {
        let sequentialFieldsAsConcurrent = Self.sequentialWindows.replacingOccurrences(of: "mode=sequential", with: "mode=concurrent")
        for details in [
            sequentialFieldsAsConcurrent,
            Self.concurrentWindows.replacingOccurrences(of: "revoked=yes", with: "revoked=no"),
            Self.concurrentWindows.replacingOccurrences(of: "mode=concurrent ", with: ""),
            Self.concurrentWindows.replacingOccurrences(of: "mode=concurrent", with: "mode=none"),
        ] {
            let failed = try Self.check(log: Self.log(replacing: (.multiWindowLock, Self.concurrentWindows, details)))
            #expect(failed.status == 1)
            #expect(failed.verdicts["step/multi-window-lock"] == "FAIL", "\(details)")
        }
    }

    /// A leg run where two windows can be in front at once (`--window-mode concurrent`, Stage
    /// Manager) must show the contention itself: a sequential run fails there and passes by default.
    @Test func aConcurrentWindowLegRequiresTheConcurrentMode() throws {
        let sequential = Self.log(replacing: (.multiWindowLock, Self.concurrentWindows, Self.sequentialWindows))
        let required = try Self.check(log: sequential, windowMode: "concurrent")
        #expect(required.status == 1)
        #expect(required.verdicts["step/multi-window-lock"] == "FAIL")
        #expect(try Self.check(log: sequential).verdicts["step/multi-window-lock"] == "PASS")
        let concurrent = try Self.check(log: Self.log(), windowMode: "concurrent")
        #expect(concurrent.status == 0)
        #expect(concurrent.verdicts["step/multi-window-lock"] == "PASS")
    }

    /// Both windows' pastes must reach the keys pane, the first window's before the second's.
    @Test func theKeysPaneMustHoldBothWindowsPastesInOrder() throws {
        let held = "\u{1B}[200~m2-window-held\u{1B}[201~"
        let last = "\u{1B}[200~m2-window-last\u{1B}[201~"
        let withoutHeld = Self.goodBytes.replacingOccurrences(of: held, with: "")
        #expect(try Self.check(log: Self.log(), bytes: withoutHeld).verdicts["keys/bytes"] == "FAIL")
        let swapped = Self.goodBytes.replacingOccurrences(of: held + last, with: last + held)
        #expect(try Self.check(log: Self.log(), bytes: swapped).verdicts["keys/bytes"] == "FAIL")
        let refused = Self.goodBytes + "\u{1B}[200~m2-window-first\u{1B}[201~"
        #expect(try Self.check(log: Self.log(), bytes: refused).verdicts["keys/bytes"] == "FAIL")
    }

    /// The splits step passes only when the app hid the sidebar for the splits itself (§7.7), seen
    /// on screen shown before and hidden after, and the splits are at 7 pt or larger: a sidebar the
    /// step had to hide, a split view found nowhere or still moving, a sidebar not on screen at the
    /// start, and a font below 7 pt or not logged fail.
    @Test func aSidebarTheSplitsStepHadToHideOrAnUnreadableSplitFails() throws {
        for (of, with) in [
            ("sidebar=auto", "sidebar=forced"), ("sidebar_ui=hidden", "sidebar_ui=none"),
            ("sidebar_ui=hidden", "sidebar_ui=moving"), ("sidebar_ui_before=shown", "sidebar_ui_before=none"),
            ("font_pt=8.695", "font_pt=6.500"), ("font_pt=8.695", "font_pt=-"),
        ] {
            let failed = try Self.check(log: Self.log(replacing: (.splits, of, with)))
            #expect(failed.status == 1, "\(with)")
            #expect(failed.verdicts["step/splits"] == "FAIL", "\(with)")
        }
    }

    /// The saved command must come from the sheet: exactly the seeded row listed, its form asking
    /// for `{name}`, the text rendered from the answer (§7.11).
    @Test func aSavedCommandNotPickedFromTheSheetFails() throws {
        for (of, with) in [
            ("rows=1", "rows=0"), ("rows=1", "rows=2"), ("prompted=name", "prompted=-"), ("rendered=yes", "rendered=no"),
        ] {
            let failed = try Self.check(log: Self.log(replacing: (.savedCommand, of, with)))
            #expect(failed.status == 1, "\(with)")
            #expect(failed.verdicts["step/saved-command"] == "FAIL", "\(with)")
        }
    }

    /// The swipe-up must run on the customized bar (§7.5): the default alternate `_` reaching the
    /// pane, a bar that did not take the customization, or a moved key not shown among the fixed
    /// ones fail.
    @Test func anUncustomizedAccessoryBarFails() throws {
        let defaultAlternate = Self.goodBytes.replacingOccurrences(of: "\r~", with: "\r_")
        #expect(try Self.check(log: Self.log(), bytes: defaultAlternate).verdicts["keys/bytes"] == "FAIL")
        for (of, with) in [
            ("alternate=tilde", "alternate=underscore"), ("customized=yes", "customized=no"),
            ("moved_shown=yes", "moved_shown=no"),
        ] {
            let failed = try Self.check(log: Self.log(replacing: (.accessorySwipeUp, of, with)))
            #expect(failed.verdicts["step/accessory-swipe-up"] == "FAIL", "\(with)")
        }
    }

    /// Dictation must sit at the cursor (§10.5): a caret away from the cursor's cell fails.
    @Test func aDictationCaretAwayFromTheCursorFails() throws {
        let failed = try Self.check(log: Self.log(replacing: (.dictationMarkedText, "caret_at_cursor=yes", "caret_at_cursor=no")))
        #expect(failed.status == 1)
        #expect(failed.verdicts["step/dictation-marked-text"] == "FAIL")
    }

    @Test func aFailedStepAMissingStepAndAnUnacknowledgedPauseFail() throws {
        let failed = try Self.check(log: Self.log(failing: .readerOpen))
        #expect(failed.status == 1)
        #expect(failed.verdicts["step/reader-open"] == "FAIL")
        #expect(failed.verdicts["exercise/done"] == "FAIL")

        let missing = try Self.check(log: Self.log(steps: M2ExerciseStep.allCases.filter { $0 != .accessoryDPad }))
        #expect(missing.verdicts["step/accessory-dpad"] == "FAIL")
        #expect(missing.verdicts["exercise/order"] == "FAIL")

        let noOverview = try Self.check(log: Self.log(steps: M2ExerciseStep.allCases.filter { $0 != .overview }))
        #expect(noOverview.status == 1)
        #expect(noOverview.verdicts["step/overview"] == "FAIL")

        let unacked = try Self.check(log: Self.log(unacked: "reader"))
        #expect(unacked.verdicts["exercise/pauses"] == "FAIL")
    }

    /// The pane order is the mux's own tab-major order both ways; any other order fails.
    @Test func aPaneOrderOtherThanTheMuxsTabMajorOrderFails() throws {
        let result = try Self.check(log: Self.log(visited: "6,7,8,9,10,11"))
        #expect(result.status == 1)
        #expect(result.verdicts["mux/pane-order"] == "FAIL")
    }

    /// The interim dictation text, or D-pad arrows other than the drag's logged count, reaching the
    /// pane fails; a run whose drag counted 3 arrows passes with exactly 3. The uploaded path must
    /// be the one the image-paste step logged.
    @Test func theKeysPaneMustHoldExactlyTheLoggedArrows() throws {
        let interim = Self.goodBytes.replacingOccurrences(
            of: "\u{1B}[200~m2 dictated", with: "\u{1B}[200~m2 dict\u{1B}[201~\u{1B}[200~m2 dictated")
        #expect(try Self.check(log: Self.log(), bytes: interim).verdicts["keys/bytes"] == "FAIL")
        #expect(try Self.check(log: Self.log(), bytes: Self.bytes(dragArrows: 3)).verdicts["keys/bytes"] == "FAIL")
        let three = try Self.check(log: Self.log(dragArrows: 3), bytes: Self.bytes(dragArrows: 3))
        #expect(three.status == 0)
        let one = try Self.check(log: Self.log(dragArrows: 1), bytes: Self.bytes(dragArrows: 1))
        #expect(one.verdicts["step/accessory-dpad"] == "FAIL")
        let otherPath = Self.goodBytes.replacingOccurrences(of: "ab12.png", with: "cd34.png")
        #expect(try Self.check(log: Self.log(), bytes: otherPath).verdicts["keys/bytes"] == "FAIL")
    }

    /// A wheel event while input was not armed fails, whether the step saw the pane view produce
    /// one or the trace holds one more SendMouseEvent than the notches.
    @Test func aWheelEventWhileUnarmedFails() throws {
        let unarmedItem = try Self.check(log: Self.log(replacing: (.wheel, "unarmed_items=0", "unarmed_items=1")))
        #expect(unarmedItem.status == 1)
        #expect(unarmedItem.verdicts["step/wheel"] == "FAIL")
        let extraEvent = try Self.check(log: Self.log(), trace: Self.trace(mouseEvents: 4))
        #expect(extraEvent.status == 1)
        #expect(extraEvent.verdicts["trace/mouse-events"] == "FAIL")
        let plain = try Self.check(log: Self.log(replacing: (.wheel, "plain_items=0", "plain_items=3")))
        #expect(plain.verdicts["step/wheel"] == "FAIL")
    }

    /// The fixture and the trace must show exactly the logged notches; the pane view's count must
    /// match them too.
    @Test func aWrongWheelCountFails() throws {
        let twoReports = try Self.check(log: Self.log(), mouse: String(repeating: "\u{1B}[<64;75;30M", count: 2))
        #expect(twoReports.status == 1)
        #expect(twoReports.verdicts["mouse/bytes"] == "FAIL")
        let twoEvents = try Self.check(log: Self.log(), trace: Self.trace(mouseEvents: 2))
        #expect(twoEvents.verdicts["trace/mouse-events"] == "FAIL")
        let twoItems = try Self.check(log: Self.log(replacing: (.wheel, "armed_items=3", "armed_items=2")))
        #expect(twoItems.verdicts["step/wheel"] == "FAIL")
        let keysInMouse = try Self.check(log: Self.log(), mouse: Self.goodMouse + "x")
        #expect(keysInMouse.verdicts["mouse/bytes"] == "FAIL")
    }

    /// Any action PDU fails, SetFocusedPane on its side session included: paging, the overview and
    /// split focus are local (§7.7).
    @Test func aSetFocusedPaneFails() throws {
        let focused = try Self.check(
            log: Self.log(), trace: Self.trace(extra: ["pdu=SetFocusedPane class=action session=side"]))
        #expect(focused.status == 1)
        #expect(focused.verdicts["trace/no-actions"] == "FAIL")
    }

    /// No iWez client at the end, an iWez client with a focused pane, or two iWez clients in any
    /// sample (the windows share one connection per host, §7.7) fails.
    @Test func clientsNeedTheAppOnceWithoutAFocusedPane() throws {
        #expect(try Self.check(log: Self.log(), clients: "[]").verdicts["mux/clients"] == "FAIL")
        let focused = #"[{"hostname":"iWez (iPad)","pid":1,"focused_pane_id":6}]"#
        #expect(try Self.check(log: Self.log(), clients: focused).verdicts["mux/clients"] == "FAIL")
        let two = #"[{"hostname":"iWez (iPad)","pid":1,"focused_pane_id":null},{"hostname":"iWez (iPad)","pid":2,"focused_pane_id":null}]"#
        #expect(try Self.check(log: Self.log(), earlierClients: [two]).verdicts["mux/clients"] == "FAIL")
        #expect(try Self.check(log: Self.log(), earlierClients: [Self.iwezClient, "[]"]).verdicts["mux/clients"] == "PASS")
    }
}
#endif

@Suite struct ExercisePanesOptionTests {
    @Test func rolesAndPaneIdsParseOnlyInAgentRuns() {
        let arguments = ["app", "-iwez.exercisePanes", "text=11,mouse=9,split=7"]
        #expect(LaunchOptions(arguments: arguments, agentRunOptionsAllowed: true).exercisePanes
            == ["text": 11, "mouse": 9, "split": 7])
        let release = LaunchOptions(arguments: arguments, agentRunOptionsAllowed: false)
        #expect(release.exercisePanes.isEmpty)
        #expect(release.problems.count == 1)
        for bad in ["text=11,text=12", "text=", "Text=1", "text=1,", "=1", "text"] {
            let options = LaunchOptions(arguments: ["app", "-iwez.exercisePanes", bad], agentRunOptionsAllowed: true)
            #expect(options.exercisePanes.isEmpty, "\(bad)")
            #expect(options.problems.count == 1, "\(bad)")
        }
    }

    /// The seeded host gets a throwaway upload directory only in agent runs, only with a seed, and
    /// only for a directory under /tmp/iwez- that cannot leave it; whatever the argument order.
    @Test func theSeedUploadDirectoryIsAThrowawayDirectoryOfTheSeededHost() {
        let seed = #"{"alias":"t","sshHost":"a","user":"u","socketPath":"/tmp/iwez-t/sock"}"#
        let upload = ["-iwez.seedUploadDir", "/tmp/iwez-t/upload"]
        for arguments in [["app", "-iwez.seedHost", seed] + upload, ["app"] + upload + ["-iwez.seedHost", seed]] {
            let options = LaunchOptions(arguments: arguments, agentRunOptionsAllowed: true)
            #expect(options.seedHost?.record.uploadDirectory == "/tmp/iwez-t/upload")
            #expect(options.problems.isEmpty)
        }
        let release = LaunchOptions(arguments: ["app", "-iwez.seedHost", seed] + upload, agentRunOptionsAllowed: false)
        #expect(release.seedHost?.record.uploadDirectory == nil)
        #expect(release.problems == ["-iwez.seedUploadDir: ignored in release builds"])
        let unseeded = LaunchOptions(arguments: ["app"] + upload, agentRunOptionsAllowed: true)
        #expect(unseeded.seedUploadDirectory == nil)
        #expect(unseeded.problems == ["-iwez.seedUploadDir: ignored without -iwez.seedHost"])
        for bad in ["/home/alice/uploads", "/tmp/iwez-", "/tmp/iwez-t/../../etc", "~/uploads", "/tmp/other"] {
            let options = LaunchOptions(arguments: ["app", "-iwez.seedHost", seed, "-iwez.seedUploadDir", bad],
                                        agentRunOptionsAllowed: true)
            #expect(options.seedHost?.record.uploadDirectory == nil, "\(bad)")
            #expect(options.problems.count == 1, "\(bad)")
        }
    }

    /// The seeded host gets a places program (§7.12) only in agent runs, only with a seed, and
    /// only one under /tmp/iwez- that cannot leave it: an agent run never runs a program of the
    /// user's on a host.
    @Test func theSeedPlacesProgramIsAThrowawayProgramOfTheSeededHost() {
        let seed = #"{"alias":"t","sshHost":"a","user":"u","socketPath":"/tmp/iwez-t/sock"}"#
        let places = ["-iwez.seedPlacesProgram", "/tmp/iwez-t/places"]
        let options = LaunchOptions(arguments: ["app", "-iwez.seedHost", seed] + places, agentRunOptionsAllowed: true)
        #expect(options.seedHost?.record.placesProgram == "/tmp/iwez-t/places")
        #expect(options.problems.isEmpty)
        let release = LaunchOptions(arguments: ["app", "-iwez.seedHost", seed] + places, agentRunOptionsAllowed: false)
        #expect(release.seedHost?.record.placesProgram == nil)
        #expect(release.problems == ["-iwez.seedPlacesProgram: ignored in release builds"])
        let unseeded = LaunchOptions(arguments: ["app"] + places, agentRunOptionsAllowed: true)
        #expect(unseeded.problems == ["-iwez.seedPlacesProgram: ignored without -iwez.seedHost"])
        for bad in ["/home/alice/bin/places", "/tmp/iwez-t/../../usr/bin/env", "~/bin/places"] {
            let options = LaunchOptions(arguments: ["app", "-iwez.seedHost", seed, "-iwez.seedPlacesProgram", bad],
                                        agentRunOptionsAllowed: true)
            #expect(options.seedHost?.record.placesProgram == nil, "\(bad)")
            #expect(options.problems.count == 1, "\(bad)")
        }
    }
}

#if os(macOS)
/// Runs a script of this repository with `/bin/bash`; its standard output and error together.
private enum ScriptRun {
    static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func run(_ script: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [repository.appending(path: script).path(percentEncoded: false)] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
#endif
