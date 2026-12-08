import Foundation
import IWezModel
import Synchronization
import Testing
@testable import IWezUI

/// Records every call the directory's actors make into their cores.
private final class DirectoryFakeCore: HostCore {
    let config: HostConnectionConfig
    let sink: HostEventSink
    private let calls = Mutex<[String]>([])

    init(config: HostConnectionConfig, sink: HostEventSink) {
        self.config = config
        self.sink = sink
    }

    var log: [String] { calls.withLock { $0 } }
    private func record(_ call: String) { calls.withLock { $0.append(call) } }

    func connect() { record("connect") }
    func resume() { record("resume") }
    func networkChanged() { record("networkChanged") }
    func disconnect() {
        record("disconnect")
        sink.yield(.state(.closed))
    }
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
    func sendOnce(_ items: [InputItem], pane: UInt64) -> Bool { false }
    func perform(_ action: PaneAction) -> UInt64 { 0 }

    final class Subscription: PaneSubscriptionHandle {
        func update(lod: Lod, maxHz: Float) {}
        func fetchScrollback(beforeRow: Int64, count: UInt16) {}
        func cancel() {}
    }
}

private final class DirectoryFakeFactory: HostCoreFactory {
    private let made = Mutex<[DirectoryFakeCore]>([])
    private let tested = Mutex<[HostConnectionConfig]>([])

    var cores: [DirectoryFakeCore] { made.withLock { $0 } }
    var testedConfigs: [HostConnectionConfig] { tested.withLock { $0 } }

    func cores(for host: UUID) -> [DirectoryFakeCore] {
        cores.filter { $0.config.hostID == host.uuidString }
    }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let core = DirectoryFakeCore(config: config, sink: events)
        made.withLock { $0.append(core) }
        return core
    }

    func testConnection(config: HostConnectionConfig) async -> TestResult {
        tested.withLock { $0.append(config) }
        return .failed(stage: "fake", reason: "not connected")
    }
}

@MainActor
private struct DirectoryHarness {
    let directory: HostDirectory
    let factory = DirectoryFakeFactory()
    let records: HostRecordStore
    let settings: AppSettings
    let traceDirectory: URL

    static let devhost = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    static let mac = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    static let unset = UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!

    init(launchArguments: [String] = []) throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "iwez-ui-tests-\(UUID().uuidString)")
        records = try HostRecordStore(fileURL: base.appending(path: "hosts.json"))
        try records.upsert(HostRecord(id: Self.devhost, alias: "devhost", sshHost: "devhost.example.ts.net", lanHost: "192.168.1.5", user: "alice", socketPath: "/run/user/1000/wezterm/sock"))
        try records.upsert(HostRecord(id: Self.mac, alias: "mac", sshHost: "mac.example.ts.net", user: "alice", socketPath: "/tmp/sock"))
        try records.upsert(HostRecord(id: Self.unset, alias: "devbox", sshHost: "", user: "", socketPath: ""))
        let defaults = UserDefaults(suiteName: "iwez-ui-tests-\(UUID().uuidString)")!
        settings = AppSettings(defaults: defaults)
        traceDirectory = base.appending(path: "traces")
        directory = HostDirectory(
            records: records, stores: IWezStores(), factory: factory, traceDirectory: traceDirectory,
            launchOptions: LaunchOptions(arguments: launchArguments, agentRunOptionsAllowed: true), settings: settings,
            now: Date(timeIntervalSince1970: 1_790_000_000)
        )
    }
}

