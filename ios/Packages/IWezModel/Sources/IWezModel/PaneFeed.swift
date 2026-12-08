import Foundation
import Synchronization

/// What a terminal view receives for its pane, in the core's order: the palette before the FULL
/// frame it applies to, the link table before the frames that use it (§4.4, §5).
public enum PaneFeedEvent: Sendable, Hashable {
    case palette(PanePalette)
    case links([PaneLink])
    /// PaneFrame v3 bytes (live or, with the SCROLLBACK flag, a scrollback reply).
    case frame(Data)
    /// An image the view asked for (`HostActor.requestImage(pane:id:)`).
    case image(TerminalImage)
    /// The pane closed on the host; the feed ends after this event.
    case gone
}

/// One pane's events for its terminal view (`HostActor.paneFeed(pane:)`). Single consumer; the
/// feed ends when the pane is gone, another consumer opens the pane's feed, or the host shuts
/// down. Cancelling the consuming task, or dropping the feed, closes it.
///
/// Bounded like the host's sink (§4.4): palette and links coalesce while no frame follows them, a
/// FULL frame replaces the pending live frames, past `HostEventLimits.liveFramesPerPane` pending
/// live frames the feed drops them until the next FULL frame (the host resubscribes the pane),
/// past `scrollbackRepliesPerPane` the oldest scrollback reply is dropped, and past `images` the
/// oldest image. The frames replayed when the feed opens (`HostActor.replayFrameLimit` at most) do
/// not count against the live bound.
public struct PaneFeed: AsyncSequence, Sendable {
    public typealias Element = PaneFeedEvent
    public typealias Failure = Never

    fileprivate let channel: PaneFeedChannel
    private let lifetime: ConsumerLifetime

    init(channel: PaneFeedChannel) {
        self.channel = channel
        self.lifetime = ConsumerLifetime(channel: channel)
    }

    public struct Iterator: AsyncIteratorProtocol {
        public typealias Element = PaneFeedEvent
        public typealias Failure = Never

        fileprivate let channel: PaneFeedChannel
        fileprivate let lifetime: ConsumerLifetime

        public mutating func next() async -> PaneFeedEvent? {
            await channel.mailbox.next()?.event
        }

        public mutating func next(isolation actor: isolated (any Actor)?) async -> PaneFeedEvent? {
            await channel.mailbox.next()?.event
        }
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(channel: channel, lifetime: lifetime)
    }
}

/// Cancels the channel when the last copy of the consumer's feed or iterator goes away.
private final class ConsumerLifetime: Sendable {
    let channel: PaneFeedChannel

    init(channel: PaneFeedChannel) {
        self.channel = channel
    }

    deinit {
        channel.mailbox.cancel()
    }
}

/// The producer side of a `PaneFeed`, owned by `HostActor`.
final class PaneFeedChannel: Sendable {
    struct Item: Sendable {
        var event: PaneFeedEvent
        /// Replayed when the feed opened; not counted against the live bound.
        var replayed = false
    }

    enum PushResult: Equatable {
        case accepted
        /// The feed dropped its live frames; resubscribe the pane for palette + FULL.
        case needsFull
    }

    private struct Counts: Sendable {
        var awaitingFull = false
        var shed = ShedCounts()
    }

    let mailbox = OrderedMailbox<Item>()
    let limits: HostEventLimits
    private let counts = Mutex<Counts>(Counts())

    init(limits: HostEventLimits) {
        self.limits = limits
    }

    /// Queues what a new feed starts with; not bounded by the live limit.
    func replay(_ event: PaneFeedEvent) {
        _ = mailbox.produce { $0.append(Item(event: event, replayed: true)) }
    }

    func push(_ event: PaneFeedEvent) -> PushResult {
        let limits = limits
        return counts.withLock { counts in
            mailbox.produce { buffer in Self.enqueue(event, into: &buffer, counts: &counts, limits: limits) } ?? .accepted
        }
    }

    func finish() {
        mailbox.finish()
    }

    func takeShed() -> ShedCounts {
        counts.withLock { counts in
            defer { counts.shed = ShedCounts() }
            return counts.shed
        }
    }

    private static func enqueue(
        _ event: PaneFeedEvent, into buffer: inout MailboxBuffer<Item>, counts: inout Counts, limits: HostEventLimits
    ) -> PushResult {
        switch event {
        case let .palette(palette):
            if let last = buffer.lastIndex(where: { $0.isPalette || $0.isLiveFrame }), buffer[last].isPalette {
                buffer[last] = Item(event: .palette(palette))
                return .accepted
            }
        case let .links(links):
            if let last = buffer.lastIndex(where: { $0.isLinks || $0.isLiveFrame }),
               case let .links(pending) = buffer[last].event {
                buffer[last] = Item(event: .links(PaneLink.merge(pending, links)))
                return .accepted
            }
        case let .frame(bytes):
            if FrameHeader.isScrollback(bytes) {
                if buffer.count(where: \.isScrollback) >= limits.scrollbackRepliesPerPane,
                   buffer.removeFirst(where: \.isScrollback) {
                    counts.shed.scrollbackReplies += 1
                }
            } else if FrameHeader.isLiveFull(bytes) {
                counts.awaitingFull = false
                buffer.removeAll(where: \.isLiveFrame)
            } else if counts.awaitingFull {
                counts.shed.frames += 1
                return .accepted
            } else if buffer.count(where: { $0.isLiveFrame && !$0.replayed }) >= limits.liveFramesPerPane {
                counts.shed.frames += buffer.removeAll(where: \.isLiveFrame) + 1
                counts.awaitingFull = true
                return .needsFull
            }
        case .image:
            if buffer.count(where: \.isImage) >= limits.images, buffer.removeFirst(where: \.isImage) {
                counts.shed.images += 1
            }
        case .gone:
            break
        }
        buffer.append(Item(event: event))
        return .accepted
    }
}

private extension PaneFeedChannel.Item {
    var isPalette: Bool { if case .palette = event { true } else { false } }
    var isLinks: Bool { if case .links = event { true } else { false } }
    var isImage: Bool { if case .image = event { true } else { false } }

    var isLiveFrame: Bool {
        if case let .frame(bytes) = event { !FrameHeader.isScrollback(bytes) } else { false }
    }

    var isScrollback: Bool {
        if case let .frame(bytes) = event { FrameHeader.isScrollback(bytes) } else { false }
    }
}
