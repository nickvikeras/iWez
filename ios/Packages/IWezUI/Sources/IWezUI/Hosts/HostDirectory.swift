import Foundation
import IWezModel
import Observation

/// Owns one `HostActor` per set-up host record (§6.1) and keeps them in step with the records: a
/// `HostActor` connects with the record it was created from, so a changed record (trust on first
/// use, "forget", an edit in host setup) or a change of the PDU trace setting replaces that host's
/// actor with a new one. The old actor's pane feeds end without `.gone`, so views resolve the
/// actor through `actor(for:)` (observed) each time instead of keeping one.
///
/// The app creates one directory, calls `start()` once, and drives the lifecycle through it:
/// `setForeground(_:)` and `resume()` on foreground, `networkChanged()` from `NWPathMonitor`,
/// `setForeground(false)` on background, and the background close through `closers` (inside a
/// background task, from any thread).
@MainActor
@Observable
public final class HostDirectory {
    public let records: HostRecordStore
    public let stores: IWezStores
    public let settings: AppSettings
    public let launchOptions: LaunchOptions
    /// This run's PDU trace file (`<traceDirectory>/pdu-<yyyyMMdd-HHmmss>.log`, UTC). The same file
    /// for the whole run; the core appends to it (O_APPEND) while tracing is on.
    public let tracePath: String
    /// The `SetClientId` hostname of this device's sessions (§4.3), `iWez (<device>)`.
    public let clientName: String
    /// iCloud sync of the host records (§6.3); nil in runs that seed hosts, so an agent run's
    /// records never reach the user's other devices.
    public let cloudSync: HostRecordCloudSync?

    @ObservationIgnored private let factory: any HostCoreFactory
    private var running: [UUID: Running] = [:]
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var queue: Task<Void, Never>?

    private struct Running {
        var actor: HostActor
        var record: HostRecord
        var tracePath: String?
        /// `start()` ran (hosts created while in the background start at the next `resume()`).
        var isConnected: Bool
    }

    /// - Parameters:
    ///   - records: the persisted host records (seed applied already).
    ///   - stores: the app's stores, synced with `records` and restored from the snapshot cache
    ///     before `start()`.
    ///   - factory: the app's bridge to the core (`MuxHost`, `test_connection`).
    ///   - traceDirectory: where this run's PDU trace file goes (the app's `Documents/traces`).
    ///   - launchOptions: `pduTrace YES` turns tracing on for this run whatever the setting says.
    ///   - clientName: the `SetClientId` hostname (`HostConnectionConfig.clientName(device:)`).
    ///   - cloudSync: built on `records`; a downloaded host list rebuilds the actors
    ///     (`recordsChanged()`).
    public init(
        records: HostRecordStore,
        stores: IWezStores,
        factory: any HostCoreFactory,
        traceDirectory: URL,
        launchOptions: LaunchOptions,
        settings: AppSettings = AppSettings(),
        clientName: String = HostConnectionConfig.defaultClientName,
        cloudSync: HostRecordCloudSync? = nil,
        now: Date = Date()
    ) {
        self.records = records
        self.stores = stores
        self.factory = factory
        self.launchOptions = launchOptions
        self.settings = settings
        self.clientName = clientName
        self.cloudSync = cloudSync
        tracePath = traceDirectory.appending(path: "pdu-\(Self.traceStamp(now)).log").path(percentEncoded: false)
        cloudSync?.recordsReplaced = { [weak self] in Task { await self?.recordsChanged() } }
    }

    /// Tracing is on by the setting or by the launch option.
    public var isTracing: Bool { settings.pduTrace || launchOptions.pduTrace }

    /// The trace file handed to the core, or nil while tracing is off.
    public var activeTracePath: String? { isTracing ? tracePath : nil }

    /// The actor of a set-up host.
    public func actor(for host: UUID) -> HostActor? {
        running[host]?.actor
    }

    /// Creates and starts an actor for every set-up record.
    public func start() async {
        await serialized { await self.syncActors() }
    }

