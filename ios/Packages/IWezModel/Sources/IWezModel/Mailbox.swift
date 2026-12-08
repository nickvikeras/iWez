import Foundation
import Synchronization

/// Pending items of an `OrderedMailbox`, oldest first. Producers edit it under the mailbox's lock
/// to apply their bounds (replace, coalesce or drop pending items) before appending.
struct MailboxBuffer<Item: Sendable>: Sendable {
    private var items: [Item] = []
    private var head = 0

    var count: Int { items.count - head }
    var isEmpty: Bool { head == items.count }

    subscript(index: Int) -> Item {
        get { items[index] }
        set { items[index] = newValue }
    }

    mutating func append(_ item: Item) {
        items.append(item)
    }

    /// Removes every pending item matching `predicate`; returns how many it removed.
    @discardableResult
    mutating func removeAll(where predicate: (Item) -> Bool) -> Int {
        let before = items.count
        items[head...].removeAll(where: predicate)
        return before - items.count
    }

    /// Removes the oldest pending item matching `predicate`; returns whether one was removed.
    @discardableResult
    mutating func removeFirst(where predicate: (Item) -> Bool) -> Bool {
        guard let index = items[head...].firstIndex(where: predicate) else { return false }
        items.remove(at: index)
        return true
    }

    func count(where predicate: (Item) -> Bool) -> Int {
        items[head...].count(where: predicate)
    }

    func lastIndex(where predicate: (Item) -> Bool) -> Int? {
        items[head...].lastIndex(where: predicate)
    }

    mutating func popFirst() -> Item? {
        guard head < items.count else { return nil }
        let item = items[head]
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 32, head * 2 >= items.count {
            items.removeFirst(head)
            head = 0
        }
        return item
    }

    mutating func removeAll() {
        items.removeAll()
        head = 0
    }
}

/// A single-consumer queue that producers append to synchronously and in order. Its bounds are
/// whatever the producer applies to the buffer in `produce(_:)`; the mailbox itself never drops.
final class OrderedMailbox<Item: Sendable>: Sendable {
    private struct State: Sendable {
        var buffer = MailboxBuffer<Item>()
        var consumer: CheckedContinuation<Item?, Never>?
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
        var finished = false
        var onCancel: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    /// Runs `body` on the pending items under the lock (nil once the mailbox is finished), then
    /// hands the oldest item to a waiting consumer.
    func produce<Result: Sendable>(_ body: (inout MailboxBuffer<Item>) -> Result) -> Result? {
        let (result, wake): (Result?, (CheckedContinuation<Item?, Never>, Item)?) = state.withLock { state in
            guard !state.finished else { return (nil, nil) }
            let result = body(&state.buffer)
            guard let consumer = state.consumer, let item = state.buffer.popFirst() else { return (result, nil) }
            state.consumer = nil
            return (result, (consumer, item))
        }
        if let (consumer, item) = wake { consumer.resume(returning: item) }
        return result
    }

    /// The next item, or nil once the mailbox finished and is drained or was cancelled. Cancelling
    /// the calling task cancels the mailbox. One consumer at a time.
    func next() async -> Item? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Item?, Never>) in
                let (immediate, idle): (Item??, [CheckedContinuation<Void, Never>]) = state.withLock { state in
                    if let item = state.buffer.popFirst() { return (.some(item), []) }
                    let idle = state.idleWaiters
                    state.idleWaiters = []
                    if state.finished { return (.some(nil), idle) }
                    state.consumer = continuation
                    return (nil, idle)
                }
                for waiter in idle { waiter.resume() }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// Returns once the consumer waits on an empty mailbox (it handled everything produced so
    /// far), or the mailbox is finished and drained.
    func waitUntilIdle() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let idle = state.withLock { state -> Bool in
                if state.buffer.isEmpty, state.consumer != nil || state.finished { return true }
                state.idleWaiters.append(continuation)
                return false
            }
            if idle { continuation.resume() }
        }
    }

    /// Items produced but not yet taken.
    var count: Int { state.withLock { $0.buffer.count } }

    /// Runs `action` once if the consumer cancels (its task is cancelled or it drops the sequence).
    func onCancel(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onCancel = action }
    }

    /// Ends production; the consumer still takes the pending items, then nil.
    func finish() {
        let (consumer, idle) = state.withLock { state -> (CheckedContinuation<Item?, Never>?, [CheckedContinuation<Void, Never>]) in
            state.finished = true
            guard state.buffer.isEmpty else { return (nil, []) }
            let consumer = state.consumer
            state.consumer = nil
            let idle = state.idleWaiters
            state.idleWaiters = []
            return (consumer, idle)
        }
        consumer?.resume(returning: nil)
        for waiter in idle { waiter.resume() }
    }

    /// Ends the mailbox from the consumer side: pending items are dropped.
    func cancel() {
        let (consumer, idle, action) = state.withLock {
            state -> (CheckedContinuation<Item?, Never>?, [CheckedContinuation<Void, Never>], (@Sendable () -> Void)?) in
            state.finished = true
            state.buffer.removeAll()
            let result = (state.consumer, state.idleWaiters, state.onCancel)
            state.consumer = nil
            state.idleWaiters = []
            state.onCancel = nil
            return result
        }
        consumer?.resume(returning: nil)
        for waiter in idle { waiter.resume() }
        action?()
    }
}

/// The PaneFrame v3 header fields the model reads without decoding a frame (§5).
enum FrameHeader {
    private static let flagsOffset = 12  // pane:u64 seq:u32, then flags:u8
    private static let full: UInt8 = 1
    private static let scrollback: UInt8 = 4

    static func flags(_ bytes: Data) -> UInt8 {
        bytes.count > flagsOffset ? bytes[bytes.startIndex + flagsOffset] : 0
    }

    /// FULL and not a scrollback reply: the frame replaces every earlier live frame of its pane.
    static func isLiveFull(_ bytes: Data) -> Bool {
        let flags = flags(bytes)
        return flags & full != 0 && flags & scrollback == 0
    }

    static func isScrollback(_ bytes: Data) -> Bool {
        flags(bytes) & scrollback != 0
    }
}

/// Events the Swift side dropped because its consumer fell behind (§4.4). Lossless coalescing
/// (latest model, title, marks or ingest sample; a FULL frame replacing older frames of its pane)
/// is not counted.
public struct ShedCounts: Sendable, Hashable {
    /// Live frames dropped; their pane is resubscribed for a fresh palette + FULL frame.
    public var frames = 0
    public var scrollbackReplies = 0
    public var alerts = 0
    public var states = 0
    /// SSH events, warnings and resume outcomes (Debug screen).
    public var debugEvents = 0
    /// Replies to §7.10 actions.
    public var actionResults = 0
    /// Images answering `HostCore.requestImage(pane:id:)`; asked for again while still needed.
    public var images = 0

    public init() {}

    public var isEmpty: Bool { self == ShedCounts() }

    mutating func add(_ other: ShedCounts) {
        frames += other.frames
        scrollbackReplies += other.scrollbackReplies
        alerts += other.alerts
        states += other.states
        debugEvents += other.debugEvents
        actionResults += other.actionResults
        images += other.images
    }

    /// e.g. `the app fell behind and dropped 40 frames (panes resubscribed), 3 alerts`.
    public var summary: String {
        let parts = [
            (frames, "frames (panes resubscribed)"), (scrollbackReplies, "scrollback replies"), (alerts, "alerts"),
            (states, "connection states"), (debugEvents, "debug events"), (actionResults, "action results"),
            (images, "images"),
        ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return "the app fell behind and dropped " + parts.joined(separator: ", ")
    }
}
