@preconcurrency import IWezCoreSwift
import Foundation
import IWezModel
import Synchronization

// The only module that sees the generated bindings (DESIGN §4.8). IWezModel mirrors most UniFFI
// records under the same names, so every shared name is module-qualified in this file.

// MARK: - Host names for the log

/// Host record id → alias, for log lines. The app refreshes it whenever the host records change.
final class HostAliasBook: Sendable {
    private let aliases = Mutex<[String: String]>([:])

    func update(_ records: [HostRecord]) {
        let map = Dictionary(records.map { ($0.id.uuidString, $0.alias) }, uniquingKeysWith: { _, last in last })
        aliases.withLock { $0 = map }
    }

    func alias(for hostID: String) -> String? {
        aliases.withLock { $0[hostID] }
    }
}

/// How one host is named in log lines: its alias, or its SSH host while the alias is unknown.
struct HostLogName: Sendable {
    let hostID: String
    let sshHost: String
    let book: HostAliasBook

    var alias: String { AppLog.token(book.alias(for: hostID) ?? sshHost) }
}

// MARK: - Factory

/// The app's `HostCoreFactory`: one `MuxHost` per `HostActor`, all signing with the device key, or,
/// when the key could not be loaded, with a signer that has no public key. The core then stops every
/// connection and test at authentication, and the factory reports why: "no device key: <reason>".
final class CoreHostFactory: HostCoreFactory {
    private let signer: any IWezCoreSwift.SshSigner
    /// "no device key: <reason>" when the device key could not be loaded, else nil.
    private let missingKey: String?
    private let aliases: HostAliasBook
    private let log: AppLog
    /// The `openPane` launch option, repeated on each host's config line.
    private let openPane: UInt64?

    init(deviceKey: Result<DeviceKey, any Error>, aliases: HostAliasBook, log: AppLog, openPane: UInt64?) {
        switch deviceKey {
        case let .success(key):
            signer = DeviceKeySigner(key: key, log: log)
            missingKey = nil
        case let .failure(error):
            let reason = "no device key: \(String(describing: error))"
            signer = MissingKeySigner(reason: reason)
            missingKey = reason
        }
        self.aliases = aliases
        self.log = log
        self.openPane = openPane
    }

    /// `core_info()`: the core's version, codec and dependency versions.
    static var coreInfo: String { IWezCoreSwift.coreInfo() }

    func makeHost(config: HostConnectionConfig, events: HostEventSink) -> any HostCore {
        let name = HostLogName(hostID: config.hostID, sshHost: config.sshHost, book: aliases)
        log.event(
            "config host=\(name.alias) id=\(config.hostID) ssh_host=\(config.sshHost) lan_host=\(AppLog.token(config.lanHost))"
                + " port=\(config.port) user=\(AppLog.token(config.user)) socket=\(AppLog.token(config.socketPath))"
                + " pinned=\(config.pinnedHostKey ?? "none") exec_fallback=\(config.execWeztermPath ?? "off")"
                + " pdu_trace=\(config.pduTracePath ?? "none") open_pane=\(openPane.map(String.init) ?? "none")"
        )
        let observer = HostEventForwarder(events: events, name: name, log: log, missingKey: missingKey)
        let muxHost = MuxHost(config: HostConfig(config), signer: signer, observer: observer)
        return CoreHost(muxHost: muxHost, events: events, name: name, log: log)
    }

    func testConnection(config: HostConnectionConfig) async -> IWezModel.TestResult {
        let name = HostLogName(hostID: config.hostID, sshHost: config.sshHost, book: aliases)
        log.event("test start host=\(name.alias) ssh_host=\(config.sshHost) port=\(config.port)")
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<IWezModel.TestResult, Never>) in
            IWezCoreSwift.testConnection(
                config: HostConfig(config), signer: signer,
                observer: OneShotResult(continuation, fallback: .failed(stage: "core", reason: "the core ended the test without a result"))
            )
        }
        log.event("test result host=\(name.alias) \(AppLog.oneLine(String(describing: result)))")
        // Without a device key the core fails at authentication, parsing the empty public key.
        if let missingKey, case .failed(stage: "auth", reason: _) = result {
            return .failed(stage: "auth", reason: missingKey)
        }
        return result
    }
}

// MARK: - Host and subscriptions

