import Foundation
import IWezModel
import Observation

/// What the workspace overview (DESIGN §10.5) shows
/// and keeps subscribed: one workspace of the screen's host, every pane of it as a live
/// mini-render.
///
/// While shown, the overview is one viewer of its host that shows no pane and lists every pane
/// of the workspace as a thumbnail (`HostActor.show(viewer:panes:thumbnails:)`: full detail at
/// 2 Hz), and it uses each pane's shared feed
/// through the app's `TerminalSnapshotRegistry`, as the terminal screen does. A pane with no live
/// frame yet shows its snapshot-cache rows. Leaving the overview ends the viewer and releases the
/// feeds. It only browses: opening a pane shows it on the screen locally (never
/// `SetFocusedPane`, §7.7) and nothing here sends to the mux.
@MainActor
@Observable
final class WorkspaceOverviewModel {
    /// The workspace on display.
    private(set) var workspace: WorkspaceRef
    /// The screen's pane when the overview opened; its card and pane are highlighted.
    private(set) var current: PaneRef

    @ObservationIgnored private let stores: IWezStores
    @ObservationIgnored private let hostActor: @MainActor (UUID) -> HostActor?
    @ObservationIgnored private let registry: TerminalSnapshotRegistry
    @ObservationIgnored private let session: TerminalSession
    @ObservationIgnored private let viewer = ViewerID()
    @ObservationIgnored private var isShown = false
    /// The actor told about the thumbnails.
    @ObservationIgnored private var shownActor: HostActor?

    /// An overview of the workspace of `session`'s pane; ``appear()`` starts it.
    init(
        session: TerminalSession, stores: IWezStores, hostActor: @escaping @MainActor (UUID) -> HostActor?,
        registry: TerminalSnapshotRegistry
    ) {
        self.session = session
        self.stores = stores
        self.hostActor = hostActor
        self.registry = registry
        current = session.current
        workspace = Self.workspaceRef(of: session.current, stores: stores)
    }

    /// The workspace on display as the model has it now; nil once it is gone from its host.
    var shownWorkspace: ShownWorkspace? { stores.model.workspace(workspace) }

    /// The host's workspaces in §7.1 order, for the header's picker.
    var workspaces: [ShownWorkspace] { stores.model.workspaces(host: workspace.host) }

    /// The host's alias for the header.
    var hostAlias: String { stores.hosts.status(of: workspace.host)?.alias ?? "" }

    /// Identity of the host's `HostActor`; the app replaces it when the host's record changes.
    var hostActorID: ObjectIdentifier? { hostActor(workspace.host).map(ObjectIdentifier.init) }

    /// The shared feed of `pane`, starting from the snapshot cache's rows when it has them.
    func feed(for pane: PaneRef) -> TerminalPaneFeed { session.feed(for: pane) }

    /// A tab card's marks, rolled up from its panes (§7.8).
    func marks(for tab: ShownTab) -> ActivityMarks { stores.activity.marks(for: tab) }

    /// One pane's marks (§7.8).
    func marks(for pane: PaneRef) -> ActivityMarks { stores.activity.marks(for: pane) }

    // MARK: Lifecycle

    /// The overview came on screen at the workspace of the screen's pane. It covers the screen, so
    /// the screen's panes stop counting as viewed until it goes (§4.7).
    func appear() {
        isShown = true
        session.setCovered(.overview, true)
        current = session.current
        workspace = Self.workspaceRef(of: current, stores: stores)
        sync()
    }

    /// The overview went away: its viewer ends, its feeds are released and the screen's panes
    /// count as viewed again.
    func disappear() {
        isShown = false
        session.setCovered(.overview, false)
        let id = ObjectIdentifier(self)
        for feed in registry.use([], showing: [], by: id) { feed.stopObserving(id) }
        if let actor = shownActor {
            let viewer = viewer
            registry.enqueueHostCall { await actor.endViewer(viewer) }
        }
        shownActor = nil
    }

    /// The host's model changed: the workspace's panes may have changed.
    func modelChanged() {
        sync()
    }

    /// The host's actor was replaced: list the thumbnails on the new one and reopen the feeds.
    func hostActorChanged() {
        guard isShown, hostActorID != shownActor.map(ObjectIdentifier.init) else { return }
        for pane in shownWorkspace?.panes ?? [] { feed(for: pane.ref).stop() }
        shownActor = nil
        sync()
    }

    // MARK: Browsing

    /// Shows another workspace of the host.
    func select(_ workspace: WorkspaceRef) {
        guard workspace.host == self.workspace.host, workspace != self.workspace else { return }
        self.workspace = workspace
        sync()
    }

    /// The header swipe (`ux.md`: swipe at the top of the overview changes workspace): the next
    /// or previous workspace of the host in §7.1 order, without wrapping.
    func switchWorkspace(_ direction: PageDirection) -> PageHaptic? {
        let all = workspaces
        guard let index = all.firstIndex(where: { $0.rawName == workspace.rawName }) else { return nil }
        let target = direction == .next ? index + 1 : index - 1
        guard all.indices.contains(target) else { return nil }
        select(WorkspaceRef(host: all[target].host, rawName: all[target].rawName))
        return .boundary
    }

    /// A tap on a pane of a card: the screen shows `pane`, locally only.
    func open(_ pane: PaneRef) {
        session.go(to: pane)
    }

    // MARK: Subscriptions and feeds

    /// Uses the feeds of every pane of the workspace on display and lists them as the viewer's
    /// thumbnails.
    private func sync() {
        guard isShown else { return }
        let panes = shownWorkspace?.panes.map(\.ref) ?? []
        let id = ObjectIdentifier(self)
        let open = panes.map(feed(for:))
        for feed in registry.use(panes, showing: [], by: id) { feed.stopObserving(id) }

        let actor = hostActor(workspace.host)
        let previousActor = shownActor.flatMap { $0 !== actor ? $0 : nil }
        shownActor = actor
        let viewer = viewer
        let thumbnails = panes.map(\.pane)
        registry.enqueueHostCall {
            await previousActor?.endViewer(viewer)
            guard let actor else { return }
            if thumbnails.isEmpty {
                await actor.endViewer(viewer)
            } else {
                await actor.show(viewer: viewer, panes: [], thumbnails: thumbnails)
            }
            for feed in open { feed.start(host: actor) }
        }
    }

    private static func workspaceRef(of pane: PaneRef, stores: IWezStores) -> WorkspaceRef {
        let rawName = stores.model.location(of: pane)?.workspace.rawName ?? ""
        return WorkspaceRef(host: pane.host, rawName: rawName)
    }
}
