import Foundation
import IWezInput
import IWezModel
import IWezUI
import Observation
import UIKit

/// Everything the running app shares across its scenes.
@MainActor
struct RunningApp {
    let directory: HostDirectory
    let deviceKey: Result<DeviceKey, any Error>
    let appInfo: AppInfo
    let launchOptions: LaunchOptions
    let snapshots: TerminalSnapshotRegistry
    let lifecycle: LifecycleController
    /// The key row and custom key mappings (§6.6, §7.5), shared by every scene.
    let inputSettings: InputSettings
    /// Composer drafts per pane (§6.6), shared by every scene.
    let composerDrafts: ComposerDrafts
    /// The app lock (§6.3, §7.7), shared by every scene: Face ID gates the app, not each window.
    let appLock: AppLock
    /// Browser logins panes ask for (§4.9), one at a time across every scene.
    let browserLogins: BrowserLoginController
}

/// The composition root (DESIGN §6.1). Built once, on first use from the app delegate, in this
/// order:
/// 1. the launch log and the run-scoped launch options (read only from the process arguments,
///    never persisted);
/// 2. the device key (`DeviceKey.loadOrCreate`), its `authorized_keys` line logged and written to
///    `Documents/iwez-pubkey.txt`;
/// 3. the persisted host records, with `-iwez.seedHost` applied in builds that allow agent-run
///    options, then replaced by the list in iCloud when it differs (§6.3; not in agent runs);
/// 4. the stores, synced with the records and restored from the snapshot cache (§4.6: a cold
///    start shows the last model stale);
/// 5. the core bridge (`CoreHostFactory`) and the `HostDirectory`, which owns one `HostActor` per
///    host and is started here (except in a `-iwez.benchmark` run, which connects to no host);
/// 6. the lifecycle controller and the network path watcher.
@MainActor
final class AppComposition {
    enum Startup {
        case running(RunningApp)
        /// The host records cannot be read; nothing connects.
        case failed(String)
    }

    static let shared = AppComposition()

    /// Run-scoped agent options (`-iwez.skipAppLock`, `-iwez.seedHost`, …) apply in Debug and
    /// Profile builds only; Release ignores them.
    static let agentRunOptionsAllowed: Bool = {
        #if DEBUG || IWEZ_AGENT_RUN
        true
        #else
        false
        #endif
    }()

    let startup: Startup
    private let aliases: HostAliasBook
    private var pathWatcher: NetworkPathWatcher?
    private var cloudObserver: (any NSObjectProtocol)?

    private init() {
        let log = AppLog.shared
        let aliases = HostAliasBook()
        self.aliases = aliases
        let launchOptions = LaunchOptions.current(agentRunOptionsAllowed: Self.agentRunOptionsAllowed)
        if Self.agentRunOptionsAllowed {
            // Agent runs log every key event path (never in Release: the lines name the keys).
            KeyInputView.diagnostics = { line in log.event(line) }
        }
        let appInfo = AppInfo(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
            coreInfo: CoreHostFactory.coreInfo
        )
        log.event(
            "launch version=\(appInfo.appVersion) build=\(appInfo.build) log=\(log.fileURL.path(percentEncoded: false))"
                + " open_pane=\(launchOptions.openPane.map(String.init) ?? "none")"
                + " pdu_trace=\(launchOptions.pduTrace ? "yes" : "no") skip_app_lock=\(launchOptions.skipAppLock ? "yes" : "no")"
                + " open_screen=\(launchOptions.openScreen?.rawValue ?? "none")"
                + " seed=\(AppLog.token(launchOptions.seedHost?.record.alias)) seed_only=\(launchOptions.seedOnly ? "yes" : "no")"
                + " exercise=\(AppLog.token(launchOptions.exercise)) benchmark=\(AppLog.token(launchOptions.benchmark))"
        )
        log.event("core \(appInfo.coreInfo)")
        for problem in launchOptions.problems {
            log.event("launch-problem \(AppLog.oneLine(problem))")
        }

        let deviceKey = Self.loadDeviceKey(log: log)

        let records: HostRecordStore
        do {
            records = try HostRecordStore(fileURL: HostRecordStore.defaultFileURL())
        } catch {
            let message = "The host records cannot be read: \(error)"
            log.event("startup-failed \(AppLog.oneLine(message))")
            startup = .failed(message)
            return
        }
        guard Self.applySeed(launchOptions, to: records, log: log) else {
            let message = "The -iwez.seedOnly seed could not be applied, so other host records may remain; nothing connects."
            log.event("startup-failed \(message)")
            startup = .failed(message)
            return
        }
        let cloudSync = Self.makeCloudSync(records: records, log: log)
        if let cloudSync {
            cloudObserver = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default, queue: .main
            ) { note in
                let reason = (note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int).map(String.init) ?? "-"
                MainActor.assumeIsolated {
                    let replaced = cloudSync.cloudChanged()
                    AppLog.shared.event(
                        Self.cloudSyncLine("changed reason=\(reason)", cloudSync, replaced: replaced, records: records))
                }
            }
        }
        aliases.update(records.records)