/// `HostCore` over one `MuxHost`. Every method returns at once; results arrive on the host's sink.
final class CoreHost: HostCore {
    private let muxHost: MuxHost
    private let events: HostEventSink
    private let name: HostLogName
    private let log: AppLog

    init(muxHost: MuxHost, events: HostEventSink, name: HostLogName, log: AppLog) {
        self.muxHost = muxHost
        self.events = events
        self.name = name
        self.log = log
    }

    func connect() { muxHost.connect() }
    func resume() { muxHost.resume() }
    func networkChanged() { muxHost.networkChanged() }
    func disconnect() { muxHost.disconnect() }
    func markSeen(pane: UInt64) { muxHost.markSeen(pane: pane) }
    func requestImage(pane: UInt64, id: UInt64) { muxHost.requestImage(pane: pane, id: id) }

    func armInput(pane: UInt64, reason: String) {
        log.event("input-arm host=\(name.alias) pane=\(pane) reason=\(AppLog.token(reason))")
        muxHost.armInput(pane: pane)
    }

    func disarmInput(pane: UInt64, reason: String) {
        log.event("input-disarm host=\(name.alias) pane=\(pane) reason=\(AppLog.token(reason))")
        muxHost.disarmInput(pane: pane)
    }

    func disarmAllInput(reason: String) {
        log.event("input-disarm host=\(name.alias) pane=all reason=\(AppLog.token(reason))")
        muxHost.disarmAllInput()
    }

    /// Image paste (§10.5): uploads over the host's SSH connection; the file's bytes are never
    /// logged, only their count and the outcome.
    func upload(_ data: Data, fileName: String, directory: String) async -> UploadOutcome {
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<UploadResult, Never>) in
            muxHost.uploadFile(
                directory: directory, fileName: fileName, data: data,
                observer: OneShotResult(
                    continuation, fallback: UploadResult(ok: false, path: "", message: "the core ended the upload without a result")))
        }
        log.event(
            "upload host=\(name.alias) bytes=\(data.count) ok=\(AppLog.flag(result.ok))"
                + (result.ok ? "" : " reason=\(AppLog.oneLine(result.message))"))
        return result.ok ? .uploaded(path: result.path) : .failed(message: result.message)
    }

    /// §4.9 browser login: the host's loopback forward of `ports`. Its events (no forwarded bytes)
    /// are logged by the core on `onSshEvent`, so the bridge logs only the start.
    func forwardLoopback(
        ports: [UInt16], events: @escaping @Sendable (IWezModel.LoopbackForwardEvent) -> Void
    ) -> any LoopbackForwardHandle {
        log.event("forward-start host=\(name.alias) ports=\(ports.map(String.init).joined(separator: ","))")
        let forward = muxHost.forwardLoopback(
            ports: ports, observer: LoopbackForwardEventForwarder(events: events))
        return CoreLoopbackForward(forward: forward)
    }

    /// Places (§7.12): runs the host's places program over the host's SSH connection; its output
    /// is never logged, only its size and the outcome.
    func listPlaces(program: String) async -> PlacesOutcome {
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<PlacesResult, Never>) in
            muxHost.listPlaces(
                program: program,
                observer: OneShotResult(
                    continuation, fallback: PlacesResult(ok: false, output: "", message: "the core ended the places run without a result")))
        }
        log.event(
            "places host=\(name.alias) bytes=\(result.output.utf8.count) ok=\(AppLog.flag(result.ok))"
                + (result.ok ? "" : " reason=\(AppLog.oneLine(result.message))"))
        return result.ok ? .listed(output: result.output) : .failed(message: result.message)
    }

    // Keystrokes are never logged (they can carry secrets); one-shot sends log their item count.
    func send(_ item: IWezModel.InputItem, pane: UInt64) -> Bool {
        muxHost.sendInput(pane: pane, item: IWezCoreSwift.InputItem(item))
    }

    func sendOnce(_ items: [IWezModel.InputItem], pane: UInt64) -> Bool {
        let queued = muxHost.sendInputOnce(pane: pane, items: items.map { IWezCoreSwift.InputItem($0) })
        log.event("input-once host=\(name.alias) pane=\(pane) items=\(items.count) queued=\(AppLog.flag(queued))")
        return queued
    }

    func perform(_ action: PaneAction) -> UInt64 {
        let id: UInt64
        switch action {
        case let .spawnTab(windowID, workspace, cwd, cols, rows):
            id = muxHost.spawnTab(windowId: windowID, workspace: workspace, cwd: cwd, cols: cols, rows: rows)
        case let .spawnWorkspace(workspace, cwd, cols, rows):
            id = muxHost.spawnWorkspace(workspace: workspace, cwd: cwd, cols: cols, rows: rows)
        case let .split(pane, direction):
            id = muxHost.splitPane(pane: pane, direction: direction == .right ? .right : .down)
        case let .killPane(pane):
            id = muxHost.killPane(pane: pane)
        case let .renameTab(tabID, title):
            id = muxHost.renameTab(tabId: tabID, title: title)
        case let .renameWorkspace(old, new):
            id = muxHost.renameWorkspace(old: old, new: new)
        case let .showOnDesktop(pane):
            id = muxHost.showOnDesktop(pane: pane)
        case let .resizeToPhone(tabID, pane, cols, rows):
            id = muxHost.resizeToPhone(tabId: tabID, pane: pane, cols: cols, rows: rows)
        case let .restorePaneSize(tabID, pane):
            id = muxHost.restorePaneSize(tabId: tabID, pane: pane)
        }
        log.event("action host=\(name.alias) id=\(id) \(action.logFields)")
        return id
    }

    func subscribe(pane: UInt64, lod: IWezModel.Lod, maxHz: Float) -> any PaneSubscriptionHandle {
        log.event("subscribe host=\(name.alias) pane=\(pane) lod=\(lod.logName) max_hz=\(maxHz)")
        let sink = PaneFrameForwarder(pane: pane, events: events, name: name, log: log)
        let subscription = muxHost.subscribe(pane: pane, lod: IWezCoreSwift.Lod(lod), maxHz: maxHz, sink: sink)
        return CorePaneSubscription(subscription: subscription, pane: pane, name: name, log: log)
    }
}

