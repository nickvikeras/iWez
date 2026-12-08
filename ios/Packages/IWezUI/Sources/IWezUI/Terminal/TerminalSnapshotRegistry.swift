import Foundation
import IWezModel
import IWezRender

/// The terminal state every `TerminalScreen` of the app shares.
///
/// - The live rows of the most recently viewed panes, for the snapshot cache (DESIGN §4.6,
///   §6.4): when the app saves the snapshot it passes ``rows(for:)`` to
///   `IWezStores.makeSnapshot(now:rows:)`.
/// - One feed per pane (`HostActor.paneFeed(pane:)` has one consumer per pane), kept open while
///   any screen uses it.
/// - One ordered queue for the screens' host calls (`HostActor.show(viewer:panes:)`,
///   `endViewer`, marks), so each host gets them in the order the screens made them.
/// - The app's one image cache (DESIGN §6.5): image ids are content-derived, so every pane of
///   every host draws from it.
///
/// The app creates one and hands it to every `TerminalScreen`.
@MainActor
public final class TerminalSnapshotRegistry {
    private var stores: [PaneRef: PaneRowStore] = [:]
    private var recent = RecentPanes(limit: AppSnapshot.paneLimit)
    private var feeds: [PaneRef: TerminalPaneFeed] = [:]
    private var feedUsers: [PaneRef: Set<ObjectIdentifier>] = [:]
    /// The panes each screen shows (one, or every split of a tab, §7.7).
    private var viewed: [ObjectIdentifier: [PaneRef]] = [:]
    private var hostCalls: Task<Void, Never>?
    /// The images of every terminal pane, made when a pane first needs it.
    private(set) lazy var imageCache = TerminalImageCache()

    public init() {}

    /// The renderer's rows blob (`PaneRowStore.snapshot()`) of `pane`, or nil when no live rows of
    /// it were shown since launch.
    public func rows(for pane: PaneRef) -> Data? {
        try? stores[pane]?.snapshot()
    }

    // MARK: Snapshot rows

    /// Keeps `store` as `pane`'s latest live rows.
    func record(_ store: PaneRowStore, for pane: PaneRef) {
        guard store.hasFrame else { return }
        stores[pane] = store
        recent.note(pane)
        if stores.count > recent.panes.count {
            let kept = Set(recent.panes)
            stores = stores.filter { kept.contains($0.key) }
        }
    }

    /// `pane` closed on its host.
    func forget(_ pane: PaneRef) {
        stores[pane] = nil
        recent.remove(pane)
    }

    /// A feed applied live rows; they are kept while a screen shows the pane.
    func liveRowsChanged(_ feed: TerminalPaneFeed) {
        guard viewed.values.contains(where: { $0.contains(feed.ref) }) else { return }
        record(feed.store, for: feed.ref)
    }

    // MARK: Shared feeds

    /// The shared feed of `ref`, made by `make` when there is none.
    func feed(for ref: PaneRef, make: () -> TerminalPaneFeed) -> TerminalPaneFeed {
        if let feed = feeds[ref] { return feed }
        let feed = make()
        feeds[ref] = feed
        return feed
    }

    /// `user` now uses exactly the feeds of `panes` and shows `shown`. Feeds no screen uses any
    /// more are stopped and dropped; returns the feeds `user` stopped using.
    func use(_ panes: [PaneRef], showing shown: [PaneRef], by user: ObjectIdentifier) -> [TerminalPaneFeed] {
        viewed[user] = shown.isEmpty ? nil : shown
        let wanted = Set(panes)
        var released: [TerminalPaneFeed] = []
        for (ref, users) in feedUsers where users.contains(user) && !wanted.contains(ref) {
            if let feed = feeds[ref] { released.append(feed) }
            let remaining = users.subtracting([user])
            if remaining.isEmpty {
                feedUsers[ref] = nil
                feeds[ref]?.stop()
                feeds[ref] = nil
            } else {
                feedUsers[ref] = remaining
            }
        }
        for ref in wanted { feedUsers[ref, default: []].insert(user) }
        for ref in shown {
            if let feed = feeds[ref], !feed.isRestored, !feed.isGone { record(feed.store, for: ref) }
        }
        return released
    }

    // MARK: Host calls

    /// Runs host calls one after another, in the order they were made.
    func enqueueHostCall(_ call: @escaping @MainActor @Sendable () async -> Void) {
        let previous = hostCalls
        hostCalls = Task {
            await previous?.value
            await call()
        }
    }
}

extension TerminalPalette {
    /// The renderer's palette for a pane palette from the host.
    init(_ palette: PanePalette) {
        self.init(
            fg: palette.fg, bg: palette.bg, cursorFg: palette.cursorFg, cursorBg: palette.cursorBg,
            cursorBorder: palette.cursorBorder, selectionFg: palette.selectionFg, selectionBg: palette.selectionBg,
            colors: palette.colors)
    }
}
