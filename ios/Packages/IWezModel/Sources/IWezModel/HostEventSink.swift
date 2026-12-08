import Foundation
import Synchronization

/// Bounds of a host's pending events on the Swift side (§4.4: the outputs to Swift are bounded):
/// in its `HostEventSink`, its pane feeds, and `HostActor`'s queue of store changes.
public struct HostEventLimits: Sendable, Hashable {
    /// Pending live frames per pane. Past this the pane's pending frames are dropped and the pane
    /// is resubscribed, so the core sends its palette and a FULL frame again.
    public var liveFramesPerPane: Int
    /// Pending scrollback replies per pane; the oldest is dropped past this.
    public var scrollbackRepliesPerPane: Int
    /// Pending alerts (a ring: the oldest is dropped).
    public var alerts: Int
    /// Pending connection states; the oldest is dropped, the latest is always kept.
    public var states: Int
    /// Pending SSH events, warnings and resume outcomes; the oldest is dropped.
    public var debugEvents: Int
    /// Pending action replies (§7.10), in order and never coalesced; past this the oldest is
    /// dropped. Each action takes one user gesture, so this bound is reached only by a stalled
    /// consumer.
    public var actionResults: Int
    /// Pending images (answers to `HostCore.requestImage(pane:id:)`), per host and per pane feed;
    /// past this the oldest is dropped. Images are large, so few wait; a dropped one is asked for
    /// again while a view still needs it.
    public var images: Int

    public init(
        liveFramesPerPane: Int = 8, scrollbackRepliesPerPane: Int = 4, alerts: Int = 32, states: Int = 16,
        debugEvents: Int = 64, actionResults: Int = 32, images: Int = 4
    ) {
        self.liveFramesPerPane = liveFramesPerPane
        self.scrollbackRepliesPerPane = scrollbackRepliesPerPane
        self.alerts = alerts
        self.states = states
        self.debugEvents = debugEvents
        self.actionResults = actionResults
        self.images = images
    }
}

/// What `HostActor` takes from a host's sink.
enum HostSinkItem: Sendable, Equatable {
    case event(HostEvent)
    /// Live frames of `pane` were dropped: resubscribe it so the core sends palette + FULL.
    case needsFull(pane: UInt64)
}

/// The single ordered entry point for one host's core callbacks (§4.8).
///
/// The core calls every `HostObserver` and `FrameSink` method of a host sequentially from one
/// delivery task; the bridge forwards each call to `yield(_:)`, which enqueues synchronously with no
/// `Task` hop, so `HostActor` sees the events in the core's order.
///
/// Bounded (§4.4), because a synchronous `yield` never makes the core wait:
/// - model, ingest sample, open-URL request (§4.9: the newest one is shown), and each pane's
///   title and marks: latest wins (`marksDropped` also replaces the pending marks it clears);
/// - a pane's palette and links: coalesced into the pending one when no frame of that pane follows
///   it, so they stay ahead of the frames that use them;
/// - live frames: a FULL frame replaces the pane's pending frames; past
///   `limits.liveFramesPerPane` pending frames the pane's frames are dropped until its next FULL
///   frame and `HostActor` resubscribes it;
/// - scrollback replies, alerts, states, debug events, action replies and images: bounded, the
///   oldest dropped;
/// - `paneGone` drops the pane's pending title, marks and resubscribe request (its last frames
///   still reach its feed).
/// Drops are counted (`takeShed()`) and reported by `HostActor` as a throttled host warning.
public final class HostEventSink: Sendable {
    private struct Bookkeeping: Sendable {
        /// Panes whose live deltas are dropped until their next FULL frame.
        var awaitingFull: Set<UInt64> = []
        var shed = ShedCounts()
    }

    public let limits: HostEventLimits
    private let mailbox = OrderedMailbox<HostSinkItem>()
    private let bookkeeping = Mutex(Bookkeeping())
    /// Sees every connection state synchronously, on the thread that yields it.
    private let onState: (@Sendable (HostConnectionState) -> Void)?

    /// - Parameter onState: called with every `.state` event inside `yield(_:)`, on the yielding
    ///   thread, right after the event is enqueued (`HostActor` passes its `HostConnectionCloser`,
    ///   which must learn of `.closed` without waiting on the actor).
    public init(limits: HostEventLimits = HostEventLimits(), onState: (@Sendable (HostConnectionState) -> Void)? = nil) {
        self.limits = limits
        self.onState = onState
    }

    /// Enqueues `event` synchronously. Safe from any thread, but callers must not call it
    /// concurrently for one host, or the order between those calls is undefined.
    public func yield(_ event: HostEvent) {
        let limits = limits
        bookkeeping.withLock { book in
            _ = mailbox.produce { buffer in
                Self.enqueue(event, into: &buffer, book: &book, limits: limits)
            }
        }
        if case let .state(state) = event { onState?(state) }
    }

    /// Ends the stream; the consumer still takes the pending events. Later `yield` calls do nothing.
    public func finish() {
        mailbox.finish()
    }

    /// Events yielded, not dropped or coalesced, and not yet taken by the consumer.
    public var waitingCount: Int { mailbox.count }

    /// Drops counted since the last call.
    func takeShed() -> ShedCounts {
        bookkeeping.withLock { book in
            defer { book.shed = ShedCounts() }
            return book.shed
        }
    }

    /// The next item for the single consumer (`HostActor`); nil once finished and drained.
    func next() async -> HostSinkItem? {
        await mailbox.next()
    }

    /// Returns once the consumer has taken and handled every item and waits for more.
    func waitUntilIdle() async {
        await mailbox.waitUntilIdle()
    }