/// One `PaneSubscription`; releasing it cancels the subscription.
final class CorePaneSubscription: PaneSubscriptionHandle {
    private let subscription: PaneSubscription
    private let pane: UInt64
    private let name: HostLogName
    private let log: AppLog
    private let cancelled = Mutex(false)

    init(subscription: PaneSubscription, pane: UInt64, name: HostLogName, log: AppLog) {
        self.subscription = subscription
        self.pane = pane
        self.name = name
        self.log = log
    }

    deinit {
        cancel()
    }

    func update(lod: IWezModel.Lod, maxHz: Float) {
        log.event("subscribe-update host=\(name.alias) pane=\(pane) lod=\(lod.logName) max_hz=\(maxHz)")
        subscription.update(lod: IWezCoreSwift.Lod(lod), maxHz: maxHz)
    }

    func fetchScrollback(beforeRow: Int64, count: UInt16) {
        subscription.fetchScrollback(beforeRow: beforeRow, count: count)
    }

    func cancel() {
        let first = cancelled.withLock { cancelled -> Bool in
            defer { cancelled = true }
            return !cancelled
        }
        guard first else { return }
        log.event("unsubscribe host=\(name.alias) pane=\(pane)")
        subscription.cancel()
    }
}

/// One `LoopbackForward`; releasing it stops the forward too.
final class CoreLoopbackForward: LoopbackForwardHandle {
    private let forward: IWezCoreSwift.LoopbackForward

    init(forward: IWezCoreSwift.LoopbackForward) {
        self.forward = forward
    }

    func stop() {
        forward.stop()
    }
}

// MARK: - Callbacks

/// The host's `HostObserver`. The core calls it sequentially from the host's one delivery task
/// (§4.8); each call converts the value and yields it synchronously into the host's sink, with no
/// `Task` hop, so `HostActor` sees the core's order.
final class HostEventForwarder: IWezCoreSwift.HostObserver {
    private let events: HostEventSink
    private let name: HostLogName
    private let log: AppLog
    /// "no device key: <reason>": replaces the core's `authFailed` reason, which without a device
    /// key is always its failure to parse the signer's empty public key.
    private let missingKey: String?

    init(events: HostEventSink, name: HostLogName, log: AppLog, missingKey: String?) {
        self.events = events
        self.name = name
        self.log = log
        self.missingKey = missingKey
    }

