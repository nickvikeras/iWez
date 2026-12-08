import IWezRender
import Observation

/// The Reader's state for one pane (DESIGN §10.5 "Reading"): the pane's logical lines, kept up to
/// date from its `TerminalPaneFeed`, and the scrollback fetch that runs when it opens.
///
/// It only reads: older rows come through the pane's scrollback fetch (`GetLines`, a §4.3 read,
/// §7.3 local scrollback), waited for at most ``fetchTimeout``, and rows that arrive later still
/// show. After a layout change (the pane resized) the scrollback is fetched again, and so are rows
/// that go missing while it is open (output that ran past the viewport between two frames).
@MainActor
@Observable
final class ReaderModel: Identifiable {
    enum Status: Equatable {
        /// Scrollback rows are on their way: `have` of the `want` rows above the viewport.
        case fetching(have: Int, want: Int)
        /// Every row from the lowest one shown is cached.
        case complete
        /// Older rows did not arrive within ``ReaderModel/fetchTimeout``.
        case incomplete
    }

    /// How long opening waits for missing scrollback before it stops showing progress.
    static let fetchTimeout: Duration = .seconds(5)

    private(set) var lines: [ReaderLine] = []
    /// Counts changes of ``lines``, so a view can follow new output without comparing them.
    private(set) var revision = 0
    private(set) var status = Status.complete
    /// The pane closed on its host; the lines stay as they were.
    private(set) var isGone = false
    /// The pane's `host · workspace › tab` (§7.2 header) when the Reader opened.
    let title: String
    /// What the Reader says once its pane closed, naming the pane it opened on; nil until then.
    var closedMessage: String? {
        isGone ? "\(title): the pane closed." : nil
    }
    /// The pane's default background and foreground under its mode bits, `0xRRGGBB`.
    private(set) var background: UInt32
    private(set) var foreground: UInt32

    @ObservationIgnored private let feed: TerminalPaneFeed
    @ObservationIgnored private var reflow: ReaderReflow
    @ObservationIgnored private var lowestRow: Int64 = 0
    /// The scrollback fetch in progress, nil once it ends.
    @ObservationIgnored private var fetchTask: Task<Void, Never>?

    init(feed: TerminalPaneFeed, title: String) {
        self.feed = feed
        self.title = title
        reflow = ReaderReflow(palette: feed.palette)
        background = feed.palette.defaultBackground(modeBits: feed.store.modeBits)
        foreground = feed.palette.resolve(nil, modeBits: feed.store.modeBits).foreground
    }

    /// Starts following the pane and fetches the scrollback the Reader shows.
    func open() {
        feed.observe(ObjectIdentifier(self), TerminalPaneFeed.Observer(
            rows: { [weak self] _, changes in self?.rowsChanged(changes) },
            palette: { [weak self] palette in self?.paletteChanged(palette) },
            gone: { [weak self] _ in self?.isGone = true }))
        isGone = feed.isGone
        lowestRow = ReaderReflow.lowestRow(feed.store)
        rebuild()
        fetchScrollback()
    }

    /// Stops following the pane and any pending fetch.
    func close() {
        feed.stopObserving(ObjectIdentifier(self))
        fetchTask?.cancel()
        fetchTask = nil
    }

    private func rowsChanged(_ changes: PaneRowStore.Changes) {
        if changes.epochChanged {
            lowestRow = ReaderReflow.lowestRow(feed.store)
            rebuild()
            fetchScrollback()
        } else {
            rebuild()
            if fetchTask == nil, ReaderReflow.missingRows(feed.store, from: lowestRow) != nil { fetchScrollback() }
        }
    }

    private func paletteChanged(_ palette: TerminalPalette) {
        reflow = ReaderReflow(palette: palette)
        rebuild()
    }

    private func rebuild() {
        let store = feed.store
        let newBackground = feed.palette.defaultBackground(modeBits: store.modeBits)
        let newForeground = feed.palette.resolve(nil, modeBits: store.modeBits).foreground
        if background != newBackground { background = newBackground }
        if foreground != newForeground { foreground = newForeground }
        let reflowed = reflow.lines(store, from: lowestRow)
        if reflowed.changed {
            lines = reflowed.lines
            revision &+= 1
        }
    }

    /// Starts the scrollback fetch; the status shows it at once.
    private func fetchScrollback() {
        fetchTask?.cancel()
        let lowest = lowestRow
        guard let first = ReaderReflow.missingRows(feed.store, from: lowest) else {
            fetchTask = nil
            status = .complete
            return
        }
        showProgress(from: lowest)
        fetchTask = Task { [weak self] in await self?.fetchUntilCached(first, from: lowest) }
    }

    private func fetchUntilCached(_ first: (beforeRow: Int64, count: UInt16), from lowest: Int64) async {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.fetchTimeout
        var request: (beforeRow: Int64, count: UInt16)? = first
        while let pending = request, clock.now < deadline {
            feed.fetchScrollback(beforeRow: pending.beforeRow, count: pending.count)
            showProgress(from: lowest)
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
            request = ReaderReflow.missingRows(feed.store, from: lowest)
        }
        status = request == nil ? .complete : .incomplete
        fetchTask = nil
    }

    private func showProgress(from lowest: Int64) {
        let store = feed.store
        let progress = Status.fetching(
            have: ReaderReflow.cachedRowsAbove(store, from: lowest), want: Int(store.top - max(lowest, store.scrollbackTop)))
        if status != progress { status = progress }
    }
}

/// The terminal screen's Reader entry (DESIGN §10.5 "Reading"): follows whether the pane on
/// screen grabs the mouse, which makes the Reader unavailable (disabled for
/// alt-screen and mouse-grabbed programs), and holds the Reader while it is shown.
@MainActor
@Observable
final class ReaderEntry {
    /// Why the Reader is unavailable while the pane grabs the mouse.
    static let mouseGrabbedReason = "Unavailable while the program uses the mouse"

    /// The pane on screen reports `MODE_MOUSE_GRABBED`.
    private(set) var isMouseGrabbed = false
    /// The Reader shown, or nil.
    var model: ReaderModel?
    /// The `host · workspace › tab` of the pane on screen (§7.2 header); a Reader keeps the one
    /// it opened with, so its messages name its own pane after the screen moves on.
    @ObservationIgnored var paneTitle = ""

    @ObservationIgnored private var feed: TerminalPaneFeed?

    /// Follows `feed`, the pane on screen.
    func track(_ feed: TerminalPaneFeed) {
        guard feed !== self.feed else { return }
        untrack()
        self.feed = feed
        feed.observe(ObjectIdentifier(self), TerminalPaneFeed.Observer(
            rows: { [weak self] store, _ in self?.modeBitsChanged(store.modeBits) }))
        modeBitsChanged(feed.store.modeBits)
    }

    /// Stops following the pane.
    func untrack() {
        feed?.stopObserving(ObjectIdentifier(self))
        feed = nil
    }

    /// Shows the Reader for the pane followed, unless it grabs the mouse.
    func open() {
        guard let feed, !isMouseGrabbed else { return }
        model = ReaderModel(feed: feed, title: paneTitle)
    }

    private func modeBitsChanged(_ modeBits: UInt8) {
        let grabbed = modeBits & PaneFrame.modeMouseGrabbed != 0
        if isMouseGrabbed != grabbed { isMouseGrabbed = grabbed }
    }
}
