import Foundation
import IWezModel
import IWezRender
import Observation

/// What one terminal screen shows and keeps subscribed (DESIGN §7.3, §7.7, §4.7).
///
/// It is one viewer of the pane's `HostActor` (`show(viewer:panes:)` applies the §7.3 policy over
/// every screen: each shown pane at 10 Hz, its ±1 neighbours at 2 Hz), keeps the feeds of the
/// shown panes and their neighbours open so a page shows rows at once, reports viewing to a
/// `ViewedTracker` so the host clears the pane's marks after 1.5 s, and moves on when the pane
/// closes. Feeds and host calls go through the app's shared `TerminalSnapshotRegistry`.
///
/// `current` is the focused pane: the one input, the header and the commands act on. While the
/// screen shows real splits (§7.7, ``showSplits(_:)``) every split is shown and viewed, and
/// `current` is the focused split; focus is local only (never `SetFocusedPane`, §7.10).
@MainActor
@Observable
final class TerminalSession {
    /// How long "pane closed" shows before the screen pages to a neighbour or goes back.
    private let closedPaneDelay: Duration

    private(set) var current: PaneRef
    /// The direction of the latest page, for the page transition.
    private(set) var lastPageDirection: PageDirection = .next
    /// The pane closed and has no neighbour: the screen goes back to the Board.
    private(set) var wantsDismiss = false
    /// The panes of `current`'s tab shown as real splits (§7.7), `current` among them; empty while
    /// the screen shows `current` alone.
    private(set) var splitPanes: [PaneRef] = []

    @ObservationIgnored private let stores: IWezStores
    @ObservationIgnored private let hostActor: @MainActor (UUID) -> HostActor?
    @ObservationIgnored private let registry: TerminalSnapshotRegistry
    /// The panes whose feeds this screen uses: the shown panes and their neighbours.
    @ObservationIgnored private var usedPanes: [PaneRef] = []
    /// The tab-major sequence the current pane was last seen in; kept after the pane closes.
    @ObservationIgnored private var lastSequence: PaneSequence?
    /// This screen as a viewer of its host (§7.7: several windows share one host).
    @ObservationIgnored private let viewer = ViewerID()
    /// The host told which pane this screen shows.
    @ObservationIgnored private var shownHost: UUID?
    /// The actor of `shownHost` when it was told.
    @ObservationIgnored private var shownActorID: ObjectIdentifier?
    @ObservationIgnored private var isOnScreen = false
    /// The screen's scene is not in the background: its panes are on screen, even while the scene
    /// is inactive (§4.7, §7.8).
    @ObservationIgnored private var isSceneVisible = true
    /// What covers the screen now; the panes under any cover are not viewed (§4.7).
    @ObservationIgnored private var covers: Set<Cover> = []
    @ObservationIgnored private var tracker: ViewedTracker
    @ObservationIgnored private var visiblePanes: Set<PaneRef> = []
    @ObservationIgnored private var trackerPoll: Task<Void, Never>?
    @ObservationIgnored private var closedPaneFollowUp: Task<Void, Never>?

    init(
        pane: PaneRef, stores: IWezStores, hostActor: @escaping @MainActor (UUID) -> HostActor?,
        registry: TerminalSnapshotRegistry, tracker: ViewedTracker = ViewedTracker(),
        closedPaneDelay: Duration = .milliseconds(1200)
    ) {
        current = pane
        self.stores = stores
        self.hostActor = hostActor
        self.registry = registry
        self.tracker = tracker
        self.closedPaneDelay = closedPaneDelay
    }

    /// The feed of the pane on screen.
    var currentFeed: TerminalPaneFeed { feed(for: current) }

    /// The current pane's tab-major sequence (the last one known, once the pane closed).
    var sequence: PaneSequence? {
        stores.model.location(of: current).map { PaneSequence(workspace: $0.workspace) } ?? lastSequence
    }

    /// The panes on screen: every split while real splits show, else `current`.
    var shownPanes: [PaneRef] {
        splitPanes.contains(current) ? splitPanes : [current]
    }

    /// The screen shows `panes` as real splits (§7.7), or `current` alone (empty, or `current` not
    /// among them): the host is told the panes shown, so each split streams at 10 Hz.
    func showSplits(_ panes: [PaneRef]) {
        let panes = panes.contains(current) ? panes : []
        guard panes != splitPanes else { return }
        splitPanes = panes
        sync(showing: true)
    }

    // MARK: Screen lifecycle

    func appear() {
        isOnScreen = true
        sync(showing: true)
    }