    func onState(state: HostState) {
        log.event("state host=\(name.alias) \(state.logFields)")
        if let missingKey, case .authFailed = state {
            events.yield(.state(.authFailed(reason: missingKey)))
        } else {
            events.yield(.state(HostConnectionState(state)))
        }
    }

    func onModel(generation: UInt64, workspaces: [IWezCoreSwift.MuxWorkspace]) {
        let converted = workspaces.map { IWezModel.MuxWorkspace($0) }
        let panes = converted.flatMap { $0.tabs.flatMap(\.panes) }.map(\.paneID)
        let tabs = converted.reduce(0) { $0 + $1.tabs.count }
        log.event(
            "model host=\(name.alias) generation=\(generation) workspaces=\(converted.count) tabs=\(tabs)"
                + " panes=\(panes.map(String.init).joined(separator: ","))"
        )
        events.yield(.model(generation: generation, workspaces: converted))
    }

    func onTitle(pane: UInt64, title: String) {
        events.yield(.title(pane: pane, title: title))
    }

    func onActivity(activity: IWezCoreSwift.PaneActivity) {
        let converted = IWezModel.PaneActivity(activity)
        log.event(
            "activity host=\(name.alias) pane=\(converted.pane) bell=\(AppLog.flag(converted.bell))"
                + " notification=\(AppLog.token(converted.notification)) progress=\(converted.progress.logName)"
                + " new_output=\(AppLog.flag(converted.newOutput))"
        )
        events.yield(.activity(converted))
    }

    func onMarksDropped() {
        log.event("marks-dropped host=\(name.alias)")
        events.yield(.marksDropped)
    }

    func onAlert(alert: IWezCoreSwift.PaneAlert) {
        let converted = IWezModel.PaneAlert(alert)
        log.event("alert host=\(name.alias) pane=\(converted.pane) kind=\(converted.kind.logName)")
        events.yield(.alert(converted))
    }

    func onOpenUrl(request: IWezCoreSwift.OpenUrlRequest) {
        let ports = request.callbackPorts
        log.event(
            "open-url host=\(name.alias) pane=\(request.pane) url_host=\(AppLog.token(URL(string: request.url)?.host()))"
                + " ports=\(ports.isEmpty ? "-" : ports.map(String.init).joined(separator: ","))")
        events.yield(.openURL(OpenURLRequest(pane: request.pane, tsMs: request.tsMs, url: request.url, callbackPorts: ports)))
    }

    func onPalette(palette: IWezCoreSwift.PanePalette) {
        log.event("palette host=\(name.alias) pane=\(palette.pane) colors=\(palette.colors.count)")
        events.yield(.palette(pane: palette.pane, palette: IWezModel.PanePalette(palette)))
    }

    func onLinks(pane: UInt64, links: [IWezCoreSwift.PaneLink]) {
        events.yield(.links(pane: pane, links: links.map { IWezModel.PaneLink(id: $0.id, url: $0.url) }))
    }

    /// An image's pixels are never logged, only their kind and size.
    func onImage(pane: UInt64, image: IWezCoreSwift.PaneImage) {
        let content: IWezModel.TerminalImage.Content
        switch image.content {
        case let .rgba(width, height, frames):
            content = .rgba(
                width: width, height: height,
                frames: frames.map { IWezModel.TerminalImage.Frame(rgba: $0.rgba, durationMs: $0.durationMs) })
            log.event("image host=\(name.alias) pane=\(pane) id=\(image.id) rgba=\(width)x\(height) frames=\(frames.count)")
        case let .encoded(bytes):
            content = .encoded(bytes)
            log.event("image host=\(name.alias) pane=\(pane) id=\(image.id) encoded_bytes=\(bytes.count)")
        case let .unavailable(reason):
            content = .unavailable(reason: reason)
            log.event("image host=\(name.alias) pane=\(pane) id=\(image.id) unavailable reason=\(AppLog.token(reason))")
        }
        events.yield(.image(pane: pane, image: IWezModel.TerminalImage(id: image.id, content: content)))
    }

    func onPaneGone(pane: UInt64) {
        log.event("pane-gone host=\(name.alias) pane=\(pane)")
        events.yield(.paneGone(pane: pane))
    }

