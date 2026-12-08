import Foundation
import IWezModel
import IWezRender
import Observation

/// One pane's rows for the terminal (DESIGN §4.4, §6.2).
///
/// Consumes the pane's feed from its `HostActor` in order (palette, links, frames, images, gone),
/// decodes each frame and applies it to a `PaneRowStore` off the main actor, and hands every new
/// store state to its observers on the main actor. Images go to the app's image cache
/// (``imageCache``), which the pane's renderers draw from and ask for images through
/// ``requestImage(id:)``. A pane the snapshot cache holds starts from the cached rows (§4.6)
/// until its first live frame, which replaces them.
///
/// `HostActor.paneFeed(pane:)` has one consumer per pane, so every screen shares one feed per
/// pane through ``TerminalSnapshotRegistry``.
@MainActor
@Observable
final class TerminalPaneFeed {
    /// Callbacks of one view or screen using the feed.
    struct Observer {
        /// Every new store state, with what changed since the previous one.
        var rows: (@MainActor (PaneRowStore, PaneRowStore.Changes) -> Void)?
        var palette: (@MainActor (TerminalPalette) -> Void)?
        /// The pane closed on its host.
        var gone: (@MainActor (PaneRef) -> Void)?
    }

    let ref: PaneRef
    /// The rows came from the snapshot cache; no live frame arrived since.
    private(set) var isRestored: Bool
    /// The pane closed on its host.
    private(set) var isGone = false
    /// Rows exist (live or restored).
    private(set) var hasFrame: Bool
    /// The viewport holds no text.
    private(set) var isEmpty: Bool

    @ObservationIgnored private(set) var store: PaneRowStore
    @ObservationIgnored private(set) var palette: TerminalPalette
    @ObservationIgnored private var observers: [ObjectIdentifier: Observer] = [:]
    @ObservationIgnored private let registry: TerminalSnapshotRegistry
    @ObservationIgnored private var host: HostActor?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Identifies the open feed; deliveries from an earlier one are dropped.
    @ObservationIgnored private var generation: UInt64 = 0
    /// The scrollback request sent last, by `beforeRow`, and when.
    @ObservationIgnored private var scrollbackRequest: (beforeRow: Int64, sentAt: ContinuousClock.Instant)?
    /// How long a scrollback request waits for its reply before the same request is sent again.
    /// Replies can be lost (a resubscribe or the app going to the background purges them, and the
    /// host's reply queues drop their oldest entries).
    @ObservationIgnored var scrollbackRetryInterval: Duration = .seconds(3)
    /// Images asked for while no feed was open; asked for once the next feed opens.
    @ObservationIgnored private var pendingImageRequests: Set<UInt64> = []

    init(ref: PaneRef, restoredStore: PaneRowStore?, palette: TerminalPalette, registry: TerminalSnapshotRegistry) {
        self.ref = ref
        let store = restoredStore ?? PaneRowStore()
        self.store = store
        self.palette = palette
        self.registry = registry
        isRestored = restoredStore?.hasFrame == true
        hasFrame = store.hasFrame
        isEmpty = Self.viewportIsEmpty(store)
    }

    /// The app's image cache, which the pane's renderers draw image placements from.
    var imageCache: TerminalImageCache { registry.imageCache }

    func observe(_ id: ObjectIdentifier, _ observer: Observer) {
        observers[id] = observer
    }

    func stopObserving(_ id: ObjectIdentifier) {
        observers[id] = nil
    }

    /// Opens the pane's feed on `host` (the host replays the palette, the links and the frames
    /// since the last FULL frame first). Does nothing while a feed is open. A feed that ended
    /// without the pane closing (another consumer took it over, or the host actor shut down)
    /// can be started again.
    func start(host: HostActor) {
        guard task == nil, !isGone else { return }
        self.host = host
        scrollbackRequest = nil
        generation &+= 1
        let feedGeneration = generation
        let pane = ref.pane
        let initialStore = store
        let initiallyRestored = isRestored
        let pendingImages = pendingImageRequests
        pendingImageRequests.removeAll()
        task = Task.detached(priority: .userInitiated) { [weak self] in
            let events = await host.paneFeed(pane: pane)
            // After the feed opened, so the answers have a consumer.
            for id in pendingImages { await host.requestImage(pane: pane, id: id) }
            var store = initialStore
            var restored = initiallyRestored
            for await event in events {
                switch event {
                case let .palette(palette):
                    await self?.receive(palette: TerminalPalette(palette), generation: feedGeneration)
                case .links:
                    // Hyperlinks are not interactive in this view.
                    continue
                case let .frame(bytes):
                    guard let frame = try? PaneFrame(decoding: bytes) else { continue }
                    if restored, !frame.isScrollback {
                        store = PaneRowStore()
                        restored = false
                    }
                    let changes = store.apply(frame)
                    let startsSubscription = frame.isFull && !frame.isScrollback
                    await self?.receive(
                        store: store, changes: changes, restored: restored, startsSubscription: startsSubscription,
                        generation: feedGeneration)
                case let .image(image):
                    await self?.receive(image: image)
                case .gone:
                    await self?.receiveGone(generation: feedGeneration)
                }
            }
            await self?.feedEnded(generation: feedGeneration)
        }
    }