        // §7.12: the palette's visit order survives a relaunch.
        let stores = IWezStores(visits: VisitHistory(defaults: .standard))
        stores.sync(records: records.records)
        let snapshotCache = Self.restoreSnapshot(into: stores, log: log)

        let factory = CoreHostFactory(
            deviceKey: deviceKey, aliases: aliases, log: log, openPane: launchOptions.openPane
        )
        // §4.3: the SetClientId hostname `wezterm cli list-clients` shows once a session types or acts.
        let clientName = HostConnectionConfig.clientName(device: UIDevice.current.name)
        let directory = HostDirectory(
            records: records, stores: stores, factory: factory, traceDirectory: AppFiles.traceDirectory,
            launchOptions: launchOptions, clientName: clientName, cloudSync: cloudSync
        )
        log.event("trace path=\(directory.activeTracePath ?? "none") client_name=\(AppLog.token(clientName))")
        let snapshots = TerminalSnapshotRegistry()
        let lifecycle = LifecycleController(
            directory: directory, snapshots: snapshots, snapshotCache: snapshotCache, log: log
        )
        let browserLogins = BrowserLoginController(
            startForward: { [directory] pane, ports, events in
                directory.actor(for: pane.host)?.commands.forwardLoopback(ports: ports, events: events)
            },
            log: { log.event($0) }
        )
        startup = .running(RunningApp(
            directory: directory, deviceKey: deviceKey, appInfo: appInfo, launchOptions: launchOptions,
            snapshots: snapshots, lifecycle: lifecycle, inputSettings: InputSettings(), composerDrafts: ComposerDrafts(),
            appLock: AppLock(settings: directory.settings, launchOptions: launchOptions), browserLogins: browserLogins
        ))