    func onWarning(message: String) {
        log.event("warning host=\(name.alias) \(AppLog.oneLine(message))")
        events.yield(.warning(message))
    }

    func onIngest(sample: IWezCoreSwift.IngestSample) {
        events.yield(.ingest(IWezModel.IngestSample(sample)))
    }

    func onResume(outcome: IWezCoreSwift.ResumeOutcome) {
        let converted = IWezModel.ResumeOutcome(outcome)
        log.event("resume host=\(name.alias) \(converted.logFields)")
        events.yield(.resume(converted))
    }

    func onSshEvent(message: String) {
        log.event("ssh host=\(name.alias) \(AppLog.oneLine(message))")
        events.yield(.sshEvent(message))
    }

    func onActionResult(result: IWezCoreSwift.ActionResult) {
        log.event(
            "action-result host=\(name.alias) id=\(result.id) ok=\(AppLog.flag(result.ok))"
                + " pane=\(result.paneId.map(String.init) ?? "-") tab=\(result.tabId.map(String.init) ?? "-")"
                + " window=\(result.windowId.map(String.init) ?? "-") message=\(AppLog.token(result.message))"
        )
        events.yield(.actionResult(IWezModel.ActionResult(
            id: result.id, ok: result.ok, message: result.message, paneID: result.paneId, tabID: result.tabId,
            windowID: result.windowId)))
    }
}

/// One subscription's `FrameSink`: yields each PaneFrame synchronously into the host's sink and
/// logs `frame pane=<id> n=<frames so far>` at most once per second.
final class PaneFrameForwarder: IWezCoreSwift.FrameSink {
    private struct Counter {
        var frames = 0
        var lastLogged: ContinuousClock.Instant?
    }

    private let pane: UInt64
    private let events: HostEventSink
    private let name: HostLogName
    private let log: AppLog
    private let counter = Mutex(Counter())

    init(pane: UInt64, events: HostEventSink, name: HostLogName, log: AppLog) {
        self.pane = pane
        self.events = events
        self.name = name
        self.log = log
    }

    func onFrame(frame: Data) {
        events.yield(.frame(pane: pane, bytes: frame))
        let now = ContinuousClock.now
        let due = counter.withLock { counter -> Int? in
            counter.frames += 1
            if let last = counter.lastLogged, now - last < .seconds(1) { return nil }
            counter.lastLogged = now
            return counter.frames
        }
        if let due {
            log.event("frame pane=\(pane) n=\(due) host=\(name.alias) bytes=\(frame.count)")
        }
    }
}

/// One forward's `LoopbackForwardObserver`: hands each event to the caller's closure, from the
/// core's runtime.
final class LoopbackForwardEventForwarder: IWezCoreSwift.LoopbackForwardObserver {
    private let events: @Sendable (IWezModel.LoopbackForwardEvent) -> Void

    init(events: @escaping @Sendable (IWezModel.LoopbackForwardEvent) -> Void) {
        self.events = events
    }

    func onForwardEvent(event: IWezCoreSwift.LoopbackForwardEvent) {
        switch event {
        case let .listening(addresses): events(.listening(addresses: addresses))
        case let .failed(reason): events(.failed(reason: reason))
        case .served: events(.served)
        case let .ended(reason): events(.ended(reason: reason))
        }
    }
}

/// Resumes a waiting core call (`testConnection`, `upload`, `listPlaces`) exactly once: with the
/// core's result, or, when the core releases the observer without reporting one, with `fallback`.
final class OneShotResult<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Value, Never>?>
    private let fallback: Value

    init(_ continuation: CheckedContinuation<Value, Never>, fallback: Value) {
        self.continuation = Mutex(continuation)
        self.fallback = fallback
    }

    deinit {
        resume(fallback)
    }

    fileprivate func resume(_ value: Value) {
        let continuation = continuation.withLock { continuation in
            defer { continuation = nil }
            return continuation
        }
        continuation?.resume(returning: value)
    }
}

extension OneShotResult: IWezCoreSwift.TestObserver where Value == IWezModel.TestResult {
    func onResult(result: IWezCoreSwift.TestResult) {
        resume(IWezModel.TestResult(result))
    }
}

