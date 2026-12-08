import Foundation

/// One change a `HostActor` hands to the main-actor stores. A batch is applied in order in one
/// main-actor turn.
enum StoreChange: Sendable {
    case state(HostConnectionState, date: Date)
    case model(generation: UInt64, workspaces: [MuxWorkspace])
    case title(pane: UInt64, title: String)
    case activity(PaneActivity)
    case marksDropped
    case markSeen(pane: UInt64)
    case banner(pane: UInt64, title: String?, body: String, date: Date)
    case openURL(OpenURLRequest)
    case palette(pane: UInt64, palette: PanePalette)
    case paneGone(pane: UInt64)
    case ingest(IngestSample)
    case resume(ResumeOutcome, date: Date)
    case log(IngestStore.LogEntry.Kind, message: String, date: Date)
    /// Events the Swift side dropped, reported as a host warning.
    case shed(ShedCounts, date: Date)
    case viewed(pane: UInt64)
    case actionResult(ActionResult, date: Date)
}

/// The most recently viewed panes, newest first, at most `limit`.
public struct RecentPanes: Sendable, Hashable {
    public let limit: Int
    public private(set) var panes: [PaneRef] = []

    public init(limit: Int) {
        self.limit = limit
    }

    public mutating func note(_ pane: PaneRef) {
        panes.removeAll { $0 == pane }
        panes.insert(pane, at: 0)
        if panes.count > limit { panes.removeLast(panes.count - limit) }
    }

    public mutating func remove(_ pane: PaneRef) {
        panes.removeAll { $0 == pane }
    }

    public mutating func removeHosts(notIn keep: Set<UUID>) {
        panes.removeAll { !keep.contains($0.host) }
    }
}

/// The app's observable stores (§6.1), shared by every scene. `HostActor`s write to them in
/// batches; views read them.
@MainActor
public final class IWezStores {
    public let hosts = HostsStore()
    public let model = ModelStore()
    public let activity = ActivityStore()
    public let alerts = AlertsStore()
    public let ingest = IngestStore()
    public let actions = ActionsStore()
    /// Browser logins panes asked this device for (§4.9).
    public let browserLogins = BrowserLoginStore()
    /// Panes resized to the phone (§10.6); in memory only.
    public let phoneSizes = PhoneSizeStore()
    /// Panes whose rows the snapshot cache keeps (§4.6).
    public internal(set) var recentPanes = RecentPanes(limit: AppSnapshot.paneLimit)
    /// Panes restored from the snapshot cache: palette and renderer rows to show while stale.
    public internal(set) var restoredPanes: [PaneRef: AppSnapshot.Pane] = [:]
    /// Each host's places program list (§7.12).
    public let places = PlacesStore()
    /// What the palette was last looking at (§7.12 "Order").
    public let visits: VisitHistory
    /// Hosts whose first model of this run has pruned the pane visits of earlier runs.
    private var visitsPruned: Set<UUID> = []

    /// - Parameter visits: the app passes one saved in `UserDefaults.standard`; the default keeps
    ///   visits in memory only.
    public init(visits: VisitHistory = VisitHistory()) {
        self.visits = visits
        places.onInvalidOutput = { [ingest] host, message in
            ingest.append(host: host, kind: .warning, message: message, date: Date())
        }
    }

    /// Mirrors the host records: Board order, aliases, "not set up", workspace prefixes, places
    /// programs. Drops every store's data for hosts that no longer exist.
    public func sync(records: [HostRecord]) {
        let keep = Set(records.map(\.id))
        hosts.configure(records: records)
        for record in records { model.setPrefix(record.workspacePrefix, host: record.id) }
        places.configure(records: records)
        model.removeHosts(notIn: keep)
        activity.removeHosts(notIn: keep)
        alerts.removeHosts(notIn: keep)
        ingest.removeHosts(notIn: keep)
        actions.removeHosts(notIn: keep)
        browserLogins.removeHosts(notIn: keep)
        phoneSizes.removeHosts(notIn: keep)
        recentPanes.removeHosts(notIn: keep)
        visits.removeHosts(notIn: keep)
        restoredPanes = restoredPanes.filter { keep.contains($0.key.host) }
        model.finishBatch()
    }