        observeRecords(records)
        // A benchmark run measures the renderer alone and connects to no host.
        if launchOptions.benchmark == nil {
            Task { await directory.start() }
        } else {
            log.event("hosts not-started reason=benchmark")
        }
        let watcher = NetworkPathWatcher(log: log) { [directory] in
            Task { @MainActor in await directory.networkChanged() }
        }
        watcher.start()
        pathWatcher = watcher
    }

    var lifecycle: LifecycleController? {
        guard case let .running(app) = startup else { return nil }
        return app.lifecycle
    }

    /// Keeps the log's alias book in step with the host records (edits in host setup, trust on
    /// first use).
    private func observeRecords(_ records: HostRecordStore) {
        withObservationTracking {
            aliases.update(records.records)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRecords(records) }
        }
    }

    private static func loadDeviceKey(log: AppLog) -> Result<DeviceKey, any Error> {
        do {
            let (key, created) = try DeviceKey.loadOrCreate(storage: KeychainKeyStorage())
            let line = key.authorizedKeysLine()
            log.event("key kind=\(key.kind.rawValue) created=\(created ? "yes" : "no") line=\(line)")
            do {
                try FileManager.default.createDirectory(at: AppFiles.documents, withIntermediateDirectories: true)
                try Data((line + "\n").utf8).write(to: AppFiles.publicKey, options: [.atomic])
            } catch {
                log.event("key file-error \(AppLog.oneLine(String(describing: error)))")
            }
            return .success(key)
        } catch {
            log.event("key error=\(AppLog.oneLine(String(describing: error)))")
            return .failure(error)
        }
    }

    /// iCloud sync of the host records (§6.3), off in any run launched with `-iwez.` options (agent
    /// runs and UI tests): their host edits, seeds and trusted keys belong to throwaway hosts and
    /// must never reach the user's other devices. Reads iCloud's list now, before anything
    /// connects, so a list an agent run left behind is replaced before any edit can upload it.
    private static func makeCloudSync(records: HostRecordStore, log: AppLog) -> HostRecordCloudSync? {
        guard !ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix(LaunchOptions.argumentPrefix) }) else {
            log.event("cloud-sync off reason=launch-options")
            return nil
        }
        NSUbiquitousKeyValueStore.default.synchronize()
        let sync = HostRecordCloudSync(records: records, cloud: NSUbiquitousKeyValueStore.default)
        let replaced = sync.cloudChanged()
        log.event(cloudSyncLine("launch", sync, replaced: replaced, records: records))
        return sync
    }

    private static func cloudSyncLine(_ event: String, _ sync: HostRecordCloudSync, replaced: Bool, records: HostRecordStore) -> String {
        "cloud-sync \(event) cloud_list=\(sync.hasCloudList ? "yes" : "no") replaced=\(replaced ? "yes" : "no")"
            + " hosts=\(records.records.count) error=\(AppLog.token(sync.lastError.map(AppLog.oneLine)))"
    }

    /// `-iwez.seedHost` upserts a host record in builds that allow agent-run options; with
    /// `-iwez.seedOnly YES` every other record is removed as well. Returns false when `seedOnly`
    /// was asked for and its seed is missing, did not parse or could not be applied, or any other
    /// record remains: the app then connects to nothing.
    private static func applySeed(_ options: LaunchOptions, to records: HostRecordStore, log: AppLog) -> Bool {
        guard let seed = options.seedHost else {
            guard options.seedOnly else { return true }
            log.event("seed-error host=- seed_only=yes no usable seed")
            return false
        }
        guard agentRunOptionsAllowed else {
            log.event("seed-ignored host=\(AppLog.token(seed.record.alias)) reason=release-build")
            return true
        }
        let before = Set(records.records.map(\.id))
        do {
            let id = try records.apply(seed: seed, removingOthers: options.seedOnly)
            let removed = before.subtracting(records.records.map(\.id)).map(\.uuidString).sorted()
            log.event(
                "seed host=\(AppLog.token(seed.record.alias)) id=\(id.uuidString)"
                    + " seed_only=\(options.seedOnly ? "yes" : "no") removed=\(AppLog.token(removed.joined(separator: ",")))"
                    + " hosts=\(records.records.count) ids=\(records.records.map(\.id.uuidString).joined(separator: ","))"
            )
            if options.seedOnly, records.records.map(\.id) != [id] {
                log.event("seed-error host=\(AppLog.token(seed.record.alias)) other records remain")
                return false
            }
            return true
        } catch {
            log.event(
                "seed-error host=\(AppLog.token(seed.record.alias)) remaining_ids=\(records.records.map(\.id.uuidString).joined(separator: ","))"
                    + " \(AppLog.oneLine(String(describing: error)))"
            )
            return !options.seedOnly
        }
    }

    /// Loads the snapshot cache into the stores (after `sync(records:)`); returns the cache the
    /// lifecycle saves to, or nil when its location is unavailable.
    private static func restoreSnapshot(into stores: IWezStores, log: AppLog) -> SnapshotCache? {
        let cache: SnapshotCache
        do {
            cache = try SnapshotCache(fileURL: SnapshotCache.defaultFileURL())
        } catch {
            log.event("snapshot unavailable \(AppLog.oneLine(String(describing: error)))")
            return nil
        }
        do {
            if let snapshot = try cache.load() {
                stores.restore(snapshot)
                log.event(
                    "snapshot restored hosts=\(snapshot.hosts.count) panes=\(snapshot.panes.count)"
                        + " pane_ids=\(AppLog.token(snapshot.panes.map { String($0.pane.pane) }.joined(separator: ",")))"
                        + " saved_at_unix=\(Int(snapshot.savedAt.timeIntervalSince1970))"
                )
            } else {
                log.event("snapshot none")
            }
        } catch {
            log.event("snapshot load-error \(AppLog.oneLine(String(describing: error)))")
        }
        return cache
    }
}