    /// Closes the feed; the rows stay for the next ``start(host:)``.
    func stop() {
        task?.cancel()
        task = nil
        generation &+= 1
    }

    /// Asks the host for `count` rows before `beforeRow` (local scrollback, §7.3); the reply
    /// arrives on the feed. The same request is sent again only after ``scrollbackRetryInterval``,
    /// a live FULL frame (every new subscription starts with one), a new layout epoch or a
    /// restart of the feed.
    func fetchScrollback(beforeRow: Int64, count: UInt16) {
        guard let host, task != nil else { return }
        let now = ContinuousClock.now
        if let previous = scrollbackRequest, previous.beforeRow == beforeRow,
            now - previous.sentAt < scrollbackRetryInterval
        {
            return
        }
        scrollbackRequest = (beforeRow, now)
        let pane = ref.pane
        Task { await host.fetchScrollback(pane: pane, beforeRow: beforeRow, count: count) }
    }

    /// Asks the pane's host for image `id`, which a placement in the pane's rows names (DESIGN
    /// §6.5); it arrives on the feed and goes to ``imageCache``. The cache decides when to ask
    /// again. Without an open feed, the request waits for the next ``start(host:)``.
    func requestImage(id: UInt64) {
        guard let host, task != nil else {
            pendingImageRequests.insert(id)
            return
        }
        let pane = ref.pane
        Task { await host.requestImage(pane: pane, id: id) }
    }

    /// Hands an image the host sent to the app's image cache. Images are content-addressed, so one
    /// that arrives on an earlier feed of the pane is as good as a current one.
    private func receive(image: TerminalImage) {
        switch image.content {
        case let .rgba(width, height, frames):
            imageCache.receive(id: image.id, content: .rgba(
                width: Int(width), height: Int(height),
                frames: frames.map { TerminalImageCache.Frame(rgba: $0.rgba, durationMs: $0.durationMs) }))
        case let .encoded(bytes):
            imageCache.receive(id: image.id, content: .encoded(bytes))
        case .unavailable:
            imageCache.receiveUnavailable(id: image.id)
        }
    }

    private func receive(
        store newStore: PaneRowStore, changes: PaneRowStore.Changes, restored: Bool, startsSubscription: Bool,
        generation: UInt64
    ) {
        guard generation == self.generation, !isGone else { return }
        store = newStore
        if changes.epochChanged || startsSubscription { scrollbackRequest = nil }
        if isRestored != restored { isRestored = restored }
        if hasFrame != newStore.hasFrame { hasFrame = newStore.hasFrame }
        let empty = Self.viewportIsEmpty(newStore)
        if isEmpty != empty { isEmpty = empty }
        if !restored { registry.liveRowsChanged(self) }
        for observer in observers.values { observer.rows?(newStore, changes) }
    }

    private func receive(palette newPalette: TerminalPalette, generation: UInt64) {
        guard generation == self.generation, newPalette != palette else { return }
        palette = newPalette
        for observer in observers.values { observer.palette?(newPalette) }
    }

    private func receiveGone(generation: UInt64) {
        guard generation == self.generation, !isGone else { return }
        isGone = true
        task = nil
        registry.forget(ref)
        for observer in observers.values { observer.gone?(ref) }
    }

    private func feedEnded(generation: UInt64) {
        if generation == self.generation { task = nil }
    }

    private static func viewportIsEmpty(_ store: PaneRowStore) -> Bool {
        store.viewportRows.allSatisfy { $0?.text.isEmpty ?? true }
    }
}