    func apply(host: UUID, changes: [StoreChange]) {
        var modelChanged = false
        for change in changes {
            switch change {
            case let .state(state, date):
                hosts.apply(state: state, host: host, date: date)
                ingest.append(host: host, kind: .state, message: String(describing: state), date: date)
                if case .live = state { places.hostWentLive(host) }
            case let .model(generation, workspaces):
                if model.hosts[host]?.restoredFrom != nil { pruneRestoredPanes(host: host, alive: workspaces) }
                if visitsPruned.insert(host).inserted {
                    // Pane visits saved by an earlier run name panes this mux may no longer have.
                    visits.forgetPanes(host: host, keeping: Set(workspaces.flatMap(\.tabs).flatMap(\.panes).map(\.paneID)))
                }
                model.applyModel(host: host, generation: generation, workspaces: workspaces)
                hosts.clearRestoredSummary(host: host)
                phoneSizes.noteModel(host: host)
                modelChanged = true
            case let .title(pane, title):
                model.applyTitle(host: host, pane: pane, title: title)
            case let .activity(paneActivity):
                activity.apply(paneActivity, host: host)
            case .marksDropped:
                // The mux restarted (§4.7): its pane ids start over, so no pane visit holds.
                activity.clearHost(host)
                visits.forgetPanes(host: host)
            case let .markSeen(pane):
                let ref = PaneRef(host: host, pane: pane)
                activity.clear(ref)
                alerts.dismissAll(for: ref)
            case let .banner(pane, title, body, date):
                alerts.enqueue(pane: PaneRef(host: host, pane: pane), title: title, body: body, date: date)
            case let .openURL(request):
                browserLogins.receive(request, host: host)
            case let .palette(pane, palette):
                model.applyPalette(palette, pane: PaneRef(host: host, pane: pane))
            case let .paneGone(pane):
                let ref = PaneRef(host: host, pane: pane)
                model.removePane(host: host, pane: pane)
                activity.clear(ref)
                alerts.dismissAll(for: ref)
                recentPanes.remove(ref)
                visits.forget(ref)
                restoredPanes[ref] = nil
                phoneSizes.paneGone(ref)
            case let .ingest(sample):
                ingest.apply(sample, host: host)
            case let .resume(outcome, date):
                hosts.apply(resume: outcome, host: host)
                ingest.append(host: host, kind: .resume, message: String(describing: outcome), date: date)
            case let .log(kind, message, date):
                ingest.append(host: host, kind: kind, message: message, date: date)
            case let .shed(counts, date):
                ingest.append(host: host, kind: .warning, message: counts.summary, date: date)
            case let .viewed(pane):
                let ref = PaneRef(host: host, pane: pane)
                recentPanes.note(ref)
                // The batch's earlier models must be shown to find the pane's tab.
                model.finishBatch()
                let location = model.location(of: ref)
                visits.visit(ref, tab: location?.tab.name, workspace: location?.workspace.rawName)
            case let .actionResult(result, date):
                actions.apply(result, host: host, date: date)
                // The phone-size store compares the reply with the shown model, which must include
                // the batch's earlier models: the core sends an unzoom's fresh list before its reply.
                model.finishBatch()
                phoneSizes.apply(result, host: host, hostIsLive: hosts.isLive(host), model: model, actions: actions)
            }
        }
        model.finishBatch()
        if modelChanged { phoneSizes.modelChanged(host: host, model: model, actions: actions) }
        phoneSizes.sendWaitingRestores(host: host, isLive: hosts.isLive(host), model: model, actions: actions)
    }

    /// The first live model after a cold start: drops the restored rows and palettes of the host's
    /// panes it does not list. They closed while the app was away, and the core, with no earlier
    /// model to compare with, never reports them gone.
    private func pruneRestoredPanes(host: UUID, alive workspaces: [MuxWorkspace]) {
        let alive = Set(workspaces.flatMap(\.tabs).flatMap(\.panes).map(\.paneID))
        let isGone = { (ref: PaneRef) in ref.host == host && !alive.contains(ref.pane) }
        restoredPanes = restoredPanes.filter { !isGone($0.key) }
        for ref in recentPanes.panes where isGone(ref) { recentPanes.remove(ref) }
        model.removePalettes(host: host, notIn: alive)
    }
}
