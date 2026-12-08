import Foundation
import IWezModel
import IWezUI
import Synchronization
import UIKit

/// Times of the background close (DESIGN §4.5, §6.4).
enum BackgroundTiming {
    /// The grace before every connection closes, inside the ~30 s iOS grants a background task.
    static let grace: Duration = .seconds(10)
    /// The close starts no later than this before iOS's background budget ends, so the close and
    /// its wait fit inside the budget.
    static let budgetReserve: Duration = .seconds(12)
    /// The budget assumed when iOS reports none (§4.5: ~30 s).
    static let assumedBudget: Duration = .seconds(30)
    /// How long a grace or budget close waits for the cores to report closed.
    static let closeWait: Duration = .seconds(5)
    /// The close's wait also ends this long before the budget ends.
    static let budgetMargin: Duration = .seconds(1)
    /// How long the expiration handler waits for the cores to report closed.
    static let expiryWait: Duration = .seconds(1)
    /// The close's watch re-reads the clock this often.
    static let pollInterval: TimeInterval = 0.25
    /// The close's heartbeat logs a line (and asks the main thread for iOS's remaining budget)
    /// this often.
    static let heartbeatInterval: TimeInterval = 1
}

/// Background and foreground handling for all scenes together (DESIGN §4.5, §4.6, §6.4).
///
/// When the last foreground scene enters the background: send the restore of every pane resized
/// to the phone (§10.6, best effort before the close), begin a background task, start that
/// period's `BackgroundClose` (which closes every connection after the grace, off the main actor,
/// and logs a heartbeat for the whole period), save the snapshot cache, and stop the hosts'
/// subscriptions (`setForeground(false)`). The background task ends once the close is done; if
/// iOS expires it first, the expiration handler closes whatever is still open synchronously and
/// waits at most `BackgroundTiming.expiryWait`. Returning to the foreground ends the period: a
/// pending close is cancelled, a close already running is waited for. Then `setForeground(true)`
/// and `resume()` (ping with a 10 s timeout, or reconnect the closed hosts).
@MainActor
final class LifecycleController {
    private let directory: HostDirectory
    private let snapshots: TerminalSnapshotRegistry
    private let snapshotCache: SnapshotCache?
    private let log: AppLog

    private var isInBackground = false
    /// Numbers the background periods; each period owns its own background task and close.
    private var period = 0
    /// The background task of each period that has not ended yet.
    private var backgroundTasks: [Int: UIBackgroundTaskIdentifier] = [:]
    /// The close of each period whose background task has not ended yet.
    private var closes: [Int: BackgroundClose] = [:]
    /// The close of the background period in progress, until the app returns to the foreground.
    private var periodClose: BackgroundClose?
    private var backgroundWork: Task<Void, Never>?
    private var foregroundWork: Task<Void, Never>?

    init(directory: HostDirectory, snapshots: TerminalSnapshotRegistry, snapshotCache: SnapshotCache?, log: AppLog) {
        self.directory = directory
        self.snapshots = snapshots
        self.snapshotCache = snapshotCache
        self.log = log
    }

    /// A scene entered the background; acts only when no scene is left in the foreground.
    func sceneDidEnterBackground() {
        guard !isInBackground, !Self.anySceneInForeground else { return }
        isInBackground = true
        directory.restorePhoneSizedPanes()
        period += 1
        let current = period
        let started = ContinuousClock.now
        let task = UIApplication.shared.beginBackgroundTask(withName: "iwez-background-close") { [weak self] in
            MainActor.assumeIsolated {
                self?.backgroundTimeExpired(period: current)
            }
        }
        if task != .invalid { backgroundTasks[current] = task }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        let budget = BackgroundClose.budget(remaining: remaining)
        let closers = directory.closers
        log.event(
            "lifecycle background period=\(current) hosts=\(closers.count)"
                + " budget_s=\(String(format: "%.1f", BackgroundClose.seconds(budget)))"
                + " task=\(task.rawValue) task_valid=\(task != .invalid ? "yes" : "no")"
        )
        let close = BackgroundClose(
            period: current, started: started, remaining: remaining, holdsTask: task != .invalid,
            closers: closers, log: log,
            onFinished: { [weak self] finished in self?.endBackgroundTask(period: finished) }
        )
        closes[current] = close
        periodClose = close
        close.start()
        saveSnapshot()
        let previous = foregroundWork
        backgroundWork = Task { [directory = self.directory] in
            await previous?.value
            await directory.setForeground(false)
        }
    }

