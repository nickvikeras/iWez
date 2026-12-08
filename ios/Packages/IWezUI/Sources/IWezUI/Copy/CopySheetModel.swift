import IWezRender
import Observation
import SwiftUI

/// The copy sheet's state and copies (DESIGN §7.3 long-press, M1: "copy visible / last N lines";
/// §10.4 Copy), kept apart from its view so Cmd+C (§7.6) and the M1 exercise copy through the same
/// calls as its buttons. It reads the local rows only and sends nothing to the host; older rows
/// "Copy last N lines" needs come through the pane's scrollback fetch (`GetLines`, a §4.3 read),
/// waited for at most ``fetchTimeout``.
///
/// One model serves a terminal screen for its lifetime: every call reads the screen's current pane.
/// The line count stays as the user left it between openings; the copy status does not.
@MainActor
@Observable
final class CopySheetModel {
    enum Phase: Equatable {
        case idle
        case fetching(have: Int, want: Int)
        /// `lines` went on the pasteboard (none when there was nothing to copy). `wanted` is nil
        /// for "Copy visible"; `complete` is false when older rows did not arrive in time.
        case copied(lines: Int, wanted: Int?, complete: Bool)
    }

    /// The line counts offered as presets.
    static let lineCountChoices = [50, 200, 1000]
    static let lineCountRange = 50...10_000
    static let lineCountStep = 50
    /// How long "Copy last N lines" waits for missing scrollback before copying what it has.
    static let fetchTimeout: Duration = .seconds(2)

    /// The N of "Copy last N lines".
    var lineCount = 200
    private(set) var phase = Phase.idle
    /// Distinct scrollback requests the latest "Copy last N lines" sent.
    private(set) var scrollbackRequests = 0

    @ObservationIgnored private var copyTask: Task<Void, Never>?
    private let store: @MainActor () -> PaneRowStore
    private let rowsOnScreen: @MainActor () -> (top: Int64, count: Int)?
    private let fetchScrollback: @MainActor (_ beforeRow: Int64, _ count: UInt16) -> Void
    private let writePasteboard: @MainActor (String) -> Void

    /// - Parameters:
    ///   - store: The current pane's rows (its `PaneRowStore`).
    ///   - rowsOnScreen: The stable row at the top of the pane view and how many rows it shows;
    ///     nil when no view shows the pane, which copies the live viewport.
    ///   - fetchScrollback: Asks the host for `count` rows before `beforeRow`; the rows arrive in
    ///     later `store()` values.
    ///   - writePasteboard: Puts text on the pasteboard.
    init(
        store: @escaping @MainActor () -> PaneRowStore,
        rowsOnScreen: @escaping @MainActor () -> (top: Int64, count: Int)?,
        fetchScrollback: @escaping @MainActor (_ beforeRow: Int64, _ count: UInt16) -> Void,
        writePasteboard: @escaping @MainActor (String) -> Void
    ) {
        self.store = store
        self.rowsOnScreen = rowsOnScreen
        self.fetchScrollback = fetchScrollback
        self.writePasteboard = writePasteboard
    }

    /// The segmented picker's counts: the presets, plus ``lineCount`` when the stepper moved it
    /// off them, so the picker always shows its selection.
    var lineCountOptions: [Int] {
        Self.lineCountChoices.contains(lineCount) ? Self.lineCountChoices : (Self.lineCountChoices + [lineCount]).sorted()
    }

    var isFetching: Bool {
        if case .fetching = phase { true } else { false }
    }

    var isCopied: Bool {
        if case .copied = phase { true } else { false }
    }

    /// The rows on screen as logical lines, scrolled back or at the live bottom.
    func visibleText() -> CopyText.Copied {
        let store = store()
        let shown = rowsOnScreen() ?? (store.top, store.rows)
        return CopyText.visibleText(store: store, top: shown.top, rowCount: shown.count)
    }

    /// "Copy visible".
    func copyVisible() {
        copyTask?.cancel()
        copyTask = nil
        copy(visibleText(), wanted: nil, complete: true)
    }

    /// "Copy last N lines": asks for the scrollback the last ``lineCount`` lines need until it
    /// arrives or ``fetchTimeout`` passes, then copies what the cache holds. The returned task ends
    /// once the copy is made, or when the sheet closes first.
    @discardableResult
    func copyLastLines() -> Task<Void, Never> {
        let wanted = lineCount
        copyTask?.cancel()
        scrollbackRequests = 0
        let task = Task { await fetchThenCopy(last: wanted) }
        copyTask = task
        return task
    }

    /// The sheet closed: stops a pending copy and clears the status.
    func sheetClosed() {
        copyTask?.cancel()
        copyTask = nil
        phase = .idle
    }

    /// The status line after a copy. A copy made when the fetch timed out says so even with all
    /// `wanted` lines copied: the oldest of them may continue in rows that did not arrive.
    var confirmation: String? {
        guard case let .copied(lines, wanted, complete) = phase else { return nil }
        guard lines > 0 else { return "Nothing to copy." }
        let copied = lines == 1 ? "Copied 1 line" : "Copied \(lines) lines"
        guard let wanted else { return copied + "." }
        if !complete { return copied + ": older rows did not arrive in time, so the first line may be cut." }
        return lines < wanted ? copied + ": the pane holds no more." : copied + "."
    }

    private func fetchThenCopy(last wanted: Int) async {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.fetchTimeout
        var request = CopyText.missingRows(forLast: wanted, store: store())
        var previous: (beforeRow: Int64, count: UInt16)?
        while let pending = request, clock.now < deadline {
            fetchScrollback(pending.beforeRow, pending.count)
            if previous.map({ $0 != pending }) ?? true { scrollbackRequests += 1 }
            previous = pending
            phase = .fetching(have: CopyText.lastLines(wanted, store: store()).lines.count, want: wanted)
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
            request = CopyText.missingRows(forLast: wanted, store: store())
        }
        copy(CopyText.lastLines(wanted, store: store()), wanted: wanted, complete: request == nil)
    }

    /// Puts `copied` on the pasteboard (nothing when it is empty) and confirms with its line count.
    private func copy(_ copied: CopyText.Copied, wanted: Int?, complete: Bool) {
        if !copied.lines.isEmpty { writePasteboard(copied.text) }
        phase = .copied(lines: copied.lines.count, wanted: wanted, complete: complete)
        if let confirmation { AccessibilityNotification.Announcement(confirmation).post() }
    }
}
