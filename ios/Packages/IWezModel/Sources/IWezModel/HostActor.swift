import Foundation

/// One screen showing panes of a host (a terminal screen, an overview), so several scenes can
/// share the host's subscriptions (§6.2, §7.7).
public struct ViewerID: Hashable, Sendable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// One host (§6.1): owns its `HostCore`, consumes the host's single ordered event stream, updates
/// the main-actor stores in batches, routes palette/links/frames/images to pane feeds, and applies
/// the subscription policy (§7.3) to what every viewer shows.
public actor HostActor {
    /// Frames kept per subscribed pane after its last FULL frame, so a feed opened later (a page to
    /// a prefetched neighbour) starts from a complete screen. Past this, the buffer is dropped and a
    /// feed opened later resubscribes to get a fresh FULL frame.
    public static let replayFrameLimit = 64
    /// At most one "fell behind" warning per interval; drops in between are summed into the next.
    public static let shedWarningInterval: Duration = .seconds(5)

    private struct Subscription {
        var handle: any PaneSubscriptionHandle
        var params: SubscriptionParams
    }

    private struct Feed {
        var palette: PanePalette?
        var links: [PaneLink] = []
        /// The last FULL frame and the deltas after it.
        var frames: [Data] = []
        var overflowed = false
        var consumer: PaneFeedChannel?
        var consumerID: UInt64 = 0

        mutating func resetFrames() {
            frames = []
            overflowed = false
        }
    }

    public nonisolated let hostID: UUID
    /// The sink the core was created with; the app's bridge forwards every callback to it.
    public nonisolated let sink: HostEventSink
    /// Closes this host's connection from any thread, without this actor (the background close,
    /// §4.5, §6.4).
    public nonisolated let closer: HostConnectionCloser
    /// Input and actions, called synchronously from the UI (§6.6, §7.10).
    public nonisolated let commands: HostCommands
    private let core: any HostCore
    private let stores: IWezStores

    private var rawWorkspaces: [MuxWorkspace] = []
    /// What each viewer shows, in the order the viewers first showed something.
    private var viewers: [(id: ViewerID, shown: SubscriptionPolicy.Viewer)] = []
    /// Viewers whose scene is in the background (§4.7): what they show is not on screen.
    private var backgroundViewers: Set<ViewerID> = []
    private var isForeground = true
    /// The viewers whose viewed tracker reports each pane as viewed right now (§4.7); a pane counts
    /// as viewed while any viewer views it.
    private var viewing: [UInt64: Set<ViewerID>] = [:]
    private var subscriptions: [UInt64: Subscription] = [:]
    private var feeds: [UInt64: Feed] = [:]
    private var nextConsumerID: UInt64 = 0

    private var consumer: Task<Void, Never>?
    private var pending: [StoreChange] = []
    private var flushTask: Task<Void, Never>?
    private var unreportedShed = ShedCounts()
    private var lastShedWarning: ContinuousClock.Instant?
    private var shedWarningTask: Task<Void, Never>?

    /// - Parameter clientName: the `SetClientId` hostname (§4.3), `HostConnectionConfig.clientName(device:)`.
    public init(
        record: HostRecord, factory: any HostCoreFactory, stores: IWezStores,
        pduTracePath: String? = nil, clientName: String = HostConnectionConfig.defaultClientName,
        limits: HostEventLimits = HostEventLimits()
    ) {
        let closer = HostConnectionCloser()
        // Weak: the closer holds the core, which holds the sink.
        let sink = HostEventSink(limits: limits, onState: { [weak closer] in closer?.observe($0) })
        self.hostID = record.id
        self.sink = sink
        self.closer = closer
        self.stores = stores
        let config = HostConnectionConfig(record: record, pduTracePath: pduTracePath, clientName: clientName)
        let core = factory.makeHost(config: config, events: sink)
        self.core = core
        self.commands = HostCommands(hostID: record.id, core: core)
        closer.attach(core)
    }

    // MARK: Lifecycle

    /// Starts consuming events (once), connects, and restores the subscriptions of what the viewers
    /// show.
    public func start() {
        if consumer == nil {
            consumer = Task { await self.consume() }
        }
        closer.reopen()
        core.connect()
        applyPolicy()
    }

    /// Foreground (§4.6).
    public func resume() {
        core.resume()
    }

    /// `NWPathMonitor` reported a path change (§4.6). Dropped once a close was requested, so a
    /// change racing the background close cannot reconnect the host after it.
    public func networkChanged() {
        closer.networkChanged()
    }

    /// Scene foreground state. In the background every subscription is cancelled (§4.5) and input
    /// is disarmed for every pane (§6.6); back in the foreground every viewer's panes, their
    /// neighbours and thumbnails are subscribed again.
    public func setForeground(_ foreground: Bool) {
        isForeground = foreground
        if !foreground {
            viewing.removeAll()
            commands.disarmAll()
        }
        applyPolicy()
    }

    /// Ends this host for good (record removed): disarms input and detaches `commands`, cancels
    /// subscriptions, ends feeds, disconnects, ends the event stream and waits for the last batch
    /// to reach the stores. Then forgets the host's action records: a later actor for the same
    /// host gets a new core, whose action ids start at 1 again.
    public func shutdown() async {
        commands.detach()
        cancelAllSubscriptions()
        for pane in feeds.keys { feeds[pane]?.consumer?.finish() }
        feeds.removeAll()
        closer.close()
        sink.finish()
        await consumer?.value
        await stores.actions.forget(host: hostID)
        shedWarningTask?.cancel()
        shedWarningTask = nil
    }

    // MARK: Navigation and viewing

    /// What `viewer` shows: `panes` on screen, `thumbnails` as live mini-renders. Replaces what the
    /// viewer showed before; showing nothing ends the viewer. Subscriptions are the union over the
    /// viewers in the foreground (§7.3): each shown pane at full detail and 10 Hz, its ±1
    /// neighbours in the tab-major sequence and each thumbnail at 2 Hz; a pane several viewers want
    /// gets the highest rate. `panes[0]` is the viewer's focused pane: every shown pane becomes
    /// recently viewed, and the focused one the most recent (§7.10, §7.7).
    public func show(viewer: ViewerID, panes: [UInt64], thumbnails: [UInt64] = []) {
        let shown = SubscriptionPolicy.Viewer(panes: panes, thumbnails: thumbnails)
        if let index = viewers.firstIndex(where: { $0.id == viewer }) {
            if shown.isEmpty {
                viewers.remove(at: index)
            } else {
                viewers[index].shown = shown
            }
        } else if !shown.isEmpty {
            viewers.append((viewer, shown))
        }
        for pane in panes.reversed() { enqueue(.viewed(pane: pane)) }
        applyPolicy()
    }

    /// `viewer`'s scene left the background (`true`, visible even while inactive) or went to it
    /// (`false`) while the app stays open (§4.7, §7.7 several windows). A background viewer's
    /// panes are neither subscribed nor on screen, so their notifications show as banners
    /// (§7.8). A viewer is in the foreground until told otherwise; `endViewer` forgets this.
    public func setForeground(_ foreground: Bool, viewer: ViewerID) {
        guard foreground == backgroundViewers.contains(viewer) else { return }
        if foreground {
            backgroundViewers.remove(viewer)
        } else {
            backgroundViewers.insert(viewer)
        }
        applyPolicy()
    }

    /// `viewer` went away (its screen closed): what only it wanted is no longer subscribed, and it
    /// views nothing.
    public func endViewer(_ viewer: ViewerID) {
        viewers.removeAll { $0.id == viewer }
        backgroundViewers.remove(viewer)
        for pane in Array(viewing.keys) { stoppedViewing(pane: pane, viewer: viewer) }
        applyPolicy()
    }

    /// What each viewer in a foreground scene shows.
    private var foregroundViewers: [SubscriptionPolicy.Viewer] {
        viewers.filter { !backgroundViewers.contains($0.id) }.map(\.shown)
    }

    /// Panes some viewer in a foreground scene shows on screen.
    private var shownPanes: Set<UInt64> {
        Set(foregroundViewers.flatMap(\.panes))
    }

    /// `viewer`'s viewed tracker reported `.seen` (§4.7): clears the pane's marks here and in the
    /// core. New marks for the pane are cleared as they arrive while any viewer views it.
    public func markSeen(pane: UInt64, viewer: ViewerID) {
        viewing[pane, default: []].insert(viewer)
        core.markSeen(pane: pane)
        enqueue(.markSeen(pane: pane))
    }

    /// `viewer`'s viewed tracker reported `.stoppedViewing`. The pane stays viewed while another
    /// viewer views it (§7.7: several windows can show one pane).
    public func stoppedViewing(pane: UInt64, viewer: ViewerID) {
        viewing[pane]?.remove(viewer)
        if viewing[pane]?.isEmpty == true { viewing[pane] = nil }
    }

    /// The pane's feed. Replays the latest palette, the link table and, if the pane is subscribed,
    /// the frames since its last FULL frame, then continues live. One consumer per pane: a new call
    /// ends the previous feed.
    public func paneFeed(pane: UInt64) -> PaneFeed {
        let channel = PaneFeedChannel(limits: sink.limits)
        var feed = feeds[pane] ?? Feed()
        feed.consumer?.finish()
        nextConsumerID += 1
        let consumerID = nextConsumerID
        feed.consumer = channel
        feed.consumerID = consumerID
        if let palette = feed.palette { channel.replay(.palette(palette)) }
        if !feed.links.isEmpty { channel.replay(.links(feed.links)) }
        let replayOverflowed = feed.overflowed
        if !replayOverflowed {
            for frame in feed.frames { channel.replay(.frame(frame)) }
        }
        feeds[pane] = feed
        if replayOverflowed {
            // The deltas since the last FULL frame were dropped: a new subscription starts with
            // palette + FULL frame.
            resubscribe(pane: pane)
        }
        channel.mailbox.onCancel { [weak self] in
            Task { await self?.detachFeed(pane: pane, consumerID: consumerID) }
        }
        return PaneFeed(channel: channel)
    }

    /// Local scrollback (§7.3); the reply arrives on the pane's feed. Does nothing for a pane that
    /// is not subscribed.
    public func fetchScrollback(pane: UInt64, beforeRow: Int64, count: UInt16) {
        subscriptions[pane]?.handle.fetchScrollback(beforeRow: beforeRow, count: count)
    }

    /// Asks the core for image `id`, named by a placement in `pane`'s rows; the image arrives on the
    /// pane's feed (`PaneFeedEvent.image`). Images are not kept for feeds opened later: a view that
    /// lacks one asks again.
    public func requestImage(pane: UInt64, id: UInt64) {
        core.requestImage(pane: pane, id: id)
    }

    /// Current subscriptions (Debug screen, tests).
    public func subscribedPanes() -> [UInt64: SubscriptionParams] {
        subscriptions.mapValues(\.params)
    }

    // MARK: Event consumption

    private func consume() async {
        while let item = await sink.next() {
            switch item {
            case let .event(event):
                handle(event)
            case let .needsFull(pane):
                resubscribe(pane: pane)
            }
            noteShed(sink.takeShed())
        }
        await flushAll()
    }

    private func handle(_ event: HostEvent) {
        switch event {
        case let .state(state):
            enqueue(.state(state, date: Date()))
        case let .model(generation, workspaces):
            rawWorkspaces = workspaces
            enqueue(.model(generation: generation, workspaces: workspaces))
            applyPolicy()
        case let .title(pane, title):
            enqueue(.title(pane: pane, title: title))
        case let .activity(activity):
            if activity.hasMarks, isForeground, viewing[activity.pane] != nil {
                core.markSeen(pane: activity.pane)
                enqueue(.markSeen(pane: activity.pane))
            } else {
                enqueue(.activity(activity))
            }
        case .marksDropped:
            enqueue(.marksDropped)
        case let .alert(alert):
            if case let .notification(title, body) = alert.kind, !(isForeground && shownPanes.contains(alert.pane)) {
                let date = Date(timeIntervalSince1970: TimeInterval(alert.tsMs) / 1000)
                enqueue(.banner(pane: alert.pane, title: title, body: body, date: date))
            }
        case let .openURL(request):
            enqueue(.openURL(request))
        case let .palette(pane, palette):
            enqueue(.palette(pane: pane, palette: palette))
            guard feeds[pane] != nil || subscriptions[pane] != nil else { return }
            feeds[pane, default: Feed()].palette = palette
            _ = feeds[pane]?.consumer?.push(.palette(palette))
        case let .links(pane, links):
            guard feeds[pane] != nil || subscriptions[pane] != nil else { return }
            var feed = feeds[pane] ?? Feed()
            feed.links = PaneLink.merge(feed.links, links)
            feeds[pane] = feed
            _ = feed.consumer?.push(.links(links))
        case let .frame(pane, bytes):
            route(frame: bytes, pane: pane)
        case let .image(pane, image):
            guard let channel = feeds[pane]?.consumer else { return }
            _ = channel.push(.image(image))
            noteShed(channel.takeShed())
        case let .paneGone(pane):
            subscriptions.removeValue(forKey: pane)?.handle.cancel()
            if let feed = feeds.removeValue(forKey: pane) {
                _ = feed.consumer?.push(.gone)
                feed.consumer?.finish()
            }
            viewing[pane] = nil
            commands.paneGone(pane)
            forgetShown(pane: pane)
            enqueue(.paneGone(pane: pane))
            // The core reports a pane gone before the model without it: keep it out of the
            // neighbours now.
            rawWorkspaces = rawWorkspaces.removingPane(pane)
            applyPolicy()
        case let .warning(message):
            enqueue(.log(.warning, message: message, date: Date()))
        case let .ingest(sample):
            enqueue(.ingest(sample))
        case let .resume(outcome):
            enqueue(.resume(outcome, date: Date()))
        case let .sshEvent(message):
            enqueue(.log(.ssh, message: message, date: Date()))
        case let .actionResult(result):
            enqueue(.actionResult(result, date: Date()))
        }
    }

    private func route(frame bytes: Data, pane: UInt64) {
        guard var feed = feeds[pane] else { return }
        if !FrameHeader.isScrollback(bytes) {
            if FrameHeader.isLiveFull(bytes) {
                feed.frames = [bytes]
                feed.overflowed = false
            } else if !feed.frames.isEmpty {
                feed.frames.append(bytes)
                if feed.frames.count > Self.replayFrameLimit {
                    feed.frames = []
                    feed.overflowed = true
                }
            }
            feeds[pane] = feed
        }
        guard let channel = feed.consumer else { return }
        let result = channel.push(.frame(bytes))
        noteShed(channel.takeShed())
        if result == .needsFull { resubscribe(pane: pane) }
    }

    /// Drops the pane's replay frames and, if it is subscribed, subscribes it again with the same
    /// parameters, so the core sends its palette and a FULL frame (§4.4).
    private func resubscribe(pane: UInt64) {
        feeds[pane]?.resetFrames()
        guard let subscription = subscriptions.removeValue(forKey: pane) else { return }
        subscription.handle.cancel()
        let params = subscription.params
        subscriptions[pane] = Subscription(handle: core.subscribe(pane: pane, lod: params.lod, maxHz: params.maxHz), params: params)
    }

    // MARK: Shed warnings

    /// Reports drops as a host warning, at most once per `shedWarningInterval`.
    private func noteShed(_ counts: ShedCounts) {
        guard !counts.isEmpty else { return }
        unreportedShed.add(counts)
        reportShed()
    }

    private func reportShed() {
        guard !unreportedShed.isEmpty, shedWarningTask == nil else { return }
        let now = ContinuousClock.now
        if let last = lastShedWarning, now < last + Self.shedWarningInterval {
            let due = last + Self.shedWarningInterval
            shedWarningTask = Task {
                try? await Task.sleep(until: due, clock: .continuous)
                self.shedWarningDue()
            }
            return
        }
        lastShedWarning = now
        let counts = unreportedShed
        unreportedShed = ShedCounts()
        enqueue(.shed(counts, date: Date()))
    }

    private func shedWarningDue() {
        shedWarningTask = nil
        guard !Task.isCancelled else { return }
        reportShed()
    }

    private func detachFeed(pane: UInt64, consumerID: UInt64) {
        guard var feed = feeds[pane], feed.consumerID == consumerID else { return }
        feed.consumer = nil
        feeds[pane] = subscriptions[pane] == nil ? nil : feed
    }

    // MARK: Subscription policy

    private func applyPolicy() {
        let shown = isForeground ? foregroundViewers : []
        let workspaces = shown.isEmpty ? [] : Names.shownWorkspaces(host: hostID, workspaces: rawWorkspaces, prefix: nil)
        let desired = SubscriptionPolicy.desired(viewers: shown) { sequence(containing: $0, in: workspaces) }
        apply(SubscriptionPolicy.transition(from: subscriptions.mapValues(\.params), to: desired))
    }

    /// A closed pane leaves every viewer; a viewer left showing nothing ends.
    private func forgetShown(pane: UInt64) {
        for index in viewers.indices {
            viewers[index].shown.panes.removeAll { $0 == pane }
            viewers[index].shown.thumbnails.removeAll { $0 == pane }
        }
        viewers.removeAll { $0.shown.isEmpty }
    }

    private func cancelAllSubscriptions() {
        apply(SubscriptionPolicy.transition(from: subscriptions.mapValues(\.params), to: []))
    }

    private func apply(_ ops: [SubscriptionOp]) {
        for op in ops {
            switch op {
            case let .subscribe(pane, params):
                subscriptions[pane] = Subscription(handle: core.subscribe(pane: pane, lod: params.lod, maxHz: params.maxHz), params: params)
                // The new subscription starts with palette + FULL frame.
                feeds[pane, default: Feed()].resetFrames()
            case let .update(pane, params):
                subscriptions[pane]?.handle.update(lod: params.lod, maxHz: params.maxHz)
                subscriptions[pane]?.params = params
            case let .cancel(pane):
                subscriptions.removeValue(forKey: pane)?.handle.cancel()
                if feeds[pane]?.consumer == nil {
                    feeds[pane] = nil
                } else {
                    feeds[pane]?.resetFrames()
                }
            }
        }
    }

    /// Pane ids of the tab-major sequence of the workspace in `workspaces` holding `pane`.
    private func sequence(containing pane: UInt64, in workspaces: [ShownWorkspace]) -> [UInt64] {
        let ref = PaneRef(host: hostID, pane: pane)
        guard let workspace = workspaces.first(where: { $0.panes.contains { $0.ref == ref } }) else { return [] }
        return PaneSequence(workspace: workspace).panes.map(\.pane)
    }

    // MARK: Batched store updates

    /// Queues a change for the stores, bounded like the sink (§4.4), because the main actor may fall
    /// behind while this actor keeps taking events: the latest model and ingest sample, and each
    /// pane's latest title, activity, palette, mark-seen and viewed note (`marksDropped` also
    /// replaces the pending activity it clears); the newest `limits.states` connection states and
    /// `limits.debugEvents` log lines and resume outcomes; the newest `AlertsStore.queueLimit`
    /// banners (all the store keeps, so older ones are not counted as drops); the newest open-URL
    /// request (the store shows only the newest); one merged drop
    /// report. Drops are counted and reported like the sink's.
    private func enqueue(_ change: StoreChange) {
        let limits = sink.limits
        var shed = ShedCounts()
        switch change {
        case .model:
            pending.removeAll { if case .model = $0 { true } else { false } }
        case .ingest:
            pending.removeAll { if case .ingest = $0 { true } else { false } }
        case let .title(pane, _):
            pending.removeAll { if case .title(pane, _) = $0 { true } else { false } }
        case let .activity(activity):
            pending.removeAll { if case let .activity(earlier) = $0 { earlier.pane == activity.pane } else { false } }
        case .marksDropped:
            pending.removeAll {
                switch $0 {
                case .activity, .marksDropped: true
                default: false
                }
            }
        case let .palette(pane, _):
            pending.removeAll { if case .palette(pane, _) = $0 { true } else { false } }
        case let .markSeen(pane):
            pending.removeAll { if case .markSeen(pane) = $0 { true } else { false } }
        case let .viewed(pane):
            pending.removeAll { if case .viewed(pane) = $0 { true } else { false } }
        case .state:
            if dropOldestPending(beyond: limits.states, where: { if case .state = $0 { true } else { false } }) {
                shed.states += 1
            }
        case .banner:
            _ = dropOldestPending(beyond: AlertsStore.queueLimit, where: { if case .banner = $0 { true } else { false } })
        case .openURL:
            pending.removeAll { if case .openURL = $0 { true } else { false } }
        case .log, .resume:
            let isDebug: (StoreChange) -> Bool = {
                switch $0 {
                case .log, .resume: true
                default: false
                }
            }
            if dropOldestPending(beyond: limits.debugEvents, where: isDebug) {
                shed.debugEvents += 1
            }
        case let .shed(counts, date):
            if let index = pending.firstIndex(where: { if case .shed = $0 { true } else { false } }),
               case .shed(var merged, _) = pending[index] {
                merged.add(counts)
                pending[index] = .shed(merged, date: date)
                return
            }
        case .paneGone, .actionResult:
            break
        }
        pending.append(change)
        if flushTask == nil {
            flushTask = Task { await self.drainPending() }
        }
        noteShed(shed)
    }

    /// Drops the oldest pending change matching `predicate` when `limit` of them are pending;
    /// returns whether it dropped one.
    private func dropOldestPending(beyond limit: Int, where predicate: (StoreChange) -> Bool) -> Bool {
        guard pending.count(where: predicate) >= limit, let index = pending.firstIndex(where: predicate) else { return false }
        pending.remove(at: index)
        return true
    }

    /// Applies pending changes in batches, one main-actor hop per batch; one drain runs at a time,
    /// so batches reach the stores in order.
    private func drainPending() async {
        while !pending.isEmpty {
            let batch = pending
            pending = []
            await stores.apply(host: hostID, changes: batch)
        }
        flushTask = nil
    }

    private func flushAll() async {
        while let task = flushTask { await task.value }
    }

    /// Waits until every event yielded so far was handled and its changes reached the stores.
    func settle() async {
        await sink.waitUntilIdle()
        await flushAll()
    }

    /// Store changes waiting for the main actor (tests).
    func pendingChangeCount() -> Int {
        pending.count
    }
}