    /// A scene is about to enter the foreground; acts only when the app was in the background.
    func sceneWillEnterForeground() {
        guard isInBackground else { return }
        isInBackground = false
        let ended = period
        let close = periodClose
        periodClose = nil
        let closeInFlight = close?.endPeriod() ?? false
        log.event("lifecycle foreground period=\(ended) close_in_flight=\(closeInFlight ? "yes" : "no")")
        let background = backgroundWork
        backgroundWork = nil
        foregroundWork = Task { [weak self, directory = self.directory] in
            await background?.value
            if closeInFlight, let close { await close.finished() }
            self?.endBackgroundTask(period: ended)
            await directory.setForeground(true)
            await directory.resume()
            self?.log.event("lifecycle resumed")
        }
    }

    /// iOS is about to suspend the app in period `expired`: close every connection still open,
    /// synchronously, wait at most `BackgroundTiming.expiryWait`, then end the period's task.
    private func backgroundTimeExpired(period expired: Int) {
        closes[expired]?.expire()
        endBackgroundTask(period: expired)
    }

    /// Ends period `ending`'s background task, once. Logs `lifecycle task-end` just before ending
    /// it, because iOS may suspend the app as soon as it ends.
    private func endBackgroundTask(period ending: Int) {
        let close = closes.removeValue(forKey: ending)
        guard let task = backgroundTasks.removeValue(forKey: ending) else { return }
        close?.backgroundTaskEnded()
        log.event(
            "lifecycle task-end period=\(ending) task=\(task.rawValue)"
                + " since_bg_ms=\(close.map { AppLog.milliseconds(ContinuousClock.now - $0.started) } ?? "-")"
        )
        UIApplication.shared.endBackgroundTask(task)
    }

    private func saveSnapshot() {
        guard let snapshotCache else { return }
        let snapshot = directory.stores.makeSnapshot(rows: { snapshots.rows(for: $0) })
        do {
            try snapshotCache.save(snapshot)
            log.event(
                "snapshot saved hosts=\(snapshot.hosts.count) panes=\(snapshot.panes.count)"
                    + " pane_ids=\(AppLog.token(snapshot.panes.map { String($0.pane.pane) }.joined(separator: ",")))"
            )
        } catch {
            log.event("snapshot save-error \(AppLog.oneLine(String(describing: error)))")
        }
    }

    private static var anySceneInForeground: Bool {
        UIApplication.shared.connectedScenes.contains {
            $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
        }
    }
}

/// One background period's close (DESIGN §4.5, §6.4), timed and run on its own dispatch queue so
/// that neither late Swift timers nor a busy main actor hold it back.
///
/// Its watch polls the continuous clock every `BackgroundTiming.pollInterval` against absolute
/// deadlines: the close starts when the grace ends (`reason=grace`), or earlier when iOS's
/// remaining budget leaves less than `budgetReserve` (`reason=budget`). The budget end is taken
/// from `backgroundTimeRemaining` once, on the main thread, when the period begins; later reads
/// only ever move it earlier, so the deadlines never wait for the main thread.
/// The close sends every host's graceful disconnect directly to its core (`HostConnectionCloser`)
/// and waits for the cores' `.closed` reports, which reach the closers on the cores' own threads.
/// The expiration handler closes synchronously on the main thread (`reason=expiry`).
///
/// For the whole period, a heartbeat on a second dispatch queue owned by the close logs
/// `lifecycle heartbeat` every `BackgroundTiming.heartbeatInterval` and asks the main thread for
/// iOS's remaining budget (`lifecycle budget-read`). The close queue blocks in its watch and its
/// wait, so the heartbeat has a queue of its own: a gap between two heartbeats is time the
/// process did not run.
final class BackgroundClose: Sendable {
    enum Reason: String, Sendable {
        case grace, budget, expiry
    }