    /// Call after any change to the host records: rebuilds the actors of changed records, adds new
    /// ones and shuts down those of removed or no longer set-up records.
    public func recordsChanged() async {
        await serialized { await self.syncActors() }
    }

    /// The Board's "Reconnect now" (§4.6). A host still retrying on its own is asked to try now:
    /// its backoff is cut short and a connect attempt in flight is left to finish. A host stopped
    /// in a terminal state (§6.3) or closed gets a new actor built from its current record.
    public func reconnect(host: UUID) async {
        await serialized {
            if let run = self.running[host], run.isConnected, !run.actor.closer.closeRequested,
                !run.actor.closer.stoppedInTerminalState
            {
                await run.actor.resume()
                return
            }
            if let old = self.running.removeValue(forKey: host) { await old.actor.shutdown() }
            await self.syncActors()
        }
    }

    /// Call after `settings.pduTrace` changed: every host reconnects with or without the trace file.
    public func tracingChanged() async {
        await serialized { await self.syncActors() }
    }

    public func setForeground(_ foreground: Bool) async {
        isForeground = foreground
        for run in running.values { await run.actor.setForeground(foreground) }
    }

    /// Foreground (§4.6): hosts closed in the background, or never started, connect again; the
    /// others ping. A host the core stopped in a terminal state stays stopped (§6.3 hard stop)
    /// until an explicit Reconnect or a record change.
    public func resume() async {
        for (id, run) in running {
            if run.isConnected, !run.actor.closer.closeRequested {
                await run.actor.resume()
            } else if run.isConnected, run.actor.closer.stoppedInTerminalState {
                continue
            } else {
                running[id]?.isConnected = true
                await run.actor.start()
            }
        }
    }

    /// A network path change (§4.6), for the hosts that are connected. Ignored in the background:
    /// the subscriptions are off then, and `resume()` pings every host on the way back.
    public func networkChanged() async {
        guard isForeground else { return }
        for run in running.values where run.isConnected && !run.actor.closer.closeRequested {
            await run.actor.networkChanged()
        }
    }

    /// Every running host's closer. The background close (§4.5, §6.4) takes them on the main actor
    /// when the app enters the background, then closes and waits from any thread, so a busy main
    /// actor or a late Swift timer cannot hold the close back; `resume()` connects closed hosts
    /// again.
    public var closers: [HostConnectionCloser] {
        running.values.map(\.actor.closer)
    }

    /// Host setup's "test connection" (§7.2), traced like every other connection.
    public func testConnection(_ record: HostRecord) async -> TestResult {
        await factory.testConnection(
            config: HostConnectionConfig(record: record, pduTracePath: activeTracePath, clientName: clientName))
    }

    // MARK: Private

    private func syncActors() async {
        let current = records.records
        stores.sync(records: current)
        let trace = activeTracePath
        var wanted: [UUID: HostRecord] = [:]
        for record in current where record.isSetUp { wanted[record.id] = record }
        for (id, run) in running where wanted[id] != run.record || run.tracePath != trace {
            running[id] = nil
            stores.places.attach(nil, host: id)
            await run.actor.shutdown()
        }
        for record in current where record.isSetUp && running[record.id] == nil {
            let actor = HostActor(
                record: record, factory: factory, stores: stores, pduTracePath: trace, clientName: clientName)
            running[record.id] = Running(actor: actor, record: record, tracePath: trace, isConnected: isForeground)
            stores.places.attach(actor.commands, host: record.id)
            if isForeground { await actor.start() }
        }
    }

    /// Runs `body` after every earlier call has finished, so record syncs never interleave.
    private func serialized(_ body: @escaping @MainActor () async -> Void) async {
        let previous = queue
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        queue = task
        await task.value
    }

    static func traceStamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ value: Int?) -> String { String(format: "%02d", value ?? 0) }
        return "\(c.year ?? 0)\(two(c.month))\(two(c.day))-\(two(c.hour))\(two(c.minute))\(two(c.second))"
    }
}
