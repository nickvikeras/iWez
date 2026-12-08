import Dispatch
import Foundation
import Synchronization
import Testing
@testable import IWezModel

/// A core whose `disconnect()` only records the call; the test decides when (and whether) the
/// core reports `.closed`, and from which thread.
private final class ManualCore: HostCore {
    private let calls = Mutex(0)
    var disconnects: Int { calls.withLock { $0 } }

    func connect() {}
    func resume() {}
    func networkChanged() {}
    func disconnect() { calls.withLock { $0 += 1 } }
    func subscribe(pane: UInt64, lod: Lod, maxHz: Float) -> any PaneSubscriptionHandle { NoSubscription() }
    func markSeen(pane: UInt64) {}
    func requestImage(pane: UInt64, id: UInt64) {}
    func armInput(pane: UInt64, reason: String) {}
    func disarmInput(pane: UInt64, reason: String) {}
    func disarmAllInput(reason: String) {}
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome { .failed(message: "manual") }
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle { NoForward() }
    func listPlaces(program: String) async -> PlacesOutcome { .failed(message: "manual") }
    func send(_ item: InputItem, pane: UInt64) -> Bool { false }
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool { false }
    func perform(_ action: PaneAction) -> UInt64 { 0 }

    final class NoSubscription: PaneSubscriptionHandle {
        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) {}
        func cancel() {}
    }

    final class NoForward: LoopbackForwardHandle {
        func stop() {}
    }
}

@Suite struct HostConnectionCloserTests {
    private func makeCloser() -> (HostConnectionCloser, HostEventSink, ManualCore) {
        let closer = HostConnectionCloser()
        let sink = HostEventSink(onState: { closer.observe($0) })
        let core = ManualCore()
        closer.attach(core)
        return (closer, sink, core)
    }

    @Test func aClosedStateFromTheCoreThreadWakesABlockedWaiter() {
        let (closer, sink, core) = makeCloser()
        #expect(closer.close())
        #expect(core.disconnects == 1)
        #expect(!closer.isClosed)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
            sink.yield(.state(.closed))
        }
        let started = ContinuousClock.now
        #expect(closer.waitUntilClosed(deadline: started + .seconds(5)))
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(closer.closedAt != nil)
        // Closed already: nothing more is sent.
        #expect(!closer.close())
        #expect(core.disconnects == 1)
    }

    @Test func theWaitEndsAtTheDeadlineWhenTheCoreNeverReportsClosed() {
        let (closer, _, _) = makeCloser()
        closer.close()
        #expect(!closer.waitUntilClosed(deadline: .now + .milliseconds(150)))
        #expect(closer.closeRequested)
        #expect(!closer.isClosed)
    }

    @Test func otherStatesAndAnUnrequestedClosedChangeNothing() {
        let (closer, sink, _) = makeCloser()
        sink.yield(.state(.closed))
        #expect(closer.phase == .open)
        #expect(!closer.waitUntilClosed(deadline: .now + .seconds(5)))
        closer.close()
        sink.yield(.state(.offline(reason: "r", sinceUnixMs: 1, willRetry: true, tailscaleDown: false)))
        #expect(!closer.isClosed)
        sink.yield(.state(.closed))
        #expect(closer.isClosed)
        closer.reopen()
        #expect(closer.phase == .open)
        #expect(!closer.closeRequested)
    }

    @Test func aRepeatedCloseWhileClosingSendsTheDisconnectAgain() {
        let (closer, _, core) = makeCloser()
        #expect(closer.close())
        #expect(closer.close())
        #expect(core.disconnects == 2)
    }
}