extension OneShotResult: IWezCoreSwift.UploadObserver where Value == UploadResult {
    func onUploadResult(result: UploadResult) {
        resume(result)
    }
}

extension OneShotResult: IWezCoreSwift.PlacesObserver where Value == PlacesResult {
    func onPlacesResult(result: PlacesResult) {
        resume(result)
    }
}

// MARK: - Signers

/// The device key as the core's `SshSigner` (§6.3). The core awaits `sign` on its runtime threads;
/// the signature is computed off the main actor.
final class DeviceKeySigner: IWezCoreSwift.SshSigner {
    private let key: DeviceKey
    private let log: AppLog

    init(key: DeviceKey, log: AppLog) {
        self.key = key
        self.log = log
    }

    func publicKeySec1() -> Data { key.publicKeySEC1 }

    func sign(data: Data) async throws -> Data {
        let started = ContinuousClock.now
        do {
            let signature = try await key.sign(data)
            log.event(
                "signer sign bytes=\(data.count) ms=\(AppLog.milliseconds(ContinuousClock.now - started)) kind=\(key.kind.rawValue)"
            )
            return signature
        } catch {
            log.event("signer sign-error kind=\(key.kind.rawValue) \(AppLog.oneLine(String(describing: error)))")
            throw SignerError.Failed(message: String(describing: error))
        }
    }
}

/// The signer when the device key could not be loaded or created. It has no public key, so the core
/// fails authentication before it ever asks for a signature; `CoreHostFactory` reports `reason`.
final class MissingKeySigner: IWezCoreSwift.SshSigner {
    private let reason: String

    init(reason: String) {
        self.reason = reason
    }

    func publicKeySec1() -> Data { Data() }

    func sign(data: Data) async throws -> Data {
        throw SignerError.Failed(message: reason)
    }
}

// MARK: - Conversions

extension HostConfig {
    init(_ config: HostConnectionConfig) {
        self.init(
            hostId: config.hostID, sshHost: config.sshHost, lanHost: config.lanHost, port: config.port,
            user: config.user, pinnedHostKey: config.pinnedHostKey, socketPath: config.socketPath,
            execWeztermPath: config.execWeztermPath, pduTracePath: config.pduTracePath,
            clientName: config.clientName
        )
    }
}

extension IWezCoreSwift.InputItem {
    init(_ item: IWezModel.InputItem) {
        switch item {
        case let .key(key, modifiers):
            self = .key(key: IWezCoreSwift.KeyName(key), mods: IWezCoreSwift.KeyMods(modifiers))
        case let .paste(text):
            self = .paste(text: text)
        case let .write(data):
            self = .write(data: data)
        case let .wheel(direction, column, row, modifiers):
            self = .wheel(
                direction: direction == .up ? .up : .down, column: column, row: row,
                mods: IWezCoreSwift.KeyMods(modifiers))
        }
    }
}

extension IWezCoreSwift.KeyName {
    init(_ key: TerminalKeyName) {
        switch key {
        case let .character(text): self = .char(text: text)
        case .enter: self = .enter
        case .tab: self = .tab
        case .backspace: self = .backspace
        case .escape: self = .escape
        case .delete: self = .delete
        case .insert: self = .insert
        case .home: self = .home
        case .end: self = .end
        case .pageUp: self = .pageUp
        case .pageDown: self = .pageDown
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case let .function(n): self = .function(n: n)
        }
    }
}

extension IWezCoreSwift.KeyMods {
    init(_ modifiers: TerminalKeyModifiers) {
        self.init(
            shift: modifiers.contains(.shift), ctrl: modifiers.contains(.control), alt: modifiers.contains(.option),
            sup: modifiers.contains(.command))
    }
}

