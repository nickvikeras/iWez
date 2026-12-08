import Foundation
import Testing
@testable import IWezModel

@MainActor
@Suite struct HostChipTests {
    let stores = IWezStores()
    let host = Fixture.host

    init() {
        stores.sync(records: [Fixture.record()])
    }

    func apply(_ state: HostConnectionState) {
        stores.apply(host: host, changes: [.state(state, date: Date())])
    }

    @Test func labels() {
        #expect(HostChip.live.label == "● live")
        #expect(HostChip.connecting.label == "◌ connecting")
        #expect(HostChip.offline(minutes: 12, reason: "connection refused").label == "⚠ offline · 12 m (connection refused)")
        #expect(HostChip.codecMismatch(server: 46, client: 45).label == "⚠ codec 46 ≠ 45")
        #expect(HostChip.notSetUp.label == "○ not set up")
    }

    @Test func offlineCountsFromTheFirstFailureAcrossRetries() {
        let first = Date(timeIntervalSince1970: 1_000_000)
        apply(.connecting(attempt: 0, via: "devhost"))
        #expect(stores.hosts.chip(for: host) == .connecting)
        apply(.offline(reason: "timeout", sinceUnixMs: 1_000_000_000, willRetry: true, tailscaleDown: false))
        apply(.connecting(attempt: 1, via: "devhost"))
        apply(.offline(reason: "refused", sinceUnixMs: 1_000_300_000, willRetry: true, tailscaleDown: false))
        #expect(stores.hosts.chip(for: host, now: first.addingTimeInterval(12 * 60 + 30)) == .offline(minutes: 12, reason: "refused"))
        apply(.connecting(attempt: 2, via: "devhost"))
        #expect(stores.hosts.chip(for: host, now: first.addingTimeInterval(13 * 60)) == .offline(minutes: 13, reason: "refused"))
        apply(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 10))
        #expect(stores.hosts.chip(for: host) == .live)
        #expect(stores.hosts.isLive(host))
        apply(.offline(reason: "eof", sinceUnixMs: 2_000_000_000, willRetry: true, tailscaleDown: true))
        #expect(stores.hosts.chip(for: host, now: Date(timeIntervalSince1970: 2_000_000 + 60)) == .offline(minutes: 1, reason: "Tailscale not connected"))
    }

    @Test func terminalStates() {
        apply(.codecMismatch(server: 46, client: 45))
        #expect(stores.hosts.chip(for: host).label == "⚠ codec 46 ≠ 45")
        apply(.hostKeyUnknown(host: "devhost", port: 22, offered: "SHA256:abc"))
        #expect(stores.hosts.chip(for: host) == .hostKeyUnknown(host: "devhost", port: 22, offered: "SHA256:abc"))
        apply(.authFailed(reason: "publickey"))
        #expect(stores.hosts.chip(for: host).label == "⚠ auth failed (publickey)")
    }

    @Test func incompleteRecordIsNotSetUp() {
        var record = Fixture.record()
        record.user = ""
        stores.sync(records: [record])
        #expect(stores.hosts.chip(for: host) == .notSetUp)
        #expect(stores.hosts.chip(for: UUID()) == .notSetUp)
    }
}

final class ManualClock {
    var now = ContinuousClock.now
    func advance(_ duration: Duration) { now = now + duration }
}

@Suite struct ViewedTrackerTests {
    let pane = PaneRef(host: Fixture.host, pane: 1)
    let other = PaneRef(host: Fixture.host, pane: 2)

    @Test func seenOnceAfterDwellAtHalfVisible() {
        let clock = ManualClock()
        var tracker = ViewedTracker(now: { clock.now })
        #expect(tracker.setVisibleFraction(0.5, for: pane).isEmpty)
        #expect(tracker.nextDeadline == clock.now + .milliseconds(1500))
        clock.advance(.milliseconds(1499))
        #expect(tracker.poll().isEmpty)
        clock.advance(.milliseconds(1))
        #expect(tracker.poll() == [.seen(pane)])
        clock.advance(.seconds(10))
        #expect(tracker.poll().isEmpty)
        #expect(tracker.viewedPanes == [pane])
        #expect(tracker.setVisibleFraction(0.2, for: pane) == [.stoppedViewing(pane)])
        #expect(tracker.viewedPanes.isEmpty)
    }

    @Test func lessThanHalfOrShortGlanceNeverCounts() {
        let clock = ManualClock()
        var tracker = ViewedTracker(now: { clock.now })
        _ = tracker.setVisibleFraction(0.49, for: pane)
        _ = tracker.setVisibleFraction(1, for: other)
        clock.advance(.seconds(1))
        #expect(tracker.setVisibleFraction(0, for: other).isEmpty)
        clock.advance(.seconds(5))
        #expect(tracker.poll().isEmpty)
        #expect(tracker.nextDeadline == nil)
    }