    func disappear() {
        isOnScreen = false
        closedPaneFollowUp?.cancel()
        let id = ObjectIdentifier(self)
        for feed in registry.use([], showing: [], by: id) { feed.stopObserving(id) }
        usedPanes = []
        if let host = shownHost {
            let actor = hostActor(host)
            let viewer = viewer
            registry.enqueueHostCall { await actor?.endViewer(viewer) }
        }
        shownHost = nil
        updateVisibility()
    }

    /// The scene became active or inactive (§4.7: viewing needs a foreground scene).
    func setForeground(_ isForeground: Bool) {
        handle(tracker.setForeground(isForeground))
    }

    /// The scene went to the background (`false`) or came back from it: the host counts this
    /// screen's panes as on screen only while the scene is not in the background, for banners
    /// (§7.8) and subscriptions (§7.3), while the app stays open with other windows.
    func setSceneVisible(_ isVisible: Bool) {
        guard isSceneVisible != isVisible else { return }
        isSceneVisible = isVisible
        guard let host = shownHost else { return }
        let actor = hostActor(host)
        let viewer = viewer
        registry.enqueueHostCall { await actor?.setForeground(isVisible, viewer: viewer) }
    }

    /// What can cover the whole screen while it stays mounted underneath.
    enum Cover: Hashable {
        /// The jump palette sheet.
        case palette
        /// The workspace overview (§10.5), a full-screen cover.
        case overview
    }

    /// `cover` started or stopped covering the screen; the panes under any cover are not viewed,
    /// so their marks stay until the user sees them (§4.7, §7.8). The subscriptions stay as they
    /// are, so the panes show at once when the cover goes.
    func setCovered(_ cover: Cover, _ isCovered: Bool) {
        let changed = isCovered ? covers.insert(cover).inserted : covers.remove(cover) != nil
        guard changed else { return }
        updateVisibility()
    }

    /// The host's model changed: the neighbours may have moved.
    func modelChanged() {
        sync(showing: false)
    }

    /// Identity of the current host's `HostActor`. The app replaces a host's actor when its
    /// record changes; reading this in a view tracks that through the app's host lookup.
    var currentHostActorID: ObjectIdentifier? {
        hostActor(current.host).map(ObjectIdentifier.init)
    }

    /// The current host's actor was replaced: reopen the feeds and show the pane on the new one.
    func hostActorChanged() {
        guard isOnScreen, currentHostActorID != shownActorID else { return }
        for ref in usedPanes { feed(for: ref).stop() }
        shownHost = nil
        sync(showing: true)
    }

    // MARK: Navigation

    /// Pages to the next or previous pane in the tab-major sequence (§7.3).
    func page(_ direction: PageDirection) -> PageHaptic? {
        guard let step = sequence?.step(from: current, direction) else { return nil }
        lastPageDirection = direction
        go(to: step.pane)
        return step.crossesTabBoundary ? .boundary : .pane
    }

    /// The header swipe (§7.3): the next or previous workspace across hosts, at its most recently
    /// viewed pane, else its first.
    func switchWorkspace(_ direction: PageDirection) -> PageHaptic? {
        guard let location = stores.model.location(of: current) else { return nil }
        let sequence = WorkspaceSequence(hosts: stores.hosts.order.map { stores.model.workspaces(host: $0) })
        let here = WorkspaceRef(host: location.workspace.host, rawName: location.workspace.rawName)
        guard let target = sequence.step(from: here, direction), let workspace = stores.model.workspace(target) else {
            return nil
        }
        let panes = PaneSequence(workspace: workspace).panes
        guard let pane = stores.recentPanes.panes.first(where: panes.contains) ?? panes.first else { return nil }
        lastPageDirection = direction
        go(to: pane)
        return .boundary
    }

    /// Cmd+Shift+[ / ] and the 2-finger tab swipe (§7.3): the first pane of the previous or next
    /// tab, pushed in from the side the direction names; nil when there is no such tab.
    func pageTab(_ direction: PageDirection) -> PageHaptic? {
        let offset = direction == .next ? 1 : -1
        guard let pane = sequence?.firstPane(ofTabOffset: offset, from: current) else { return nil }
        lastPageDirection = direction
        go(to: pane)
        return .boundary
    }

    func go(to pane: PaneRef) {
        guard pane != current else { return }
        closedPaneFollowUp?.cancel()
        closedPaneFollowUp = nil
        current = pane
        sync(showing: true)
    }

    // MARK: Subscriptions and feeds

    /// The shared feed of `ref`, starting from the snapshot cache's rows when it has them.
    func feed(for ref: PaneRef) -> TerminalPaneFeed {
        registry.feed(for: ref) {
            let restored = stores.restoredPanes[ref]
            let palette = (stores.model.palettes[ref] ?? restored?.palette).map(TerminalPalette.init) ?? .default
            return TerminalPaneFeed(
                ref: ref, restoredStore: restored.flatMap { try? PaneRowStore(snapshot: $0.rows) }, palette: palette,
                registry: registry)
        }
    }