    private static func enqueue(
        _ event: HostEvent, into buffer: inout MailboxBuffer<HostSinkItem>, book: inout Bookkeeping, limits: HostEventLimits
    ) {
        switch event {
        case .state:
            if buffer.count(where: \.isState) >= limits.states, buffer.removeFirst(where: \.isState) {
                book.shed.states += 1
            }
        case .model:
            buffer.removeAll { if case .event(.model) = $0 { true } else { false } }
        case let .title(pane, _):
            buffer.removeAll { if case .event(.title(pane, _)) = $0 { true } else { false } }
        case let .activity(activity):
            buffer.removeAll { if case let .event(.activity(pending)) = $0 { pending.pane == activity.pane } else { false } }
        case .marksDropped:
            buffer.removeAll {
                switch $0 {
                case .event(.activity), .event(.marksDropped): true
                default: false
                }
            }
        case .alert:
            if buffer.count(where: \.isAlert) >= limits.alerts, buffer.removeFirst(where: \.isAlert) {
                book.shed.alerts += 1
            }
        case .openURL:
            buffer.removeAll { if case .event(.openURL) = $0 { true } else { false } }
        case let .palette(pane, palette):
            if let last = buffer.lastIndex(where: { $0.isPalette(of: pane) || $0.isLiveFrame(of: pane) }),
               buffer[last].isPalette(of: pane) {
                buffer[last] = .event(.palette(pane: pane, palette: palette))
                return
            }
        case let .links(pane, links):
            if let last = buffer.lastIndex(where: { $0.isLinks(of: pane) || $0.isLiveFrame(of: pane) }),
               case let .event(.links(_, pending)) = buffer[last] {
                buffer[last] = .event(.links(pane: pane, links: PaneLink.merge(pending, links)))
                return
            }
        case let .frame(pane, bytes):
            if FrameHeader.isScrollback(bytes) {
                let isReply: (HostSinkItem) -> Bool = { $0.isScrollback(of: pane) }
                if buffer.count(where: isReply) >= limits.scrollbackRepliesPerPane, buffer.removeFirst(where: isReply) {
                    book.shed.scrollbackReplies += 1
                }
            } else if FrameHeader.isLiveFull(bytes) {
                book.awaitingFull.remove(pane)
                buffer.removeAll { $0.isLiveFrame(of: pane) || $0 == .needsFull(pane: pane) }
            } else if book.awaitingFull.contains(pane) {
                book.shed.frames += 1
                return
            } else if buffer.count(where: { $0.isLiveFrame(of: pane) }) >= limits.liveFramesPerPane {
                book.shed.frames += buffer.removeAll { $0.isLiveFrame(of: pane) } + 1
                book.awaitingFull.insert(pane)
                buffer.append(.needsFull(pane: pane))
                return
            }
        case let .paneGone(pane):
            book.awaitingFull.remove(pane)
            buffer.removeAll { $0.concernsPaneState(pane) }
        case .ingest:
            buffer.removeAll { if case .event(.ingest) = $0 { true } else { false } }
        case .warning, .sshEvent, .resume:
            if buffer.count(where: \.isDebug) >= limits.debugEvents, buffer.removeFirst(where: \.isDebug) {
                book.shed.debugEvents += 1
            }
        case .actionResult:
            if buffer.count(where: \.isActionResult) >= limits.actionResults, buffer.removeFirst(where: \.isActionResult) {
                book.shed.actionResults += 1
            }
        case .image:
            if buffer.count(where: \.isImage) >= limits.images, buffer.removeFirst(where: \.isImage) {
                book.shed.images += 1
            }
        }
        buffer.append(.event(event))
    }
}

extension PaneLink {
    /// `earlier` updated with `later`: same id → later URL; new ids appended in order.
    static func merge(_ earlier: [PaneLink], _ later: [PaneLink]) -> [PaneLink] {
        var merged = earlier
        for link in later {
            if let i = merged.firstIndex(where: { $0.id == link.id }) {
                merged[i] = link
            } else {
                merged.append(link)
            }
        }
        return merged
    }
}

private extension HostSinkItem {
    var isState: Bool { if case .event(.state) = self { true } else { false } }
    var isAlert: Bool { if case .event(.alert) = self { true } else { false } }
    var isActionResult: Bool { if case .event(.actionResult) = self { true } else { false } }
    var isImage: Bool { if case .event(.image) = self { true } else { false } }

    var isDebug: Bool {
        switch self {
        case .event(.warning), .event(.sshEvent), .event(.resume): true
        default: false
        }
    }

    func isPalette(of pane: UInt64) -> Bool {
        if case .event(.palette(pane, _)) = self { true } else { false }
    }

    func isLinks(of pane: UInt64) -> Bool {
        if case .event(.links(pane, _)) = self { true } else { false }
    }

    func isLiveFrame(of pane: UInt64) -> Bool {
        if case let .event(.frame(pane: framePane, bytes)) = self { framePane == pane && !FrameHeader.isScrollback(bytes) } else { false }
    }

    func isScrollback(of pane: UInt64) -> Bool {
        if case let .event(.frame(pane: framePane, bytes)) = self { framePane == pane && FrameHeader.isScrollback(bytes) } else { false }
    }

    /// Pending items a `paneGone` for `pane` makes moot.
    func concernsPaneState(_ pane: UInt64) -> Bool {
        switch self {
        case let .needsFull(p), let .event(.title(p, _)): p == pane
        case let .event(.activity(activity)): activity.pane == pane
        default: false
        }
    }
}