    @Test func backgroundResetsTheDwell() {
        let clock = ManualClock()
        var tracker = ViewedTracker(now: { clock.now })
        _ = tracker.setVisibleFraction(1, for: pane)
        clock.advance(.seconds(1))
        _ = tracker.setForeground(false)
        clock.advance(.seconds(1))
        #expect(tracker.setForeground(true).isEmpty)
        clock.advance(.seconds(1))
        #expect(tracker.poll().isEmpty)
        clock.advance(.milliseconds(500))
        #expect(tracker.poll() == [.seen(pane)])
        #expect(tracker.setForeground(false) == [.stoppedViewing(pane)])
    }
}

@MainActor
@Suite final class SnapshotTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "iwez-model-tests-\(UUID().uuidString)")

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func staleLabel() {
        let saved = Date(timeIntervalSince1970: 1_000)
        #expect(AppSnapshot.staleLabel(savedAt: saved, now: saved.addingTimeInterval(3 * 60 + 59)) == "stale · 3 m")
        #expect(AppSnapshot.staleLabel(savedAt: saved, now: saved) == "stale · 0 m")
    }

    @Test func roundTripThroughStoresAndDisk() async throws {
        let stores = IWezStores()
        stores.sync(records: [Fixture.record()])
        let factory = FakeFactory()
        let actor = HostActor(record: Fixture.record(), factory: factory, stores: stores)
        await actor.start()
        actor.sink.yield(.state(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1)))
        actor.sink.yield(.model(generation: 1, workspaces: Fixture.workspaces))
        actor.sink.yield(.title(pane: 2, title: "live title"))
        actor.sink.yield(.activity(PaneActivity(pane: 2, bell: true, notification: nil, progress: .none, newOutput: true)))
        for pane: UInt64 in [1, 2, 3, 4, 5] {
            actor.sink.yield(.palette(pane: pane, palette: Fixture.palette))
        }
        await actor.settle()
        let viewer = ViewerID()
        for pane: UInt64 in [5, 4, 3, 2, 1] { await actor.show(viewer: viewer, panes: [pane]) }
        await actor.settle()

        let savedAt = Date(timeIntervalSince1970: 5_000)
        let snapshot = stores.makeSnapshot(now: savedAt) { ref in ref.pane == 3 ? nil : Data("rows \(ref.pane)".utf8) }
        #expect(snapshot.hosts.map(\.status) == ["● live"])
        #expect(snapshot.hosts[0].titles == [2: "live title"])
        #expect(snapshot.panes.map(\.pane.pane) == [1, 2, 4, 5])
        #expect(snapshot.panes[0].palette == Fixture.palette)

        let cache = SnapshotCache(fileURL: directory.appending(path: "snapshot.json"))
        #expect(try cache.load() == nil)
        try cache.save(snapshot)
        let loaded = try #require(try cache.load())
        #expect(loaded == snapshot)

        // Cold start: renders the snapshot, stale, without marks.
        let cold = IWezStores()
        cold.sync(records: [Fixture.record()])
        cold.restore(loaded)
        #expect(cold.model.staleLabel(host: Fixture.host, now: savedAt.addingTimeInterval(180)) == "stale · 3 m")
        #expect(cold.model.location(of: PaneRef(host: Fixture.host, pane: 2))?.pane.title == "live title")
        #expect(cold.model.workspaces(host: Fixture.host).map(\.name) == ["default", "iWez"])
        #expect(cold.activity.panes.isEmpty)
        #expect(cold.hosts.status(of: Fixture.host)?.restoredSummary == "● live")
        #expect(cold.hosts.isLive(Fixture.host) == false)
        #expect(loaded.hosts.map(\.liveAt) == [savedAt])
        #expect(cold.restoredPanes[PaneRef(host: Fixture.host, pane: 4)]?.rows == Data("rows 4".utf8))
        #expect(cold.recentPanes.panes.map(\.pane) == [1, 2, 4, 5])

        // Re-saving before the renderer has rows keeps the restored ones.
        let resaved = cold.makeSnapshot(now: savedAt) { _ in nil }
        #expect(resaved.panes == snapshot.panes)

        // The first live model ends the stale state.
        cold.apply(host: Fixture.host, changes: [.model(generation: 1, workspaces: Fixture.workspaces)])
        #expect(cold.model.staleLabel(host: Fixture.host) == nil)
        await actor.shutdown()
    }

    @Test func aHostThatNeverWentLiveKeepsItsOriginalTimeAndStatus() {
        let liveAt = Date(timeIntervalSince1970: 10_000)
        let original = AppSnapshot(
            savedAt: liveAt,
            hosts: [AppSnapshot.Host(hostID: Fixture.host, status: "● live", liveAt: liveAt, workspaces: Fixture.workspaces, titles: [:])],
            panes: []
        )
        let stores = IWezStores()
        stores.sync(records: [Fixture.record()])
        stores.restore(original)
        stores.apply(host: Fixture.host, changes: [.state(.offline(reason: "timeout", sinceUnixMs: 10_100_000, willRetry: true, tailscaleDown: false), date: Date())])

        // Saved again two hours later without ever being live.
        let later = liveAt.addingTimeInterval(2 * 3600)
        let resaved = stores.makeSnapshot(now: later) { _ in nil }
        #expect(resaved.hosts.map(\.liveAt) == [liveAt])
        #expect(resaved.hosts.map(\.status) == ["● live"])

        let cold = IWezStores()
        cold.sync(records: [Fixture.record()])
        cold.restore(resaved)
        #expect(cold.model.staleLabel(host: Fixture.host, now: later) == "stale · 120 m")
        #expect(cold.hosts.status(of: Fixture.host)?.restoredSummary == "● live")

        // The first live model ends the stale state and its saved status.
        cold.apply(host: Fixture.host, changes: [
            .state(.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1), date: Date()),
            .model(generation: 1, workspaces: Fixture.workspaces),
        ])
        #expect(cold.model.staleLabel(host: Fixture.host, now: later) == nil)
        #expect(cold.hosts.status(of: Fixture.host)?.restoredSummary == nil)
        let now = later.addingTimeInterval(60)
        #expect(cold.makeSnapshot(now: now) { _ in nil }.hosts.map(\.liveAt) == [now])
    }

    @Test func aHostThatDroppedAfterGoingLiveSavesWhenItLastWasLive() {
        let stores = IWezStores()
        stores.sync(records: [Fixture.record()])
        let wentLive = Date(timeIntervalSince1970: 20_000)
        let dropped = wentLive.addingTimeInterval(12 * 60)
        let live = HostConnectionState.live(weztermVersion: "v", codec: 45, via: "devhost", transport: "streamlocal", connectMs: 1)
        stores.apply(host: Fixture.host, changes: [.state(live, date: wentLive), .model(generation: 1, workspaces: Fixture.workspaces)])
        stores.apply(host: Fixture.host, changes: [
            .state(.offline(reason: "timeout", sinceUnixMs: UInt64(dropped.timeIntervalSince1970 * 1000), willRetry: true, tailscaleDown: false), date: dropped),
        ])

        let savedAt = dropped.addingTimeInterval(30 * 60)
        let snapshot = stores.makeSnapshot(now: savedAt) { _ in nil }
        #expect(snapshot.hosts.map(\.liveAt) == [dropped])
        #expect(snapshot.hosts.map(\.status) == ["● live"])

        // Live again: the data is current.
        stores.apply(host: Fixture.host, changes: [.state(live, date: savedAt)])
        let later = savedAt.addingTimeInterval(60)
        #expect(stores.makeSnapshot(now: later) { _ in nil }.hosts.map(\.liveAt) == [later])
    }

    @Test func theFirstLiveModelPrunesRestoredPanesThatAreGone() {
        let saved = Date(timeIntervalSince1970: 30_000)
        var workspaces = Fixture.workspaces
        workspaces[1].tabs.append(Fixture.tab(21, [Fixture.pane(9, active: true)]))
        let panes = [UInt64(9), 1].map { AppSnapshot.Pane(pane: PaneRef(host: Fixture.host, pane: $0), palette: Fixture.palette, rows: Data("rows \($0)".utf8)) }
        let original = AppSnapshot(
            savedAt: saved,
            hosts: [AppSnapshot.Host(hostID: Fixture.host, status: "● live", liveAt: saved, workspaces: workspaces, titles: [:])],
            panes: panes
        )
        let stores = IWezStores()
        stores.sync(records: [Fixture.record()])
        stores.restore(original)
        #expect(Set(stores.restoredPanes.keys.map(\.pane)) == [1, 9])

        // Pane 9 closed while the app was away: the first live model does not list it.
        stores.apply(host: Fixture.host, changes: [.model(generation: 1, workspaces: Fixture.workspaces)])
        let gone = PaneRef(host: Fixture.host, pane: 9)
        #expect(Set(stores.restoredPanes.keys.map(\.pane)) == [1])
        #expect(stores.recentPanes.panes.map(\.pane) == [1])
        #expect(stores.model.palettes[gone] == nil)
        #expect(stores.model.palettes[PaneRef(host: Fixture.host, pane: 1)] == Fixture.palette)
        #expect(stores.makeSnapshot(now: saved) { _ in nil }.panes.map(\.pane.pane) == [1])
    }

    @Test func recentPanesAreBounded() {
        var recent = RecentPanes(limit: AppSnapshot.paneLimit)
        for pane in UInt64(1)...12 { recent.note(PaneRef(host: Fixture.host, pane: pane)) }
        recent.note(PaneRef(host: Fixture.host, pane: 7))
        #expect(recent.panes.map(\.pane) == [7, 12, 11, 10, 9, 8, 6, 5])
    }
}