extension PaneAction {
    /// `kind=<name>` and the action's ids; names and paths are left out of the log.
    fileprivate var logFields: String {
        switch self {
        case let .spawnTab(windowID, _, cwd, cols, rows):
            "kind=spawn-tab window=\(windowID) cwd=\(AppLog.flag(cwd != nil)) size=\(cols)x\(rows)"
        case let .spawnWorkspace(_, cwd, cols, rows):
            "kind=spawn-workspace cwd=\(AppLog.flag(cwd != nil)) size=\(cols)x\(rows)"
        case let .split(pane, direction):
            "kind=split pane=\(pane) direction=\(direction == .right ? "right" : "down")"
        case let .killPane(pane):
            "kind=kill-pane pane=\(pane)"
        case let .renameTab(tabID, _):
            "kind=rename-tab tab=\(tabID)"
        case .renameWorkspace:
            "kind=rename-workspace"
        case let .showOnDesktop(pane):
            "kind=show-on-desktop pane=\(pane)"
        case let .resizeToPhone(tabID, pane, cols, rows):
            "kind=resize-to-phone tab=\(tabID) pane=\(pane) size=\(cols)x\(rows)"
        case let .restorePaneSize(tabID, pane):
            "kind=restore-pane-size tab=\(tabID) pane=\(pane)"
        }
    }
}

extension IWezCoreSwift.Lod {
    init(_ lod: IWezModel.Lod) {
        switch lod {
        case .full: self = .full
        case .thumb: self = .thumb
        }
    }
}

extension IWezModel.Lod {
    fileprivate var logName: String {
        switch self {
        case .full: "full"
        case .thumb: "thumb"
        }
    }
}

extension HostConnectionState {
    init(_ state: HostState) {
        switch state {
        case let .connecting(attempt, via):
            self = .connecting(attempt: attempt, via: via)
        case let .live(weztermVersion, codec, via, transport, connectMs):
            self = .live(weztermVersion: weztermVersion, codec: codec, via: via, transport: transport, connectMs: connectMs)
        case let .offline(reason, sinceUnixMs, willRetry, tailscaleDown):
            self = .offline(reason: reason, sinceUnixMs: sinceUnixMs, willRetry: willRetry, tailscaleDown: tailscaleDown)
        case let .codecMismatch(serverVersion, clientVersion):
            self = .codecMismatch(server: serverVersion, client: clientVersion)
        case let .hostKeyUnknown(host, port, offered):
            self = .hostKeyUnknown(host: host, port: port, offered: offered)
        case let .hostKeyMismatch(host, port, expected, offered):
            self = .hostKeyMismatch(host: host, port: port, expected: expected, offered: offered)
        case let .authFailed(reason):
            self = .authFailed(reason: reason)
        case .closed:
            self = .closed
        }
    }
}

extension HostState {
    /// `live …`, `connecting …`, …; free-text reasons go last.
    fileprivate var logFields: String {
        switch self {
        case let .connecting(attempt, via):
            "connecting attempt=\(attempt) via=\(via)"
        case let .live(weztermVersion, codec, via, transport, connectMs):
            "live wezterm=\(AppLog.token(weztermVersion)) codec=\(codec) via=\(via) transport=\(AppLog.token(transport))"
                + " connect_ms=\(String(format: "%.1f", connectMs))"
        case let .offline(reason, sinceUnixMs, willRetry, tailscaleDown):
            "offline since_unix_ms=\(sinceUnixMs) will_retry=\(AppLog.flag(willRetry))"
                + " tailscale_down=\(AppLog.flag(tailscaleDown)) reason=\(AppLog.oneLine(reason))"
        case let .codecMismatch(serverVersion, clientVersion):
            "codec_mismatch server=\(serverVersion) client=\(clientVersion)"
        case let .hostKeyUnknown(host, port, offered):
            "host_key_unknown host_name=\(host) port=\(port) offered=\(offered)"
        case let .hostKeyMismatch(host, port, expected, offered):
            "host_key_mismatch host_name=\(host) port=\(port) expected=\(expected) offered=\(offered)"
        case let .authFailed(reason):
            "auth_failed reason=\(AppLog.oneLine(reason))"
        case .closed:
            "closed"
        }
    }
}

extension IWezModel.MuxWorkspace {
    init(_ workspace: IWezCoreSwift.MuxWorkspace) {
        self.init(name: workspace.name, tabs: workspace.tabs.map { IWezModel.MuxTab($0) })
    }
}

extension IWezModel.MuxTab {
    init(_ tab: IWezCoreSwift.MuxTab) {
        self.init(tabID: tab.tabId, windowID: tab.windowId, title: tab.title, panes: tab.panes.map { IWezModel.MuxPane($0) })
    }
}