@MainActor
@Suite struct HostDirectoryTests {
    @Test func startConnectsEverySetUpHostAndSkipsTheRest() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        #expect(h.factory.cores.map(\.config.hostID).sorted() == [DirectoryHarness.devhost, DirectoryHarness.mac].map(\.uuidString).sorted())
        #expect(h.factory.cores.allSatisfy { $0.log == ["connect"] })
        #expect(h.directory.actor(for: DirectoryHarness.unset) == nil)
        #expect(h.directory.stores.hosts.order == [DirectoryHarness.devhost, DirectoryHarness.mac, DirectoryHarness.unset])
    }

    @Test func pinningReconnectsOnlyThatHostWithThePinnedKey() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        let oldDevhost = try #require(h.factory.cores(for: DirectoryHarness.devhost).last)
        let mac = try #require(h.factory.cores(for: DirectoryHarness.mac).last)

        // The LAN name offered the key: it belongs to devhost only.
        let pinned = try h.records.pin(offered: "SHA256:abc", host: "192.168.1.5", port: 22)
        #expect(pinned == [DirectoryHarness.devhost])
        await h.directory.recordsChanged()

        #expect(oldDevhost.log.contains("disconnect"))
        let newDevhost = try #require(h.factory.cores(for: DirectoryHarness.devhost).last)
        #expect(newDevhost !== oldDevhost)
        #expect(newDevhost.config.pinnedHostKey == "SHA256:abc")
        #expect(newDevhost.log == ["connect"])
        #expect(h.factory.cores(for: DirectoryHarness.mac).count == 1)
        #expect(mac.log == ["connect"])
    }

    @Test func unchangedRecordsKeepTheirConnections() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        await h.directory.recordsChanged()
        #expect(h.factory.cores.count == 2)
        #expect(h.factory.cores.allSatisfy { $0.log == ["connect"] })
    }

    @Test func removedAndNewlySetUpRecordsFollowTheStore() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        let mac = try #require(h.factory.cores(for: DirectoryHarness.mac).last)
        try h.records.remove(id: DirectoryHarness.mac)
        var devbox = try #require(h.records.record(id: DirectoryHarness.unset))
        devbox.sshHost = "devbox.example.ts.net"
        devbox.user = "alice"
        devbox.socketPath = "/tmp/devbox.sock"
        try h.records.upsert(devbox)
        await h.directory.recordsChanged()

        #expect(mac.log.contains("disconnect"))
        #expect(h.directory.actor(for: DirectoryHarness.mac) == nil)
        #expect(h.directory.stores.hosts.status(of: DirectoryHarness.mac) == nil)
        #expect(h.directory.actor(for: DirectoryHarness.unset) != nil)
        #expect(h.factory.cores(for: DirectoryHarness.unset).last?.config.sshHost == "devbox.example.ts.net")
    }

    @Test func tracingUsesOneFileForTheRunAndReconnectsEveryHost() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        #expect(h.factory.cores.allSatisfy { $0.config.pduTracePath == nil })
        let path = h.directory.tracePath
        #expect(path == h.traceDirectory.appending(path: "pdu-20260921-141320.log").path(percentEncoded: false))

        h.settings.pduTrace = true
        await h.directory.tracingChanged()
        #expect(h.factory.cores.count == 4)
        #expect(h.factory.cores.prefix(2).allSatisfy { $0.log == ["connect", "disconnect"] })
        #expect(h.factory.cores.suffix(2).allSatisfy { $0.config.pduTracePath == path })

        let record = try #require(h.records.record(id: DirectoryHarness.mac))
        _ = await h.directory.testConnection(record)
        #expect(h.factory.testedConfigs.last?.pduTracePath == path)
        #expect(h.directory.tracePath == path)
    }

    @Test func launchOptionTracesWhateverTheSetting() async throws {
        let h = try DirectoryHarness(launchArguments: ["-iwez.pduTrace", "YES"])
        await h.directory.start()
        #expect(h.settings.pduTrace == false)
        #expect(h.factory.cores.allSatisfy { $0.config.pduTracePath == h.directory.tracePath })
    }

    @Test func foregroundAfterABackgroundCloseConnectsAgainThenPings() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        await h.directory.setForeground(false)
        let closers = h.directory.closers
        #expect(closers.count == 2)
        let deadline = ContinuousClock.now + .seconds(5)
        #expect(closers.allSatisfy { $0.close() })
        #expect(closers.allSatisfy { $0.waitUntilClosed(deadline: deadline) })
        await h.directory.setForeground(true)
        await h.directory.resume()
        await h.directory.resume()
        await h.directory.networkChanged()
        #expect(h.factory.cores.count == 2)
        #expect(h.factory.cores.allSatisfy { $0.log == ["connect", "disconnect", "connect", "resume", "networkChanged"] })
        #expect(h.directory.closers.allSatisfy { !$0.closeRequested })
    }

    /// A host the core stopped in a terminal state (§6.3 hard stop) stays stopped through a
    /// background close and the foreground after it; the other hosts connect again.
    @Test func foregroundAfterABackgroundCloseLeavesATerminalStateAlone() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        let devhost = try #require(h.factory.cores(for: DirectoryHarness.devhost).last)
        let mac = try #require(h.factory.cores(for: DirectoryHarness.mac).last)
        devhost.sink.yield(.state(.hostKeyMismatch(host: "devhost", port: 22, expected: "SHA256:a", offered: "SHA256:b")))
        await h.directory.setForeground(false)
        let deadline = ContinuousClock.now + .seconds(5)
        let closers = h.directory.closers
        #expect(closers.allSatisfy { $0.close() })
        #expect(closers.allSatisfy { $0.waitUntilClosed(deadline: deadline) })
        await h.directory.setForeground(true)
        await h.directory.resume()
        await h.directory.networkChanged()
        #expect(devhost.log == ["connect", "disconnect"])
        #expect(mac.log == ["connect", "disconnect", "connect", "networkChanged"])
        // The Board still shows the hard stop, not the background close's `.closed` (given time
        // to reach the stores).
        let hosts = h.directory.stores.hosts
        let settled = ContinuousClock.now + .seconds(1)
        while hosts.chip(for: DirectoryHarness.devhost) != .disconnected, ContinuousClock.now < settled {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(hosts.chip(for: DirectoryHarness.devhost)
            == .hostKeyMismatch(host: "devhost", port: 22, expected: "SHA256:a", offered: "SHA256:b"))
        // An explicit Reconnect still starts it again.
        await h.directory.reconnect(host: DirectoryHarness.devhost)
        #expect(try #require(h.factory.cores(for: DirectoryHarness.devhost).last).log == ["connect"])
    }

    /// "Reconnect now" on a host that is retrying on its own asks that host to try now; it keeps
    /// its core, so a connect attempt in flight is not thrown away.
    @Test func reconnectOfARetryingHostResumesItsCore() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        let devhost = try #require(h.factory.cores(for: DirectoryHarness.devhost).last)
        devhost.sink.yield(.state(.offline(reason: "TCP connect timed out", sinceUnixMs: 1, willRetry: true, tailscaleDown: false)))
        await h.directory.reconnect(host: DirectoryHarness.devhost)
        #expect(h.factory.cores(for: DirectoryHarness.devhost).count == 1)
        #expect(devhost.log == ["connect", "resume"])
    }

    /// Path changes in the background reach no host; the foreground `resume()` pings instead.
    @Test func networkChangesInTheBackgroundAreIgnored() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        await h.directory.setForeground(false)
        await h.directory.networkChanged()
        #expect(h.factory.cores.allSatisfy { $0.log == ["connect"] })
        await h.directory.setForeground(true)
        await h.directory.networkChanged()
        #expect(h.factory.cores.allSatisfy { $0.log == ["connect", "networkChanged"] })
    }

    /// The background close runs off the main actor: closing and waiting on another thread while
    /// the main actor is blocked still sees every core's `.closed`.
    @Test func closersCloseEveryHostFromAnotherThreadWhileTheMainActorIsBlocked() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        #expect(Self.closeOnAnotherThreadBlockingTheCaller(h.directory.closers) == true)
        #expect(h.factory.cores.allSatisfy { $0.log == ["connect", "disconnect"] })
    }

    /// Closes and waits on a global queue while blocking the calling thread; nil if that takes
    /// longer than 5 s.
    private static func closeOnAnotherThreadBlockingTheCaller(_ closers: [HostConnectionCloser]) -> Bool? {
        final class Outcome: Sendable { let closed = Mutex<Bool?>(nil) }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = ContinuousClock.now + .seconds(5)
            for closer in closers { closer.close() }
            let closed = closers.allSatisfy { $0.waitUntilClosed(deadline: deadline) }
            outcome.closed.withLock { $0 = closed }
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success else { return nil }
        return outcome.closed.withLock { $0 }
    }

    @Test func recordsAddedInTheBackgroundConnectOnResume() async throws {
        let h = try DirectoryHarness()
        await h.directory.start()
        await h.directory.setForeground(false)
        for closer in h.directory.closers { closer.close() }
        let id = UUID()
        try h.records.upsert(HostRecord(id: id, alias: "new", sshHost: "new.example.ts.net", user: "alice", socketPath: "/tmp/s"))
        await h.directory.recordsChanged()
        let core = try #require(h.factory.cores(for: id).last)
        #expect(core.log.isEmpty)
        await h.directory.setForeground(true)
        await h.directory.resume()
        #expect(core.log == ["connect"])
    }
}