    /// The period's background task as the heartbeat reports it.
    private enum TaskState: String {
        /// `beginBackgroundTask` returned a task that has not ended.
        case held
        /// The task ended (the close finished, the app returned, or iOS expired it).
        case ended
        /// `beginBackgroundTask` returned `.invalid`.
        case none
    }

    private struct State {
        var budgetEnd: ContinuousClock.Instant
        var task: TaskState
        var cancelled = false
        var closeStarted = false
        var finished = false
        /// When the pending budget read was asked of the main thread; nil when none is pending.
        var budgetRequested: ContinuousClock.Instant?
        var finishWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private static let wallFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    let period: Int
    let started: ContinuousClock.Instant
    private let closers: [HostConnectionCloser]
    private let log: AppLog
    private let onFinished: @MainActor @Sendable (Int) -> Void
    private let queue: DispatchQueue
    private let heartbeatQueue: DispatchQueue
    /// Signalled once, by `endPeriod()`, to stop the heartbeat.
    private let periodEnd = DispatchSemaphore(value: 0)
    private let state: Mutex<State>

    /// The budget iOS reports as `backgroundTimeRemaining`, or `BackgroundTiming.assumedBudget`
    /// while it reports none (it reports a huge value until the app is really in the background).
    static func budget(remaining: TimeInterval) -> Duration {
        reportedBudget(remaining) ?? BackgroundTiming.assumedBudget
    }

    /// `backgroundTimeRemaining` as a budget; nil while iOS reports none.
    private static func reportedBudget(_ remaining: TimeInterval) -> Duration? {
        remaining.isFinite && remaining >= 0 && remaining < 3600 ? .seconds(remaining) : nil
    }

    /// Begins the period's budget from `remaining`, iOS's `backgroundTimeRemaining` read by the
    /// caller when the period began, and logs that read. `holdsTask`: `beginBackgroundTask`
    /// returned a valid task.
    init(
        period: Int, started: ContinuousClock.Instant, remaining: TimeInterval, holdsTask: Bool,
        closers: [HostConnectionCloser], log: AppLog, onFinished: @escaping @MainActor @Sendable (Int) -> Void
    ) {
        self.period = period
        self.started = started
        self.closers = closers
        self.log = log
        self.onFinished = onFinished
        queue = DispatchQueue(label: "dev.nickv.iwez.background-close", qos: .userInitiated)
        heartbeatQueue = DispatchQueue(label: "dev.nickv.iwez.background-close.heartbeat", qos: .userInitiated)
        let budgetEnd = started + Self.budget(remaining: remaining)
        state = Mutex(State(budgetEnd: budgetEnd, task: holdsTask ? .held : .none))
        logBudgetRead(remaining: remaining, budgetEnd: budgetEnd, source: "background", delay: nil)
    }

    /// Starts the watch that begins the close at its deadline, and the heartbeat.
    func start() {
        queue.async { self.watch() }
        heartbeatQueue.async { self.heartbeat() }
    }

    /// The app returned to the foreground, which ends the period: a close that has not started
    /// never starts, and the heartbeat logs its last line and stops. Returns whether a close is
    /// still running (the caller then waits for `finished()`).
    func endPeriod() -> Bool {
        periodEnd.signal()
        return state.withLock { state in
            if !state.closeStarted { state.cancelled = true }
            return state.closeStarted && !state.finished
        }
    }

    /// The period's background task ended; the heartbeat reports `task=ended` from here on.
    func backgroundTaskEnded() {
        state.withLock { state in
            if state.task == .held { state.task = .ended }
        }
    }