extension IWezModel.MuxPane {
    init(_ pane: IWezCoreSwift.MuxPane) {
        self.init(
            paneID: pane.paneId, title: pane.title, cwd: pane.cwd, cols: pane.cols, rows: pane.rows,
            left: pane.left, top: pane.top, isActive: pane.isActive, isZoomed: pane.isZoomed
        )
    }
}

extension IWezModel.PanePalette {
    init(_ palette: IWezCoreSwift.PanePalette) {
        self.init(
            fg: palette.fg, bg: palette.bg, cursorFg: palette.cursorFg, cursorBg: palette.cursorBg,
            cursorBorder: palette.cursorBorder, selectionFg: palette.selectionFg, selectionBg: palette.selectionBg,
            colors: palette.colors
        )
    }
}

extension IWezModel.PaneProgress {
    init(_ progress: IWezCoreSwift.PaneProgress) {
        switch progress {
        case .none: self = IWezModel.PaneProgress.none
        case let .percent(value): self = .percent(value)
        case let .error(value): self = .error(value)
        case .indeterminate: self = .indeterminate
        }
    }

    /// `none`, `percent:N`, `error:N` or `indeterminate`.
    fileprivate var logName: String {
        switch self {
        case .none: "none"
        case let .percent(value): "percent:\(value)"
        case let .error(value): "error:\(value)"
        case .indeterminate: "indeterminate"
        }
    }
}

extension IWezModel.PaneActivity {
    init(_ activity: IWezCoreSwift.PaneActivity) {
        self.init(
            pane: activity.pane, bell: activity.bell, notification: activity.notification,
            progress: IWezModel.PaneProgress(activity.progress), newOutput: activity.newOutput
        )
    }
}

extension IWezModel.AlertKind {
    init(_ kind: IWezCoreSwift.AlertKind) {
        switch kind {
        case .bell: self = .bell
        case let .notification(title, body): self = .notification(title: title, body: body)
        case let .progress(progress): self = .progress(IWezModel.PaneProgress(progress))
        }
    }

    fileprivate var logName: String {
        switch self {
        case .bell: "bell"
        case .notification: "notification"
        case let .progress(progress): "progress:\(progress.logName)"
        }
    }
}

extension IWezModel.PaneAlert {
    init(_ alert: IWezCoreSwift.PaneAlert) {
        self.init(pane: alert.pane, tsMs: alert.tsMs, kind: IWezModel.AlertKind(alert.kind))
    }
}

extension IWezModel.IngestSample {
    init(_ sample: IWezCoreSwift.IngestSample) {
        self.init(
            bytesPerS: sample.bytesPerS, messagesPerS: sample.messagesPerS, tcpBytesPerS: sample.tcpBytesPerS,
            topPanes: sample.topPanes.map { IWezModel.IngestPane(pane: $0.pane, bytesPerS: $0.bytesPerS) }
        )
    }
}

extension IWezModel.ResumeOutcome {
    init(_ outcome: IWezCoreSwift.ResumeOutcome) {
        switch outcome {
        case let .alive(rttMs): self = .alive(rttMs: rttMs)
        case let .reconnecting(reason): self = .reconnecting(reason: reason)
        case .connecting: self = .connecting
        }
    }

    fileprivate var logFields: String {
        switch self {
        case let .alive(rttMs): "outcome=alive rtt_ms=\(String(format: "%.1f", rttMs))"
        case let .reconnecting(reason): "outcome=reconnecting reason=\(AppLog.oneLine(reason))"
        case .connecting: "outcome=connecting"
        }
    }
}

extension IWezModel.TestResult {
    init(_ result: IWezCoreSwift.TestResult) {
        switch result {
        case let .ok(weztermVersion, codec, via, transport, hostKey, connectMs, panes):
            self = .ok(
                weztermVersion: weztermVersion, codec: codec, via: via, transport: transport,
                hostKey: hostKey, connectMs: connectMs, panes: panes
            )
        case let .hostKeyUnknown(host, port, offered):
            self = .hostKeyUnknown(host: host, port: port, offered: offered)
        case let .hostKeyMismatch(host, port, expected, offered):
            self = .hostKeyMismatch(host: host, port: port, expected: expected, offered: offered)
        case let .codecMismatch(serverVersion, clientVersion):
            self = .codecMismatch(server: serverVersion, client: clientVersion)
        case let .failed(stage, reason):
            self = .failed(stage: stage, reason: reason)
        }
    }
}