    /// Opens the feeds of the shown panes and their neighbours, closes the others, and tells the
    /// host which panes this screen shows (when `showing`, or when the host changed).
    private func sync(showing: Bool) {
        guard isOnScreen else { return }
        if let location = stores.model.location(of: current) {
            lastSequence = PaneSequence(workspace: location.workspace)
        }
        let id = ObjectIdentifier(self)
        let shown = shownPanes
        var panes = shown
        for ref in shown {
            for neighbour in lastSequence?.neighbours(of: ref) ?? [] where !panes.contains(neighbour) {
                panes.append(neighbour)
            }
        }
        let open = panes.map(feed(for:))
        for feed in registry.use(panes, showing: shown, by: id) { feed.stopObserving(id) }
        usedPanes = panes
        for feed in open {
            feed.observe(id, TerminalPaneFeed.Observer(gone: { [weak self] ref in self?.paneGone(ref) }))
        }

        let host = current.host
        let previousHost = shownHost
        shownHost = host
        let actor = hostActor(host)
        shownActorID = actor.map(ObjectIdentifier.init)
        let previousActor = previousHost.flatMap { $0 != host ? hostActor($0) : nil }
        // Splits are one tab's panes, so all on `current`'s host; the focused one goes first.
        let shownIDs = ([current] + shown.filter { $0 != current }).map(\.pane)
        let announce = showing || previousHost != host
        let viewer = viewer
        let isVisible = isSceneVisible
        registry.enqueueHostCall {
            await previousActor?.endViewer(viewer)
            guard let actor else { return }
            if announce {
                await actor.setForeground(isVisible, viewer: viewer)
                await actor.show(viewer: viewer, panes: shownIDs)
            }
            for feed in open { feed.start(host: actor) }
        }
        updateVisibility()
    }

    // MARK: Closed panes

    private func paneGone(_ ref: PaneRef) {
        guard shownPanes.contains(ref) else { return }
        updateVisibility()
        guard ref == current else { return }
        let delay = closedPaneDelay
        closedPaneFollowUp = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.current == ref else { return }
            // Neighbours can close in the same change (a split tab or a window), so the target is
            // chosen now, from the panes still open.
            if case let (target, direction)? = self.nearestOpenPane(to: ref) {
                self.lastPageDirection = direction
                self.go(to: target)
            } else {
                self.wantsDismiss = true
            }
        }
    }

    /// The pane of the last known sequence nearest to `ref` that is still open, and the direction
    /// to page to it; the next pane wins over the previous one at the same distance.
    private func nearestOpenPane(to ref: PaneRef) -> (PaneRef, PageDirection)? {
        guard let panes = lastSequence?.panes, let index = panes.firstIndex(of: ref) else { return nil }
        for distance in 1..<panes.count {
            for (offset, direction) in [(distance, PageDirection.next), (-distance, .previous)] {
                let candidate = index + offset
                guard panes.indices.contains(candidate) else { continue }
                let pane = panes[candidate]
                let isGone = usedPanes.contains(pane) && feed(for: pane).isGone
                if !isGone, stores.model.location(of: pane) != nil { return (pane, direction) }
            }
        }
        return nil
    }

    // MARK: Viewed tracking (§4.7)

    /// The panes on screen are fully visible while the screen shows them and nothing covers them;
    /// every other pane is not.
    private func updateVisibility() {
        let visible: Set<PaneRef> = isOnScreen && covers.isEmpty ? Set(shownPanes.filter { !feed(for: $0).isGone }) : []
        var events: [ViewedTracker.Event] = []
        for ref in visiblePanes.subtracting(visible) {
            events += tracker.setVisibleFraction(0, for: ref)
        }
        for ref in visible {
            events += tracker.setVisibleFraction(1, for: ref)
        }
        visiblePanes = visible
        handle(events)
    }

    private func handle(_ events: [ViewedTracker.Event]) {
        let viewer = viewer
        for event in events {
            switch event {
            case let .seen(ref):
                let actor = hostActor(ref.host)
                registry.enqueueHostCall { await actor?.markSeen(pane: ref.pane, viewer: viewer) }
            case let .stoppedViewing(ref):
                let actor = hostActor(ref.host)
                registry.enqueueHostCall { await actor?.stoppedViewing(pane: ref.pane, viewer: viewer) }
            }
        }
        trackerPoll?.cancel()
        trackerPoll = nil
        guard let deadline = tracker.nextDeadline else { return }
        trackerPoll = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.handle(self.tracker.poll())
        }
    }
}