    /// Returns once the close is done (every host reported closed, or the wait ended).
    func finished() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = state.withLock { state in
                if !state.finished { state.finishWaiters.append(continuation) }
                return state.finished
            }
            if done { continuation.resume() }
        }
    }

    /// The background task's expiration handler (main thread): closes now unless a close already
    /// ran or runs; then (or while that close still waits) sends the disconnect again to every
    /// host that has not reported closed and waits for them at most `BackgroundTiming.expiryWait`.
    /// Everything here is synchronous: no task or main-actor hop.
    func expire() {
        enum Action { case close, waitForTheRunningClose, nothing }
        let action: Action = state.withLock { state in
            if state.finished || state.cancelled { return .nothing }
            if state.closeStarted { return .waitForTheRunningClose }
            state.closeStarted = true
            return .close
        }
        let now = ContinuousClock.now
        log.event(
            "lifecycle background-expired period=\(period) since_background_ms=\(AppLog.milliseconds(now - started))"
                + " action=\(action)"
        )
        switch action {
        case .close:
            run(.expiry)
        case .waitForTheRunningClose:
            let deadline = now + BackgroundTiming.expiryWait
            for closer in closers where !closer.isClosed { closer.close() }
            let closed = waitForAll(deadline: deadline)
            log.event(
                "lifecycle expiry-wait closed=\(closed ? "yes" : "no") wait_ms=\(AppLog.milliseconds(.now - now))"
                    + " closed_at_ms=\(closedAtField()) period=\(period)"
            )
        case .nothing:
            break
        }
    }

    // MARK: On the close queue

    private func watch() {
        enum Step { case stop, wait, close(Reason) }
        while true {
            let now = ContinuousClock.now
            let step: Step = state.withLock { state in
                if state.cancelled || state.closeStarted { return .stop }
                let graceEnd = started + BackgroundTiming.grace
                let budgetDeadline = state.budgetEnd - BackgroundTiming.budgetReserve
                guard now >= min(graceEnd, budgetDeadline) else { return .wait }
                state.closeStarted = true
                return .close(graceEnd <= budgetDeadline ? .grace : .budget)
            }
            switch step {
            case .stop:
                return
            case let .close(reason):
                run(reason)
                return
            case .wait:
                Thread.sleep(forTimeInterval: BackgroundTiming.pollInterval)
            }
        }
    }

    // MARK: On the heartbeat queue

    /// Logs a heartbeat at once and then every `BackgroundTiming.heartbeatInterval`, asking for a
    /// budget read each time, until `endPeriod()`; then logs one last heartbeat.
    private func heartbeat() {
        var ended = false
        while !ended {
            logHeartbeat()
            requestBudgetUpdate()
            ended = periodEnd.wait(timeout: .now() + BackgroundTiming.heartbeatInterval) == .success
        }
        logHeartbeat()
    }

    /// `lifecycle heartbeat since_bg_ms=… phase=waiting|closing|closed budget_end_ms=… period=…
    /// task=held|ended|none wall=<UTC ISO 8601>`; `wall` lets the session scripts line the gaps
    /// up with the system log.
    private func logHeartbeat() {
        let now = ContinuousClock.now
        let wall = Date.now.formatted(Self.wallFormat)
        let (phase, budgetEnd, task) = state.withLock { state in
            (state.finished ? "closed" : state.closeStarted ? "closing" : "waiting", state.budgetEnd, state.task)
        }
        log.event(
            "lifecycle heartbeat since_bg_ms=\(AppLog.milliseconds(now - started)) phase=\(phase)"
                + " budget_end_ms=\(AppLog.milliseconds(budgetEnd - started)) period=\(period)"
                + " task=\(task.rawValue) wall=\(wall)"
        )
    }

    /// Asks the main thread for iOS's remaining budget, at most one request at a time; a busy main
    /// thread only delays the read (its `delay_ms`), never the watch.
    private func requestBudgetUpdate() {
        let requested = ContinuousClock.now
        let request = state.withLock { state in
            guard state.budgetRequested == nil else { return false }
            state.budgetRequested = requested
            return true
        }
        guard request else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.updateBudget(remaining: UIApplication.shared.backgroundTimeRemaining)
            }
        }
    }

    // MARK: On the main thread

    /// A budget read only ever moves the budget end earlier: the end taken when the period began
    /// stands unless iOS reports less.
    private func updateBudget(remaining: TimeInterval) {
        let now = ContinuousClock.now
        let (budgetEnd, requested) = state.withLock { state in
            let requested = state.budgetRequested
            state.budgetRequested = nil
            if let reported = Self.reportedBudget(remaining) {
                state.budgetEnd = min(state.budgetEnd, now + reported)
            }
            return (state.budgetEnd, requested)
        }
        logBudgetRead(remaining: remaining, budgetEnd: budgetEnd, source: "heartbeat", delay: requested.map { now - $0 })
    }

    /// `lifecycle budget-read period=… source=background|heartbeat remaining_s=…|unreported
    /// budget_end_ms=… thread=… delay_ms=…`: one read of `backgroundTimeRemaining`, the budget end
    /// after it (ms after the background), the thread it ran on, and how long the read waited for
    /// that thread after the heartbeat asked for it (`-` for the read when the period began).
    private func logBudgetRead(
        remaining: TimeInterval, budgetEnd: ContinuousClock.Instant, source: String, delay: Duration?
    ) {
        let reported = Self.reportedBudget(remaining).map { String(format: "%.1f", Self.seconds($0)) }
        log.event(
            "lifecycle budget-read period=\(period) source=\(source) remaining_s=\(reported ?? "unreported")"
                + " budget_end_ms=\(AppLog.milliseconds(budgetEnd - started)) thread=\(Self.threadName())"
                + " delay_ms=\(delay.map(AppLog.milliseconds) ?? "-")"
        )
    }

    /// `main`, or the label of the dispatch queue the caller runs on.
    private static func threadName() -> String {
        Thread.isMainThread ? "main" : String(cString: __dispatch_queue_get_label(nil))
    }

    // MARK: The close (close queue, or main thread on expiry)

    private func run(_ reason: Reason) {
        let begun = ContinuousClock.now
        let budgetEnd = state.withLock { $0.budgetEnd }
        log.event(
            "lifecycle close-start period=\(period) reason=\(reason.rawValue)"
                + " grace_ms=\(AppLog.milliseconds(begun - started))"
                + " background_remaining_s=\(String(format: "%.1f", Self.seconds(budgetEnd - begun))) hosts=\(closers.count)"
        )
        for closer in closers { closer.close() }
        let wait = reason == .expiry ? BackgroundTiming.expiryWait : BackgroundTiming.closeWait
        let deadline = max(begun + BackgroundTiming.expiryWait, min(begun + wait, budgetEnd - BackgroundTiming.budgetMargin))
        let closed = waitForAll(deadline: deadline)
        log.event(
            "lifecycle disconnect closed=\(closed ? "yes" : "no") reason=\(reason.rawValue)"
                + " grace_s=\(BackgroundTiming.grace.components.seconds) close_ms=\(AppLog.milliseconds(.now - begun))"
                + " closed_at_ms=\(closedAtField()) period=\(period)"
        )
        let waiters = state.withLock { state in
            state.finished = true
            defer { state.finishWaiters.removeAll() }
            return state.finishWaiters
        }
        for waiter in waiters { waiter.resume() }
        let period = period
        let onFinished = onFinished
        DispatchQueue.main.async {
            MainActor.assumeIsolated { onFinished(period) }
        }
    }

    /// Blocks until every host reported closed or `deadline`; true when all did.
    private func waitForAll(deadline: ContinuousClock.Instant) -> Bool {
        var closed = true
        for closer in closers where !closer.waitUntilClosed(deadline: deadline) {
            closed = false
        }
        return closed
    }

    /// Milliseconds from the background to the latest `.closed` report, `-` when none.
    private func closedAtField() -> String {
        closers.compactMap(\.closedAt).max().map { AppLog.milliseconds($0 - started) } ?? "-"
    }

    static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
