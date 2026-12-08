import Foundation
import IWezModel
import Synchronization
import Testing
@testable import IWezUI

/// A loopback forward that does nothing, for the test cores that never forward.
final class NoLoopbackForward: LoopbackForwardHandle {
    func stop() {}
}

/// Every call the controller makes into its forwards and sheets, in order.
private final class CallLog: Sendable {
    private let calls = Mutex<[String]>([])
    func append(_ call: String) { calls.withLock { $0.append(call) } }
    var all: [String] { calls.withLock { $0 } }
}

private final class FakeForward: LoopbackForwardHandle {
    let name: String
    let log: CallLog
    let events: @Sendable (LoopbackForwardEvent) -> Void

    init(name: String, log: CallLog, events: @escaping @Sendable (LoopbackForwardEvent) -> Void) {
        self.name = name
        self.log = log
        self.events = events
    }

    func stop() { log.append("stop forward \(name)") }
}

/// The forwards the controller started, by pane.
private final class Forwards: Sendable {
    private let started = Mutex<[UInt64: FakeForward]>([:])
    func add(_ forward: FakeForward, pane: UInt64) { started.withLock { $0[pane] = forward } }
    func forward(of pane: UInt64) -> FakeForward? { started.withLock { $0[pane] } }
}

@MainActor
private final class FakeSheet: BrowserLoginSession {
    let name: String
    let log: CallLog
    let onEnd: @MainActor () -> Void

    init(name: String, log: CallLog, onEnd: @escaping @MainActor () -> Void) {
        self.name = name
        self.log = log
        self.onEnd = onEnd
    }

    func cancel() { log.append("cancel sheet \(name)") }
}

@MainActor
@Suite struct BrowserLoginControllerTests {
    private let host = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let log = CallLog()
    private let forwards = Forwards()
    private let controller: BrowserLoginController
    private let ports: [UInt16] = [17846]

    init() {
        let log = log
        let forwards = forwards
        let now = now
        controller = BrowserLoginController(
            startForward: { pane, ports, events in
                let name = "\(pane.pane)"
                log.append("forward \(name) \(ports.map(String.init).joined(separator: ","))")
                let forward = FakeForward(name: name, log: log, events: events)
                forwards.add(forward, pane: pane.pane)
                return forward
            },
            log: { _ in },
            now: { now })
    }

    private func request(pane: UInt64, url: String = "https://login.example.com/authorize", ports: [UInt16], age: TimeInterval = 1) -> BrowserLoginStore.Request {
        BrowserLoginStore.Request(
            pane: PaneRef(host: host, pane: pane), url: url, callbackPorts: ports, date: now.addingTimeInterval(-age))
    }

    /// Shows `request`; returns its sheet (nil when none started) after recording the start.
    @discardableResult
    private func show(_ request: BrowserLoginStore.Request, sheetStarts: Bool = true) -> FakeSheet? {
        var sheet: FakeSheet?
        controller.show(request) { url, onEnd in
            log.append("sheet \(request.pane.pane) \(url.absoluteString)")
            guard sheetStarts else { return nil }
            sheet = FakeSheet(name: "\(request.pane.pane)", log: log, onEnd: onEnd)
            return sheet
        }
        return sheet
    }

    private func forward(_ pane: UInt64) -> FakeForward {
        forwards.forward(of: pane)!
    }

    /// Forward events reach the controller through a main-actor task.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func aLoginWithCallbackPortsForwardsExactlyWhileItsSheetIsUp() async {
        let sheet = show(request(pane: 7, ports: ports))
        #expect(log.all == ["forward 7 17846", "sheet 7 https://login.example.com/authorize"])
        #expect(controller.shown?.pane.pane == 7)

        // The user closes the sheet: the forward stops with it.
        sheet?.onEnd()
        #expect(log.all.suffix(2) == ["stop forward 7", "cancel sheet 7"])
        #expect(controller.shown == nil)

        // The forward's own end after the stop changes nothing.
        forward(7).events(.ended(reason: "stopped"))
        await settle()
        #expect(log.all.count == 4)
    }

    @Test func aLoginWithoutCallbackPortsStartsNoForward() {
        show(request(pane: 7, ports: []))
        #expect(log.all == ["sheet 7 https://login.example.com/authorize"])
    }

    @Test func theServedCallbackClosesTheSheetAndStopsTheForward() async {
        let sheet = show(request(pane: 7, ports: ports))
        forward(7).events(.listening(addresses: ["127.0.0.1:17846", "[::1]:17846"]))
        forward(7).events(.served)
        await settle()
        #expect(log.all.suffix(2) == ["stop forward 7", "cancel sheet 7"])
        #expect(controller.shown == nil)
        // The cancelled sheet reports its end later: nothing more happens.
        sheet?.onEnd()
        #expect(log.all.count == 4)
    }

    @Test func aForwardThatEndsOnItsOwnClosesTheSheet() async {
        show(request(pane: 7, ports: ports))
        forward(7).events(.ended(reason: "expired after 300 s"))
        await settle()
        #expect(log.all.suffix(2) == ["stop forward 7", "cancel sheet 7"])
        #expect(controller.shown == nil)
    }

    @Test func aForwardThatNeverListensLeavesTheSheetOpen() async {
        show(request(pane: 7, ports: ports))
        forward(7).events(.failed(reason: "could not listen"))
        await settle()
        #expect(log.all == ["forward 7 17846", "sheet 7 https://login.example.com/authorize"])
        #expect(controller.shown?.pane.pane == 7)
    }

    @Test func aNewerRequestEndsTheLoginOnScreenBeforeItsOwnForwardStarts() async {
        show(request(pane: 7, ports: ports))
        show(request(pane: 8, url: "https://login.example.com/again", ports: [38965, 41657]))
        #expect(log.all == [
            "forward 7 17846", "sheet 7 https://login.example.com/authorize",
            "stop forward 7", "cancel sheet 7",
            "forward 8 38965,41657", "sheet 8 https://login.example.com/again",
        ])
        #expect(controller.shown?.pane.pane == 8)
        // The replaced login's late events do not touch the new one.
        forward(7).events(.served)
        await settle()
        #expect(controller.shown?.pane.pane == 8)
        #expect(log.all.count == 6)
    }

    @Test func staleAndNonHTTPSRequestsAreNotShown() {
        show(request(pane: 7, ports: ports, age: BrowserLoginController.staleAfter + 1))
        show(request(pane: 8, url: "http://login.example.com/", ports: ports))
        show(request(pane: 9, url: "https://", ports: ports))
        #expect(log.all.isEmpty)
        #expect(controller.shown == nil)
    }

    @Test func aDroppedRequestLeavesTheLoginOnScreenAlone() {
        show(request(pane: 7, ports: ports))
        let shownCalls = log.all
        show(request(pane: 8, ports: ports, age: BrowserLoginController.staleAfter + 1))
        show(request(pane: 9, url: "http://login.example.com/", ports: ports))
        #expect(log.all == shownCalls, "a dropped request touched the login on screen")
        #expect(controller.shown?.pane.pane == 7)
    }

    @Test func aSheetThatDoesNotStartStopsItsForward() {
        show(request(pane: 7, ports: ports), sheetStarts: false)
        #expect(log.all == ["forward 7 17846", "sheet 7 https://login.example.com/authorize", "stop forward 7"])
        #expect(controller.shown == nil)
    }
}
